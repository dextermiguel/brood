defmodule Brood.Server.SubagentMonitorTest do
  # Not async: drives the real Agents GenServer and, for the relay tests,
  # real Conversation processes registered under it.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Conversation, ConversationStore}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-subagent-monitor-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    :ok
  end

  test "a report back to the parent settles the monitor" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    {:ok, child} = Agents.create()
    _ = Agents.context(child.id)
    on_exit(fn -> Agents.delete(parent.id) end)
    on_exit(fn -> Agents.delete(child.id) end)

    :sys.replace_state(Agents, fn state ->
      %{state | monitors: Map.put(state.monitors, child.id, %{parent: parent.id, nudged: false})}
    end)

    :ok = Agents.send(child.id, parent.id, "done: findings attached", 0)
    assert :sys.get_state(Agents).monitors[child.id] == nil
  end

  test "messages to active subagents steer rather than queue" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    {:ok, child} = Agents.create()
    _ = Agents.context(child.id)
    on_exit(fn -> Agents.delete(parent.id) end)
    on_exit(fn -> Agents.delete(child.id) end)

    :ok = AgentMetadata.update(child.id, %{subagent: true, parent_id: parent.id})

    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, child.id)
    :sys.replace_state(pid, &Map.put(&1, :task, :running))

    assert :ok = Agents.send(parent.id, child.id, "change direction", 0)
    state = :sys.get_state(pid)

    assert state.inbox == []
    assert [%{sender: sender, text: "change direction"}] = state.steer_queue
    assert sender == parent.id
  end

  test "spawning a subagent arms a report monitor" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    {:ok, child_id} = Agents.spawn(parent.id, "map the client keybinds")
    on_exit(fn -> Agents.delete(child_id) end)

    assert %{parent: parent_id, nudged: false} = :sys.get_state(Agents).monitors[child_id]
    assert parent_id == parent.id
  end

  test "a subagent's settled reply is relayed to its parent's inbox automatically" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "relay-child-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    inference = fn _ -> {:ok, %{text: "findings: the fix is in prompt.ex"}} end

    {:ok, child} =
      Conversation.start_link(name: nil, agent_id: child_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("investigate the crash", child)
    assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)

    assert eventually(fn ->
             {:ok, %{messages: messages}} = Agents.snapshot(parent.id)

             Enum.any?(
               messages,
               &(&1[:text] =~ "[from: #{child_id}]" and
                   &1[:text] =~ "findings: the fix is in prompt.ex")
             )
           end)
  end

  test "a plain (non-subagent) conversation settling relays nothing" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)

    plain_id = "plain-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(plain_id)
    on_exit(fn -> Agents.delete(plain_id) end)

    inference = fn _ -> {:ok, %{text: "no parent to tell"}} end

    {:ok, plain} =
      Conversation.start_link(name: nil, agent_id: plain_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("just work alone", plain)
    assert eventually(fn -> Conversation.snapshot(plain).status == "idle" end)

    # Give the (absent) relay cast every chance to have landed, then confirm
    # the untouched agent's transcript never received it.
    Process.sleep(100)
    {:ok, %{messages: messages}} = Agents.snapshot(agent.id)
    refute Enum.any?(messages, &(&1[:text] =~ "no parent to tell"))
  end

  test "a settled subagent on disk is not relayed until backfill is asked for" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "quiet-boot-child-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "leftover report must not auto-fire"},
        child_id
      )

    Process.sleep(200)
    {:ok, %{messages: messages}} = Agents.snapshot(parent.id)
    refute Enum.any?(messages, &(&1[:text] =~ "leftover report must not auto-fire"))
  end

  test "backfill delivers a settled subagent's report that never got relayed" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "backfill-child-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    # No live Conversation process for child_id at all - this is the shape a
    # subagent that settled on a previous (relay-less) boot and was never
    # woken since actually has on disk.
    :ok =
      ConversationStore.append_message(%{role: "user", text: "investigate the outage"}, child_id)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "root cause: stale config cache"},
        child_id
      )

    GenServer.cast(Agents, :backfill_settle_relays)

    assert eventually(fn ->
             {:ok, %{messages: messages}} = Agents.snapshot(parent.id)

             Enum.any?(
               messages,
               &(&1[:text] =~ "[from: #{child_id}]" and
                   &1[:text] =~ "root cause: stale config cache")
             )
           end)
  end

  test "backfill is safe to run more than once: no duplicate relay message" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "backfill-dedupe-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "second backfill must not duplicate this"},
        child_id
      )

    overlapping_backfills()

    assert eventually(fn ->
             {:ok, %{messages: messages}} = Agents.snapshot(parent.id)
             Enum.any?(messages, &(&1[:text] =~ "second backfill must not duplicate this"))
           end)

    # Run it again - the first run's relay is already in the parent's
    # transcript, so this must be recognized as already-delivered, not resent.
    GenServer.cast(Agents, :backfill_settle_relays)
    Process.sleep(150)

    {:ok, %{messages: messages}} = Agents.snapshot(parent.id)
    matches = Enum.count(messages, &(&1[:text] =~ "second backfill must not duplicate this"))
    assert matches == 1
  end

  test "overlapping backfills enqueue one report while the parent is busy" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child = "busy-backfill-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child)
    :ok = AgentMetadata.update(child, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child) end)

    pid = Agents.inventory()[parent.id]
    :sys.replace_state(pid, &Map.put(&1, :task, :running))
    :ok = ConversationStore.append_message(%{role: "assistant", text: "first"}, child)
    overlapping_backfills()
    _ = Conversation.snapshot(pid)
    assert [%{sender: ^child, text: "first"}] = ConversationStore.journaled_inbox(parent.id)

    :ok = ConversationStore.append_message(%{role: "assistant", text: "second"}, child)
    overlapping_backfills()
    assert {:ok, :accepted} = Conversation.deliver(child, "second", 8, pid)
    _ = Conversation.snapshot(pid)

    # A distinct reply and a deliberate peer send with identical text both survive.
    assert Enum.map(ConversationStore.journaled_inbox(parent.id), & &1.text) ==
             ["first", "second", "second"]
  end

  defp overlapping_backfills do
    :ok = :sys.suspend(Agents)

    try do
      GenServer.cast(Agents, :backfill_settle_relays)
      GenServer.cast(Agents, :backfill_settle_relays)
    after
      :ok = :sys.resume(Agents)
    end

    # Wait for both scans, then for the relays they post to Agents itself.
    _ = Agents.inventory()
    _ = Agents.inventory()
  end

  test "backfill relays a settled reply even with a distill system row trailing it" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "backfill-distill-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "trailing distill must not hide this reply"},
        child_id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "system", kind: "distill", text: "◇ Distilled · 2 → 3 block(s)"},
        child_id
      )

    GenServer.cast(Agents, :backfill_settle_relays)

    assert eventually(fn ->
             {:ok, %{messages: messages}} = Agents.snapshot(parent.id)

             Enum.any?(
               messages,
               &(&1[:text] =~ "[from: #{child_id}]" and
                   &1[:text] =~ "trailing distill must not hide this reply")
             )
           end)
  end

  test "backfill relays a settled reply behind a trailing crash notice and background-job row" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "backfill-crash-bg-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "reply behind crash and bg rows"},
        child_id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "system", text: "The assistant run failed before completing: timeout"},
        child_id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "user", kind: "background", text: "[background job]\n\nfull suite passed"},
        child_id
      )

    GenServer.cast(Agents, :backfill_settle_relays)

    assert eventually(fn ->
             {:ok, %{messages: messages}} = Agents.snapshot(parent.id)

             Enum.any?(
               messages,
               &(&1[:text] =~ "[from: #{child_id}]" and
                   &1[:text] =~ "reply behind crash and bg rows")
             )
           end)
  end

  test "backfill does not double-relay a child that answered a genuine new task after settling" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    child_id = "backfill-new-task-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent.id})
    on_exit(fn -> Agents.delete(child_id) end)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "first settled reply"},
        child_id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "one more thing: also check the retries"},
        child_id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "checked retries: they are capped at 3"},
        child_id
      )

    GenServer.cast(Agents, :backfill_settle_relays)

    assert eventually(fn ->
             {:ok, %{messages: messages}} = Agents.snapshot(parent.id)

             Enum.any?(
               messages,
               &(&1[:text] =~ "[from: #{child_id}]" and
                   &1[:text] =~ "checked retries: they are capped at 3")
             )
           end)

    # The stale first reply must never have been relayed on its own.
    {:ok, %{messages: parent_messages}} = Agents.snapshot(parent.id)
    refute Enum.any?(parent_messages, &(&1[:text] =~ "first settled reply"))
  end

  test "backfill never relays a non-subagent, even one with a parent_id set" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    on_exit(fn -> Agents.delete(parent.id) end)

    plain_id = "backfill-plain-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(plain_id)
    :ok = AgentMetadata.update(plain_id, %{subagent: false, parent_id: parent.id})
    on_exit(fn -> Agents.delete(plain_id) end)

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "peer note, not a subagent report"},
        plain_id
      )

    GenServer.cast(Agents, :backfill_settle_relays)
    Process.sleep(150)

    {:ok, %{messages: messages}} = Agents.snapshot(parent.id)
    refute Enum.any?(messages, &(&1[:text] =~ "peer note, not a subagent report"))
  end

  test "backfill does not relay a subagent that is still running" do
    {:ok, parent} = Agents.create()
    _ = Agents.context(parent.id)
    {:ok, child} = Agents.create()
    _ = Agents.context(child.id)
    on_exit(fn -> Agents.delete(parent.id) end)
    on_exit(fn -> Agents.delete(child.id) end)

    :ok = AgentMetadata.update(child.id, %{subagent: true, parent_id: parent.id})

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "not actually settled yet"},
        child.id
      )

    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, child.id)
    :sys.replace_state(pid, &Map.put(&1, :task, :running))

    GenServer.cast(Agents, :backfill_settle_relays)
    Process.sleep(150)

    {:ok, %{messages: messages}} = Agents.snapshot(parent.id)
    refute Enum.any?(messages, &(&1[:text] =~ "not actually settled yet"))
  end

  defp eventually(check, attempts \\ 40) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(check, attempts - 1)
    end
  end
end
