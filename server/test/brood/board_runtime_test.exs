defmodule Brood.Server.BoardRuntimeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Board, Conversation, Dispatch, Paths, Todo}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-board-runtime-#{System.unique_integer([:positive])}")

    project_root = Path.join(state_dir, "worktree")
    File.mkdir_p!(project_root)

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_root = System.get_env("BROOD_PROJECT_ROOT")
    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("BROOD_PROJECT_ROOT", project_root)

    if board_pid = Process.whereis(Board) do
      :ok =
        DynamicSupervisor.terminate_child(
          Brood.Server.Extensions.DynamicSupervisor,
          board_pid
        )
    end

    {:ok, board} =
      Board.start_link(name: Board, path: Path.join(state_dir, "board.jsonl"), subscribe?: false)

    on_exit(fn ->
      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_root,
        do: System.put_env("BROOD_PROJECT_ROOT", previous_root),
        else: System.delete_env("BROOD_PROJECT_ROOT")

      if Process.alive?(board), do: GenServer.stop(board)

      if is_nil(Process.whereis(Board)) do
        {:ok, _} =
          DynamicSupervisor.start_child(
            Brood.Server.Extensions.DynamicSupervisor,
            Board.child_spec([])
          )
      end

      File.rm_rf(state_dir)
    end)

    %{board: board, state_dir: state_dir, project_root: project_root}
  end

  defp conversation(agent_id) do
    inference = fn _input -> {:ok, %{text: "ok"}} end

    {:ok, pid} = Conversation.start_link(name: nil, agent_id: agent_id, inference: inference)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  defp settled(pid) do
    Enum.reduce_while(1..200, nil, fn _, _ ->
      if Conversation.snapshot(pid).status == "idle" do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
  end

  describe "conversation" do
    test "user submits never write to the board", %{project_root: project_root} do
      pid = conversation("board-primary")

      for text <- [
            "Fix the login button on mobile",
            "please deploy the billing export",
            "try again"
          ] do
        {:ok, _} = Conversation.submit(text, pid)
        settled(pid)
      end

      assert %{cards: []} = Board.snapshot(project_root)
    end

    test "a submit that resembles an open card injects nothing into the turn", %{
      project_root: project_root
    } do
      {:ok, card} = Board.open(project_root, "Fix the login button on mobile", [])

      pid = conversation("board-primary")

      {:ok, _} =
        Conversation.submit("fix the logout button on mobile so it stops firing twice", pid)

      settled(pid)

      messages = Conversation.snapshot(pid).messages
      refute Enum.any?(messages, &(&1.role == "system"))
      refute Enum.any?(messages, &(&1.text =~ "possibly related"))
      refute Enum.any?(messages, &(&1.text =~ "Board suggestions"))

      # The existing card is untouched: only an agent writes to the board.
      assert %{cards: [%{id: id, turns_count: 0}]} = Board.snapshot(project_root)
      assert id == card.id
    end
  end

  describe "runtime facade" do
    setup %{project_root: project_root} do
      Process.put(:brood_agent_id, "board-primary")
      %{card_root: project_root}
    end

    test "board_open records the work and reports look-alike cards at open time" do
      %{card: first, similar: none} = Brood.board_open("Fix the login button on mobile")

      assert first.status == "backlog"
      assert first.owner_agent == nil
      assert none == []

      %{card: second, similar: similar} =
        Brood.board_open("the logout button on mobile logs out twice")

      assert second.id != first.id
      assert [%{id: id, title: "Fix the login button on mobile"}] = similar
      assert id == first.id
    end

    test "board_open can claim the card it opens, and rejects an empty title" do
      %{card: card} = Brood.board_open("Ship the billing export", claim: true, status: "active")

      assert card.owner_agent == "board-primary"
      assert card.status == "active"
      assert {:error, :empty_title} = Brood.board_open("   ")
    end

    test "Brood.board groups the project's cards into lifecycle columns" do
      {:ok, backlog} = Board.open(Paths.project_root(), "Ship the billing export", [])
      {:ok, active} = Board.open(Paths.project_root(), "Fix the login button", [])
      {:ok, _} = Board.move(active.id, "active")

      columns = Brood.board()

      assert Enum.map(columns.backlog, & &1.id) == [backlog.id]
      assert Enum.map(columns.active, & &1.id) == [active.id]
      assert columns.done == []
      assert columns.dropped == []
      refute Enum.any?(columns.backlog, &Map.has_key?(&1, :turns))
    end

    test "board_claim is first-claim-wins and board_assign overrides it" do
      {:ok, card} = Board.open(Paths.project_root(), "Fix the login button", [])

      assert {:ok, %{owner_agent: "board-primary"}} = Brood.board_claim(card.id)

      Process.put(:brood_agent_id, "board-peer")
      assert {:error, {:assigned, "board-primary"}} = Brood.board_claim(card.id)
      assert {:ok, %{owner_agent: "board-peer"}} = Brood.board_assign(card.id, "board-peer")
    end

    test "board_move guards the lifecycle and resurrects a closed card" do
      {:ok, card} = Board.open(Paths.project_root(), "Fix the login button", [])

      assert {:error, {:invalid_transition, "backlog", "done"}} =
               Brood.board_move(card.id, "done")

      assert {:ok, _} = Brood.board_move(card.id, "active")
      assert {:ok, _} = Brood.board_move(card.id, "done")
      assert {:ok, %{status: "active", resurrected: 1}} = Brood.board_move(card.id, "active")
    end

    test "board_retitle and board_card expose the full turn history" do
      {:ok, card} = Board.open(Paths.project_root(), "Fix the login button", [])
      {:ok, _} = Board.attach_turn(card.id, "still broken on iphone", "board-primary")

      assert {:ok, _} = Brood.board_retitle(card.id, "Login button on mobile")

      assert %{title: "Login button on mobile", turns: [%{text: "still broken on iphone"}]} =
               Brood.board_card(card.id)

      assert Brood.board_card("no-such-card") == nil
    end

    test "recall ranks prior asks and labels weak matches" do
      {:ok, card} = Board.open(Paths.project_root(), "Fix the login button on mobile", [])

      assert [%{id: id, strength: :strong, score: strong}] =
               Brood.recall("fix login button mobile")

      assert id == card.id
      assert strong >= Board.strong_threshold()

      assert [%{id: ^id, strength: :weak, score: weak, turns_count: 0}] =
               Brood.recall("the logout button on mobile logs out twice")

      assert weak >= Board.weak_threshold() and weak < Board.strong_threshold()
      assert Brood.recall("Ship the billing export as CSV") == []
    end
  end

  describe "board.snapshot dispatch" do
    test "answers with scoped cards and each in-scope agent's todos", %{
      project_root: project_root
    } do
      {:ok, _} = Board.open(project_root, "Fix the login button on mobile", [])

      # A concrete agent rooted in this scope must appear in the todos map with
      # its own todo content read back.
      {:ok, scoped} = Agents.create(project_root: project_root)
      on_exit(fn -> Agents.delete(scoped.id) end)

      todo_path = Todo.path(scoped.id)
      File.mkdir_p!(Path.dirname(todo_path))
      File.write!(todo_path, "- [x] read the code\n- [ ] P0: fix the button\n")

      assert %{cards: cards, todos: todos, project_root: root} =
               Dispatch.handle(
                 %{
                   "id" => "board-1",
                   "method" => "board.snapshot",
                   "params" => %{"project_root" => project_root}
                 },
                 nil
               )

      assert root == project_root
      assert [%{title: title, status: "backlog", turns_count: 0}] = cards
      assert title == "Fix the login button on mobile"
      refute Enum.any?(cards, &Map.has_key?(&1, :turns))

      assert is_map(todos)
      # The scoped agent is present with its todo read back.
      assert todos[scoped.id] == Todo.read(scoped.id)
      # Every agent the snapshot reports genuinely belongs to this project scope;
      # no out-of-scope agent leaks into the todos map. (Order/roster-race safe:
      # asserted per key rather than against a second live roster snapshot.)
      for id <- Map.keys(todos) do
        assert Agents.same_project?(AgentMetadata.load(id)[:project_root], project_root)
      end
    end
  end
end
