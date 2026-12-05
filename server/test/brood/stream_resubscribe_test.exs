defmodule Brood.Server.StreamResubscribeTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Agents, Conversation, ConversationStore}

  # Regression: a conversation process that crashes is restarted by its
  # supervisor with an empty subscriber set. Terminal subscribers used to stay
  # detached until a request-path heal (opening the agent list and back), so
  # streaming silently died while queries kept working. The replacement must
  # announce itself to Agents and stream to existing subscribers on its own.
  @tag :tmp_dir
  test "a crashed conversation's replacement re-attaches terminal subscribers", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    {:ok, _} = Agents.update_metadata(agent.id, %{permission_mode: "allow_all"})
    :ok = Agents.subscribe(self())

    state = :sys.get_state(Agents)
    pid = state.agents[agent.id]
    assert is_pid(pid)

    # Seed durable context that the replacement must replay after the crash.
    :ok = ConversationStore.append_message(%{role: "user", text: "remember alpha"}, agent.id)
    :ok = ConversationStore.append_message(%{role: "assistant", text: "remember beta"}, agent.id)

    repl = Conversation.repl(pid)
    assert {:ok, _} = AgentRepl.eval(repl, "alias String, as: CrashAlias")
    assert {:ok, "42"} = AgentRepl.eval(repl, "crash_binding = 42")

    # Sanity: the subscription streams before the crash.
    Conversation.notify(%{event: "probe.before"}, pid)
    assert_receive {:conversation_event, %{event: "probe.before"}}, 2_000

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000

    crash = wait_for_crash(agent.id)
    assert crash["event"] == "conversation.crashed"
    assert crash["crashed_pid"] == inspect(pid)
    assert crash["reason"] == "killed"

    assert [%{role: "system", text: text}] =
             ConversationStore.search("conversation crashed", agent_id: agent.id)

    assert text =~ "killed"

    restarted = wait_for_restart(agent.id, pid)
    wait_for_subscription(restarted)

    assert Enum.map(Conversation.snapshot(restarted).messages, &Map.take(&1, [:role, :text])) == [
             %{role: "user", text: "remember alpha"},
             %{role: "assistant", text: "remember beta"}
           ]

    restarted_repl = Conversation.repl(restarted)

    assert {:ok, ~S|"RESTORED"|} =
             AgentRepl.eval(restarted_repl, ~S|CrashAlias.upcase("restored")|)

    assert {:ok, "42"} = AgentRepl.eval(restarted_repl, "crash_binding")

    # No snapshot/submit heal on purpose: the announcement alone must restore
    # the stream.
    Conversation.notify(%{event: "probe.after"}, restarted)
    assert_receive {:conversation_event, %{event: "probe.after"}}, 2_000
  end

  defp wait_for_crash(id, attempts \\ 100)
  defp wait_for_crash(_id, 0), do: flunk("conversation crash was not retained")

  defp wait_for_crash(id, attempts) do
    crash =
      ConversationStore.path(id)
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["event"] == "conversation.crashed"))

    if crash do
      crash
    else
      Process.sleep(20)
      wait_for_crash(id, attempts - 1)
    end
  end

  defp wait_for_restart(id, old_pid, attempts \\ 100)
  defp wait_for_restart(_id, _old_pid, 0), do: flunk("conversation was not restarted")

  defp wait_for_restart(id, old_pid, attempts) do
    case Registry.lookup(Brood.Server.AgentRegistry, id) do
      [{pid, _}] when pid != old_pid ->
        pid

      _ ->
        Process.sleep(20)
        wait_for_restart(id, old_pid, attempts - 1)
    end
  end

  defp wait_for_subscription(conversation, attempts \\ 100)

  defp wait_for_subscription(_conversation, 0),
    do: flunk("restarted conversation never re-attached the subscriber")

  defp wait_for_subscription(conversation, attempts) do
    if MapSet.member?(:sys.get_state(conversation).subscribers, self()) do
      :ok
    else
      Process.sleep(20)
      wait_for_subscription(conversation, attempts - 1)
    end
  end
end
