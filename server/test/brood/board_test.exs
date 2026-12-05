defmodule Brood.Server.BoardTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Board

  @root "/tmp/board-project"

  setup context do
    dir =
      Path.join(System.tmp_dir!(), "brood-board-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    path = Path.join(dir, "board.jsonl")
    name = :"board_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf(dir) end)

    board =
      if context[:manual_start] do
        nil
      else
        start_supervised!(
          {Board, [name: name, path: path, subscribe?: false]},
          id: name
        )

        name
      end

    %{path: path, name: name, board: board, dir: dir}
  end

  defp restart(path) do
    name = :"board_#{System.unique_integer([:positive])}"
    start_supervised!({Board, [name: name, path: path, subscribe?: false]}, id: name)
    name
  end

  describe "default path" do
    @tag :manual_start
    test "a differently named board refuses to take the daemon's log" do
      name = :"board_#{System.unique_integer([:positive])}"
      Process.flag(:trap_exit, true)

      assert {:error, {%ArgumentError{message: message}, _stack}} =
               Board.start_link(name: name, subscribe?: false)

      assert message =~ "without a :path"
      assert message =~ "board.jsonl"
    end

    @tag :manual_start
    test "an explicit path is always honored", %{path: path} do
      name = :"board_#{System.unique_integer([:positive])}"
      assert {:ok, pid} = Board.start_link(name: name, path: path, subscribe?: false)
      assert {:ok, _card} = Board.open(@root, "Fix the login button", [], name)
      assert File.read!(path) =~ "card.opened"
      GenServer.stop(pid)
    end
  end

  describe "event log" do
    test "folds every mutation back into the same state after a restart", %{
      board: board,
      path: path
    } do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, _} = Board.attach_turn(card.id, "still broken on iphone", "agent-a", board)
      {:ok, _} = Board.move(card.id, "active", board)
      {:ok, _} = Board.claim(card.id, "agent-a", board)
      {:ok, _} = Board.retitle(card.id, "Login button on mobile", board)
      {:ok, _} = Board.move(card.id, "done", board)
      before = Board.card(card.id, board)

      revived = Board.card(card.id, restart(path))

      assert revived.title == "Login button on mobile"
      assert revived.status == "done"
      assert revived.owner_agent == "agent-a"
      assert Enum.map(revived.turns, & &1.text) == ["still broken on iphone"]
      assert revived == before
    end

    test "keeps card ids unique across a restart", %{board: board, path: path} do
      {:ok, first} = Board.open(@root, "Ship the billing export", [], board)

      revived = restart(path)
      {:ok, second} = Board.open(@root, "Add dark mode to settings", [], revived)

      refute second.id == first.id
      assert length(Board.list(revived)) == 2
    end

    test "tolerates a truncated trailing line from a mid-append crash", %{
      board: board,
      path: path
    } do
      {:ok, card} = Board.open(@root, "Ship the billing export as CSV", [], board)
      {:ok, _} = Board.attach_turn(card.id, "csv please, not xlsx", "agent-a", board)
      stop_supervised!(board)

      contents = File.read!(path)
      File.write!(path, String.slice(contents, 0, byte_size(contents) - 12))

      revived = restart(path)
      assert %{title: "Ship the billing export as CSV"} = Board.card(card.id, revived)
      # The half-written event is gone, and the surviving card still accepts work.
      assert {:ok, _} = Board.attach_turn(card.id, "any format is fine", "agent-a", revived)
    end
  end

  describe "guarded transitions" do
    test "walks backlog -> active -> done and refuses shortcuts", %{board: board} do
      {:ok, card} = Board.open(@root, "Add dark mode to the settings page", [], board)

      assert {:error, {:invalid_transition, "backlog", "done"}} =
               Board.move(card.id, "done", board)

      assert {:ok, %{status: "active"}} = Board.move(card.id, "active", board)

      assert {:error, {:invalid_transition, "active", "backlog"}} =
               Board.move(card.id, "backlog", board)

      assert {:ok, %{status: "done"}} = Board.move(card.id, "done", board)

      assert {:error, {:invalid_transition, "done", "dropped"}} =
               Board.move(card.id, "dropped", board)
    end

    test "an ask abandoned before work starts drops straight out of backlog", %{board: board} do
      {:ok, card} = Board.open(@root, "Add dark mode to the settings page", [], board)
      assert {:ok, %{status: "dropped"}} = Board.move(card.id, "dropped", board)
    end

    test "active may be dropped instead of done", %{board: board} do
      {:ok, card} = Board.open(@root, "Investigate the flaky payment webhook", [], board)
      {:ok, _} = Board.move(card.id, "active", board)
      assert {:ok, %{status: "dropped"}} = Board.move(card.id, "dropped", board)
    end

    test "rejects statuses outside the lifecycle", %{board: board} do
      {:ok, card} = Board.open(@root, "Investigate the flaky payment webhook", [], board)
      assert {:error, {:invalid_status, "archived"}} = Board.move(card.id, "archived", board)
    end
  end

  describe "resurrection" do
    test "reopens a closed card, counts the recurrence, and keeps its history", %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, _} = Board.attach_turn(card.id, "it does nothing when tapped", "agent-a", board)
      {:ok, _} = Board.move(card.id, "active", board)
      {:ok, _} = Board.move(card.id, "done", board)

      assert {:ok, resurrected} = Board.resurrect(card.id, board)
      assert resurrected.status == "active"
      assert resurrected.resurrected == 1
      assert Enum.map(resurrected.turns, & &1.text) == ["it does nothing when tapped"]

      {:ok, _} = Board.move(card.id, "done", board)
      assert {:ok, %{resurrected: 2}} = Board.resurrect(card.id, board)
    end

    test "refuses to resurrect a card that is still open", %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)

      assert {:error, {:invalid_transition, "backlog", "active"}} =
               Board.resurrect(card.id, board)
    end
  end

  describe "ownership" do
    test "first claim wins under concurrent contention", %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)

      results =
        1..25
        |> Task.async_stream(fn i -> Board.claim(card.id, "agent-#{i}", board) end,
          max_concurrency: 25,
          ordered: false
        )
        |> Enum.map(fn {:ok, result} -> result end)

      winners = Enum.filter(results, &match?({:ok, _}, &1))
      losers = Enum.filter(results, &match?({:error, {:assigned, _}}, &1))

      assert length(winners) == 1
      assert length(losers) == 24

      owner = Board.card(card.id, board).owner_agent
      assert [{:ok, %{owner_agent: ^owner}}] = winners
      assert Enum.all?(losers, fn {:error, {:assigned, other}} -> other == owner end)
    end

    test "re-claiming by the current owner is idempotent", %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, _} = Board.claim(card.id, "agent-a", board)
      assert {:ok, %{owner_agent: "agent-a"}} = Board.claim(card.id, "agent-a", board)
    end

    test "assign overrides an existing owner and release clears it", %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, _} = Board.claim(card.id, "agent-a", board)

      assert {:ok, %{owner_agent: "agent-b"}} = Board.assign(card.id, "agent-b", board)
      assert {:ok, %{owner_agent: nil}} = Board.release(card.id, board)
      assert {:ok, %{owner_agent: "agent-c"}} = Board.claim(card.id, "agent-c", board)
    end

    test "releases every card an agent owned when it leaves the roster", %{board: board} do
      {:ok, mine} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, also_mine} = Board.open(@root, "Ship the billing export as CSV", [], board)
      {:ok, theirs} = Board.open(@root, "Add dark mode to the settings page", [], board)
      {:ok, _} = Board.claim(mine.id, "agent-gone", board)
      {:ok, _} = Board.claim(also_mine.id, "agent-gone", board)
      {:ok, _} = Board.claim(theirs.id, "agent-here", board)

      assert {:ok, released} = Board.release_agent("agent-gone", board)
      assert Enum.sort(released) == Enum.sort([mine.id, also_mine.id])
      assert Board.card(mine.id, board).owner_agent == nil
      assert Board.card(also_mine.id, board).owner_agent == nil
      assert Board.card(theirs.id, board).owner_agent == "agent-here"
    end

    test "an agents roster broadcast releases cards owned by vanished agents", %{board: board} do
      {:ok, gone} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, archived} = Board.open(@root, "Ship the billing export as CSV", [], board)
      {:ok, live} = Board.open(@root, "Add dark mode to the settings page", [], board)
      {:ok, _} = Board.claim(gone.id, "agent-retired", board)
      {:ok, _} = Board.claim(archived.id, "agent-archived", board)
      {:ok, _} = Board.claim(live.id, "agent-live", board)

      send(
        Process.whereis(board),
        {:conversation_event,
         %{
           event: "agents.updated",
           agents: [
             %{id: "agent-live", archived: false},
             %{id: "agent-archived", archived: true}
           ]
         }}
      )

      # Round-trip a call so the cast-like info message is known to be handled.
      _ = Board.list(board)

      assert Board.card(gone.id, board).owner_agent == nil
      assert Board.card(archived.id, board).owner_agent == nil
      assert Board.card(live.id, board).owner_agent == "agent-live"
    end
  end

  describe "matcher" do
    setup %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)
      %{card: card}
    end

    test "scores rephrasings of the same ask above the strong threshold", %{
      board: board,
      card: card
    } do
      for text <- ["fix login button mobile", "the login button on mobile is broken, fix it"] do
        assert [{score, %{id: id}} | _] = Board.match(@root, text, board)
        assert id == card.id
        assert score >= Board.strong_threshold()
      end
    end

    test "scores different asks that share words as weak suggestions only", %{board: board} do
      for text <- [
            "Fix the signup button on mobile",
            "the logout button on mobile logs out twice",
            "the login button on desktop is misaligned"
          ] do
        assert [{score, _card}] = Board.match(@root, text, board)
        assert score >= Board.weak_threshold()
        assert score < Board.strong_threshold()
      end
    end

    test "drops unrelated asks below the weak threshold entirely", %{board: board} do
      assert [] = Board.match(@root, "Add dark mode to the settings page", board)
      assert [] = Board.match(@root, "Ship the billing export as CSV", board)
    end

    test "matches attached turns, not just the title", %{board: board, card: card} do
      {:ok, _} = Board.attach_turn(card.id, "the checkout total is off by a cent", "a", board)

      assert [{score, %{id: id}} | _] =
               Board.match(@root, "checkout total is off by one cent", board)

      assert id == card.id
      assert score >= Board.strong_threshold()
    end

    test "never matches across project roots", %{board: board} do
      assert [] = Board.match("/tmp/other-project", "fix login button mobile", board)
    end
  end

  describe "snapshot" do
    test "projects cards without turn bodies but with a turn count", %{board: board} do
      {:ok, card} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, _} = Board.attach_turn(card.id, "still broken after the deploy", "agent-a", board)
      {:ok, _} = Board.attach_turn(card.id, "still broken on iphone", "agent-a", board)

      assert %{cards: [projected]} = Board.snapshot(@root, board)
      refute Map.has_key?(projected, :turns)
      assert projected.turns_count == 2

      assert %{
               id: _,
               title: _,
               status: _,
               owner_agent: _,
               project_root: _,
               opened_at: _,
               updated_at: _,
               resurrected: _
             } = projected
    end

    test "scopes to one project root", %{board: board} do
      {:ok, _} = Board.open(@root, "Fix the login button on mobile", [], board)
      {:ok, _} = Board.open("/tmp/other-project", "Ship the billing export", [], board)

      assert %{cards: [%{project_root: @root}]} = Board.snapshot(@root, board)
      assert %{cards: cards} = Board.snapshot(nil, board)
      assert length(cards) == 2
    end
  end
end
