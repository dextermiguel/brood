defmodule Brood.PromptRosterTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Conversation, ConversationStore, Prompt}

  test "a created named agent in the same project appears in the runtime roster" do
    root = unique_root()
    {:ok, agent} = Agents.create(project_root: root)
    on_exit(fn -> Agents.delete(agent.id) end)

    name = unique_name("alpha")
    {:ok, _} = Agents.update_metadata(agent.id, %{name: name, description: "Self"})

    names = roster_names(runtime_context(root, agent.id))
    assert name in names
  end

  test "an archived named agent does not appear in the runtime roster" do
    root = unique_root()
    {:ok, live} = Agents.create(project_root: root)
    {:ok, filed} = Agents.create(project_root: root)

    on_exit(fn ->
      Agents.delete(live.id)
      Agents.delete(filed.id)
    end)

    live_name = unique_name("live")
    filed_name = unique_name("filed")
    {:ok, _} = Agents.update_metadata(live.id, %{name: live_name, description: "Live"})

    {:ok, _} =
      Agents.update_metadata(filed.id, %{name: filed_name, description: "Filed", archived: true})

    names = roster_names(runtime_context(root, live.id))
    assert live_name in names
    refute filed_name in names
  end

  test "directories under agents that are not in inventory do not appear in the runtime roster" do
    root = unique_root()
    {:ok, agent} = Agents.create(project_root: root)
    on_exit(fn -> Agents.delete(agent.id) end)

    live_name = unique_name("kept")
    {:ok, _} = Agents.update_metadata(agent.id, %{name: live_name, description: "Kept"})

    orphan_id = "roster-orphan-#{System.unique_integer([:positive])}"
    orphan_name = unique_name("ghost")

    :ok =
      AgentMetadata.create(orphan_id, %{
        name: orphan_name,
        description: "Ghost",
        project_root: root
      })

    path = ConversationStore.path(orphan_id)
    File.mkdir_p!(Path.dirname(path))
    File.touch!(path)

    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(orphan_id))) end)

    assert orphan_id in ConversationStore.agent_ids()

    names = roster_names(runtime_context(root, agent.id))
    assert live_name in names
    refute orphan_name in names
  end

  test "Agents.list still includes archived agents" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    {:ok, _} = Agents.update_metadata(agent.id, %{archived: true})
    id = agent.id
    assert %{id: ^id, archived: true} = Enum.find(Agents.list(), &(&1.id == id))
  end

  test "compose loads named agents from inventory when agents are omitted" do
    root = unique_root()
    {:ok, self_agent} = Agents.create(project_root: root)
    {:ok, peer} = Agents.create(project_root: root)
    {:ok, unnamed} = Agents.create(project_root: root)

    on_exit(fn ->
      Enum.each([self_agent, peer, unnamed], &Agents.delete(&1.id))
    end)

    self_name = unique_name("disk-alpha")
    peer_name = unique_name("disk-zeta")
    {:ok, _} = Agents.update_metadata(self_agent.id, %{name: self_name, description: "Self"})
    {:ok, _} = Agents.update_metadata(peer.id, %{name: peer_name, description: "Peer"})
    {:ok, _} = Agents.close(peer.id)

    names = roster_names(runtime_context(root, self_agent.id))
    assert self_name in names
    refute peer_name in names
    refute unnamed.id in names
  end

  test "runtime roster reports live running, compacting, idle, and inactive status from inside a conversation" do
    root = unique_root()
    {:ok, observer} = Agents.create(project_root: root)
    {:ok, runner} = Agents.create(project_root: root)
    {:ok, compactor} = Agents.create(project_root: root)
    {:ok, closed} = Agents.create(project_root: root)

    on_exit(fn ->
      Enum.each([observer, runner, compactor, closed], &Agents.delete(&1.id))
    end)

    names =
      for {agent, label} <- [
            {observer, "observer"},
            {runner, "runner"},
            {compactor, "compactor"},
            {closed, "closed"}
          ],
          into: %{} do
        name = unique_name(label)
        {:ok, _} = Agents.update_metadata(agent.id, %{name: name, description: label})
        {label, name}
      end

    # Pinned so the closed lane stays listed and its status is observable.
    {:ok, _} = Agents.update_metadata(closed.id, %{pinned: true})
    _ = Agents.context(closed.id)
    {:ok, _} = Agents.close(closed.id)

    test_pid = self()
    runner_pid = conversation_pid(runner.id)

    :sys.replace_state(runner_pid, fn state ->
      Map.put(state, :inference, fn _messages ->
        send(test_pid, :runner_started)

        receive do
          :release -> {:ok, "released"}
        end
      end)
    end)

    {:ok, _} = Conversation.submit("work", runner_pid)
    assert_receive :runner_started, 2_000

    compactor_pid = conversation_pid(compactor.id)
    fake_compact = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(fake_compact, :kill) end)

    :sys.replace_state(compactor_pid, fn state ->
      Map.put(state, :compact_task, %{ref: make_ref(), pid: fake_compact})
    end)

    # Any callback publishes the post-callback status.
    _ = Conversation.snapshot(compactor_pid)
    observer_pid = conversation_pid(observer.id)

    # Compose runs inside the conversation process. Reading the roster there
    # must not call back into any conversation GenServer (including itself).
    runtime =
      inside(observer_pid, fn ->
        Prompt.runtime_context(
          project_root: root,
          agent_id: observer.id,
          skills: [],
          templates: [],
          mcp: []
        )
      end)

    statuses = roster_statuses(runtime)
    assert statuses[names["runner"]] == "running"
    assert statuses[names["compactor"]] == "compacting"
    assert statuses[names["observer"]] =~ "idle"
    assert statuses[names["closed"]] == "inactive"

    send(runner_task_pid(runner_pid), :release)

    assert eventually(fn ->
             roster_statuses(runtime_context(root, observer.id))[names["runner"]] == "idle"
           end)
  end

  test "a crashed running conversation never leaves a stale running status" do
    root = unique_root()
    {:ok, observer} = Agents.create(project_root: root)
    {:ok, runner} = Agents.create(project_root: root)
    on_exit(fn -> Enum.each([observer, runner], &Agents.delete(&1.id)) end)

    name = unique_name("crasher")
    {:ok, _} = Agents.update_metadata(runner.id, %{name: name, description: "crash"})
    _ = Agents.context(observer.id)
    runner_pid = conversation_pid(runner.id)

    test_pid = self()

    :sys.replace_state(runner_pid, fn state ->
      Map.put(state, :inference, fn _ ->
        send(test_pid, {:runner_task, self()})
        Process.sleep(:infinity)
      end)
    end)

    {:ok, _} = Conversation.submit("work", runner_pid)
    assert_receive {:runner_task, task}, 2_000
    # async_nolink: the inference task outlives a killed conversation.
    on_exit(fn -> Process.exit(task, :kill) end)

    assert eventually(fn ->
             roster_statuses(runtime_context(root, observer.id))[name] == "running"
           end)

    Process.exit(runner_pid, :kill)

    assert eventually(fn ->
             status = roster_statuses(runtime_context(root, observer.id))[name]
             status != "running"
           end)

    refute Brood.Server.LiveStatus.status(runner.id, runner_pid)
  end

  test "a restarted conversation's live status shows even while inventory holds the dead pid" do
    root = unique_root()
    {:ok, observer} = Agents.create(project_root: root)
    {:ok, runner} = Agents.create(project_root: root)
    on_exit(fn -> Enum.each([observer, runner], &Agents.delete(&1.id)) end)

    name = unique_name("restarted")
    {:ok, _} = Agents.update_metadata(runner.id, %{name: name, description: "restart"})
    _ = Agents.context(observer.id)
    old_pid = conversation_pid(runner.id)
    ref = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 2_000

    assert eventually(fn ->
             match?(
               [{pid, _}] when pid != old_pid,
               Registry.lookup(Brood.Server.AgentRegistry, runner.id)
             )
           end)

    [{new_pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, runner.id)
    test_pid = self()

    :sys.replace_state(new_pid, fn state ->
      Map.put(state, :inference, fn _ ->
        send(test_pid, {:runner_task, self()})
        Process.sleep(:infinity)
      end)
    end)

    {:ok, _} = Conversation.submit("work", new_pid)
    assert_receive {:runner_task, task}, 2_000
    on_exit(fn -> Process.exit(task, :kill) end)

    # The restart window: Agents still caches the dead pid.
    :sys.replace_state(Agents, fn state -> put_in(state, [:agents, runner.id], old_pid) end)
    on_exit(fn -> GenServer.cast(Agents, {:conversation_started, runner.id, new_pid}) end)

    assert roster_statuses(runtime_context(root, observer.id))[name] == "running"
  end

  defp conversation_pid(id) do
    _ = Agents.context(id)
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, id)
    pid
  end

  defp runner_task_pid(conversation_pid) do
    %{task: %{pid: pid}} = :sys.get_state(conversation_pid)
    pid
  end

  defp inside(pid, fun) do
    test_pid = self()
    ref = make_ref()

    :sys.replace_state(
      pid,
      fn state ->
        send(test_pid, {ref, fun.()})
        state
      end,
      5_000
    )

    assert_receive {^ref, result}, 5_000
    result
  end

  defp roster_statuses(runtime) do
    case String.split(runtime, "## Named roster\n", parts: 2) do
      [_, rest] ->
        rest
        |> String.split("\n")
        |> Enum.flat_map(fn line ->
          case Regex.run(~r/^- (.+?) \(([^)]*)\)/, line) do
            [_, name, status] -> [{name, status}]
            _ -> []
          end
        end)
        |> Map.new()

      _ ->
        %{}
    end
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(fun, attempts - 1)
    end
  end

  defp runtime_context(root, agent_id) do
    Prompt.runtime_context(
      project_root: root,
      agent_id: agent_id,
      skills: [],
      templates: [],
      mcp: []
    )
  end

  defp roster_names(runtime) do
    case String.split(runtime, "## Named roster\n", parts: 2) do
      [_, rest] ->
        rest
        |> String.split("\n")
        |> Enum.map(&roster_line_name/1)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp roster_line_name("- " <> rest) do
    case String.split(rest, " (", parts: 2) do
      [name, _] -> name
      _ -> nil
    end
  end

  defp roster_line_name(_), do: nil

  defp unique_root do
    root = Path.join(System.tmp_dir!(), "prompt-roster-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp unique_name(prefix) do
    "#{prefix}-#{System.unique_integer([:positive])}"
  end
end
