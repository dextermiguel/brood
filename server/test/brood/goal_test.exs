defmodule Brood.Server.GoalTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Conversation, Goal, LiveStatus}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-goal-#{System.unique_integer([:positive])}")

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

    :ok = AgentMetadata.create("goal-agent")
    %{agent: "goal-agent"}
  end

  test "split_status strips trailer and reports decision" do
    assert {"hello", :continue} =
             Goal.split_status("hello\n<goal-status>continue</goal-status>")

    assert {"done", :complete} = Goal.split_status("done\n<goal-status>complete</goal-status>")
    assert {"nope", :missing} = Goal.split_status("nope")
  end

  test "set goal persists, injects reminder, continues then completes", %{agent: agent} do
    parent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    inference = fn messages ->
      n = Agent.get_and_update(counter, fn x -> {x, x + 1} end)
      send(parent, {:infer, n, List.last(messages).text})

      text =
        if n == 0 do
          "step one\n<goal-status>continue</goal-status>"
        else
          "all done\n<goal-status>complete</goal-status>"
        end

      {:ok, text}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent, store: true, inference: inference)

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, %{goal: "ship search", goal_status: "active", status: "running"}} =
             Conversation.set_goal("ship search", conversation)

    assert_receive {:conversation_event, %{event: "goal.updated", goal: %{goal_status: "active"}}}
    assert_receive {:infer, 0, reminder} when is_binary(reminder)
    assert reminder =~ "Standing goal"

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "step one"}}}

    # continuation turn
    assert_receive {:infer, 1, cont} when is_binary(cont)
    assert cont =~ "remains active" or cont =~ "Standing goal"

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "all done"}}}

    assert_receive {:conversation_event,
                    %{event: "goal.updated", goal: %{goal_status: "complete"}}}

    snap = Conversation.snapshot(conversation)
    assert snap.goal_status == "complete"
    assert snap.goal == "ship search"
    # assistant trailers are stripped before persistence
    assistant = Enum.filter(snap.messages, &(&1.role == "assistant"))
    assert Enum.map(assistant, & &1.text) == ["step one", "all done"]
    refute Enum.any?(assistant, &String.contains?(&1.text, "goal-status"))

    meta = AgentMetadata.load(agent)
    assert meta.goal_status == "complete"
    assert meta.goal_turns >= 1
  end

  test "missing trailer pauses the goal", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "I forgot the trailer"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.set_goal("do thing", conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert_receive {:conversation_event,
                    %{event: "goal.updated", goal: %{goal_status: "paused"}}},
                   1_000

    assert %{goal_status: "paused"} = Conversation.snapshot(conversation)
  end

  test "turn budget pauses the loop", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "more\n<goal-status>continue</goal-status>"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    # Pretend we are one turn from the cap.
    :ok =
      AgentMetadata.update(agent, %{
        goal: "endless",
        goal_status: "active",
        goal_turns: Goal.max_turns() - 1
      })

    assert {:ok, _} = Conversation.resume_goal(conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert_receive {:conversation_event,
                    %{event: "goal.updated", goal: %{goal_status: "paused"}}},
                   1_000

    assert Conversation.snapshot(conversation).goal_status == "paused"
  end

  test "clear removes the goal", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "x\n<goal-status>continue</goal-status>"} end
      )

    assert {:ok, _} = Conversation.set_goal("temp", conversation)
    # Wait for first settle-ish or just clear while running/idle
    Process.sleep(50)
    assert {:ok, snap} = Conversation.clear_goal(conversation)
    assert snap.goal == ""
    assert snap.goal_status == "none"
  end

  test "goal survives reload via metadata", %{agent: agent} do
    :ok =
      AgentMetadata.update(agent, %{
        goal: "persisted objective",
        goal_status: "paused",
        goal_turns: 3
      })

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "ok"} end
      )

    assert %{goal: "persisted objective", goal_status: "paused", goal_turns: 3} =
             Conversation.snapshot(conversation)
  end

  test "a trailer-only continue after a tool round parks on active children instead of compacting",
       %{agent: agent} do
    meta = AgentMetadata.load(agent)
    :ok = AgentMetadata.update(agent, %{context_limit: 10_000})
    test_pid = self()

    on_exit(fn ->
      AgentMetadata.put_context_limit(meta.provider, meta.model, nil)
      Application.delete_env(:brood_server, :compaction_inference)
    end)

    Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
      send(test_pid, :compacted)
      {:ok, "### Goal\nkeep going"}
    end)

    child_id = "trailer-child-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(child_id)
    :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: agent})

    child_inference = fn _ ->
      send(test_pid, {:child_task, self()})
      Process.sleep(:infinity)
    end

    {:ok, child} =
      Conversation.start_link(
        name: nil,
        agent_id: child_id,
        store: false,
        inference: child_inference
      )

    {:ok, _} = Conversation.submit("work", child)
    assert_receive {:child_task, task}, 2_000
    on_exit(fn -> Process.exit(task, :kill) end)

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    inference = fn _messages, _on_delta, on_tool, _halt? ->
      n = Agent.get_and_update(calls, fn x -> {x, x + 1} end)
      send(test_pid, {:parent_call, n})
      output = String.duplicate("x", 40_000)
      on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c#{n}", code: "read()"})

      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: "c#{n}",
        code: "read()",
        status: "success",
        output: output
      })

      {:ok, %{text: "<goal-status>continue</goal-status>", input_tokens: 9_000}}
    end

    {:ok, parent} =
      Conversation.start_link(name: nil, agent_id: agent, store: false, inference: inference)

    :ok = Conversation.subscribe(self(), parent)
    assert {:ok, _} = Conversation.set_goal("coordinate", parent)
    assert_receive {:parent_call, 0}, 2_000
    assert_receive {:conversation_event, %{event: "goal.waiting"}}, 2_000

    refute_receive :compacted, 300
    refute_receive {:parent_call, 1}, 100
    assert AgentMetadata.load(agent).goal_turns == 0
  end

  test "a continue waiting on an in-flight delivery does not trigger post-turn compaction",
       %{agent: agent} do
    meta = AgentMetadata.load(agent)
    :ok = AgentMetadata.update(agent, %{context_limit: 10_000})
    test_pid = self()

    on_exit(fn ->
      AgentMetadata.put_context_limit(meta.provider, meta.model, nil)
      Application.delete_env(:brood_server, :compaction_inference)
    end)

    Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
      send(test_pid, :compacted)
      {:ok, "### Goal\nkeep going"}
    end)

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    inference = fn _messages, _on_delta, on_tool, _halt? ->
      n = Agent.get_and_update(calls, fn x -> {x, x + 1} end)
      send(test_pid, {:parent_call, n})
      output = String.duplicate("x", 40_000)
      on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c#{n}", code: "read()"})

      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: "c#{n}",
        code: "read()",
        status: "success",
        output: output
      })

      {:ok, %{text: "<goal-status>continue</goal-status>", input_tokens: 9_000}}
    end

    {:ok, parent} =
      Conversation.start_link(name: nil, agent_id: agent, store: false, inference: inference)

    # A report still being retried into the parent (no active child at all).
    delivery = start_fake_delivery(parent)
    :ok = Conversation.subscribe(self(), parent)
    assert {:ok, _} = Conversation.set_goal("coordinate", parent)
    assert_receive {:parent_call, 0}, 2_000

    refute_receive :compacted, 300
    refute_receive {:parent_call, 1}, 100
    assert AgentMetadata.load(agent).goal_turns == 0

    # The delivery resolving resumes the goal.
    Process.exit(delivery, :kill)
    assert_receive {:parent_call, 1}, 3_000
  end

  # A process standing in for a retry task delivering into `target`.
  defp start_fake_delivery(target) do
    test_pid = self()

    pid =
      spawn(fn ->
        {:ok, _} =
          Registry.register(
            Brood.Server.AgentRegistry,
            {:inflight_delivery, target, make_ref()},
            "sibling"
          )

        send(test_pid, {:registered, self()})

        receive do
          {:deliver_then_exit, text} ->
            Conversation.deliver("sibling", text, 1, target)

            Registry.unregister_match(
              Brood.Server.AgentRegistry,
              {:inflight_delivery, target, :_},
              :_
            )
        end
      end)

    assert_receive {:registered, ^pid}, 2_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  describe "standing goal waits on active child subagents" do
    setup do
      {:ok, parent} = Agents.create()
      parent_pid = live_pid(parent.id)
      on_exit(fn -> Agents.delete(parent.id) end)

      test_pid = self()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      # Turn 0 spawns work and asks to continue; every later turn finishes.
      inference = fn messages ->
        n = Agent.get_and_update(counter, fn x -> {x, x + 1} end)
        recent = messages |> Enum.take(-3) |> Enum.map_join("\n", &(&1[:text] || ""))
        send(test_pid, {:parent_infer, n, recent})

        if n == 0,
          do: {:ok, "spawned workers\n<goal-status>continue</goal-status>"},
          else: {:ok, "integrated\n<goal-status>complete</goal-status>"}
      end

      :sys.replace_state(parent_pid, &Map.put(&1, :inference, inference))
      :ok = Conversation.subscribe(self(), parent_pid)
      %{parent: parent.id, parent_pid: parent_pid}
    end

    test "a running child parks the goal until its relayed report wakes the parent", ctx do
      {child_id, child} = start_child(ctx.parent, fn -> {:ok, "child findings: 42"} end)

      assert {:ok, _} = Conversation.set_goal("coordinate workers", ctx.parent_pid)
      assert_receive {:parent_infer, 0, _}, 2_000
      assert_receive {:conversation_event, %{event: "goal.waiting", children: [^child_id]}}, 2_000

      # Parked: no goal turn spent, no reprompt, at rest.
      refute_receive {:parent_infer, 1, _}, 300
      assert AgentMetadata.load(ctx.parent).goal_turns == 0
      assert Conversation.snapshot(ctx.parent_pid).status == "idle"
      assert :sys.get_state(ctx.parent_pid).goal_waiting_children?

      release(child)

      assert_receive {:parent_infer, 1, woke_on}, 2_000
      assert woke_on =~ "child findings: 42"
      refute woke_on =~ continuation("coordinate workers")
      assert eventually(fn -> AgentMetadata.load(ctx.parent).goal_status == "complete" end)
      refute :sys.get_state(ctx.parent_pid).goal_waiting_children?
    end

    for {label, finish} <- [
          failed: quote(do: fn -> {:error, "provider exploded"} end),
          empty_reply: quote(do: fn -> {:ok, ""} end)
        ] do
      test "a child that stops without a report (#{label}) resumes the goal", ctx do
        {_child_id, child} = start_child(ctx.parent, unquote(finish))
        assert_goal_parked(ctx)

        release(child)
        assert_goal_resumed(ctx)
      end
    end

    test "a cancelled child resumes the goal", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "never sent"} end)
      assert_goal_parked(ctx)

      assert {:ok, _} = Conversation.cancel(child)
      assert_goal_resumed(ctx)
    end

    test "a crashed child resumes the goal", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "never sent"} end)
      assert_goal_parked(ctx)

      Process.unlink(child)
      Process.exit(child, :kill)
      assert_goal_resumed(ctx)
    end

    test "the goal keeps waiting until the last active child settles", ctx do
      {_a, first} = start_child(ctx.parent, fn -> {:error, "first failed"} end)
      {_b, second} = start_child(ctx.parent, fn -> {:error, "second failed"} end)
      assert_goal_parked(ctx)

      release(first)
      assert eventually(fn -> Conversation.snapshot(first).status == "idle" end)
      refute_receive {:parent_infer, 1, _}, 300
      assert AgentMetadata.load(ctx.parent).goal_turns == 0

      release(second)
      assert_goal_resumed(ctx)
    end

    test "a compacting child also parks the goal", ctx do
      child_id = "goal-child-#{System.unique_integer([:positive])}"
      :ok = AgentMetadata.create(child_id)
      :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: ctx.parent})

      {:ok, child} =
        Conversation.start_link(name: nil, agent_id: child_id, store: false, inference: nil)

      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)
      :sys.replace_state(child, &Map.put(&1, :compact_task, %{ref: make_ref(), pid: holder}))
      assert Conversation.snapshot(child).status == "compacting"

      assert_goal_parked(ctx)

      # Leaving compaction with nothing to relay must still wake the parent.
      :sys.replace_state(child, &Map.put(&1, :compact_task, nil))
      _ = Conversation.snapshot(child)
      assert_goal_resumed(ctx)
    end

    test "a child settling while the parent compacts resumes the goal after compaction", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:error, "child failed"} end)
      assert_goal_parked(ctx)

      ref = make_ref()
      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)

      :sys.replace_state(ctx.parent_pid, fn state ->
        compact = %{
          ref: ref,
          pid: holder,
          baseline: state.messages,
          dropped: [],
          handoff: nil,
          kept: [],
          before_tokens: 0,
          context_limit: nil,
          resume?: false,
          mid_turn?: false,
          automatic?: false,
          overflow_reason: nil,
          goal_decision: nil
        }

        Map.put(state, :compact_task, compact)
      end)

      release(child)
      assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)
      # The notice lands mid-compaction: not at rest, so no goal turn yet.
      refute_receive {:parent_infer, 1, _}, 300

      send(ctx.parent_pid, {ref, {:error, :summarizer_down}})
      assert_goal_resumed(ctx)
    end

    test "a parked parent is not reaped while its children run", ctx do
      {_child_id, _child} = start_child(ctx.parent, fn -> {:error, "late"} end)
      assert_goal_parked(ctx)

      stale = DateTime.utc_now() |> DateTime.add(-16, :minute) |> DateTime.to_iso8601()
      :ok = AgentMetadata.update(ctx.parent, %{last_received_at: stale})

      assert {:ok, reaped} = Agents.reap_idle()
      refute ctx.parent in reaped
      assert Process.alive?(ctx.parent_pid)
    end

    test "detaching the last awaited child resumes the former parent", ctx do
      # Reparent needs a registry-managed child.
      {:ok, managed} = Agents.create()
      child_id = managed.id
      on_exit(fn -> Agents.delete(child_id) end)
      :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: ctx.parent})
      child = live_pid(child_id)
      test_pid = self()

      :sys.replace_state(child, fn state ->
        Map.put(state, :inference, fn _ ->
          send(test_pid, {:managed_running, self()})
          Process.sleep(:infinity)
        end)
      end)

      {:ok, _} = Conversation.submit("long work", child)
      assert_receive {:managed_running, task}, 2_000
      on_exit(fn -> Process.exit(task, :kill) end)
      assert_goal_parked(ctx)

      assert {:ok, _} = Agents.reparent(ctx.parent, child_id, nil)
      assert_goal_resumed(ctx)
    end

    test "a sibling's silent stop does not overtake another child's in-flight report", ctx do
      {_a, first} = start_child(ctx.parent, fn -> {:error, "first failed silently"} end)
      {_b, second} = start_child(ctx.parent, fn -> {:ok, "second child report"} end)
      assert_goal_parked(ctx)

      # Hold Agents so both children go idle in the registry while the first
      # child's notice and the second child's report are still queued there.
      :ok = :sys.suspend(Agents)

      try do
        release(first)
        assert eventually(fn -> Conversation.snapshot(first).status == "idle" end)
        release(second)
        assert eventually(fn -> Conversation.snapshot(second).status == "idle" end)
      after
        :ok = :sys.resume(Agents)
      end

      assert_receive {:parent_infer, 1, woke_on}, 3_000
      assert woke_on =~ "second child report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "a deferred report relay still precedes the goal's resumption", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "deferred report"} end)
      assert_goal_parked(ctx)

      # Overload the parent's mailbox so the relay takes the retry path.
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        for _ <- 1..1_100, do: send(ctx.parent_pid, :mailbox_filler)
        release(child)
        assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)
        # Let Agents process the relay and the child's own notice.
        _ = :sys.get_state(Agents)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "deferred report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "work queued during a goal compaction runs even while children are active", ctx do
      {_child_id, _child} = start_child(ctx.parent, fn -> {:error, "late"} end)
      assert_goal_parked(ctx)

      ref = make_ref()
      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)

      :sys.replace_state(ctx.parent_pid, fn state ->
        compact = %{
          ref: ref,
          pid: holder,
          baseline: state.messages,
          dropped: [],
          handoff: nil,
          kept: [],
          before_tokens: 0,
          context_limit: nil,
          resume?: false,
          mid_turn?: false,
          automatic?: true,
          overflow_reason: nil,
          goal_decision: :continue
        }

        Map.put(state, :compact_task, compact)
      end)

      assert {:ok, _} =
               Conversation.deliver("user", "please also check the logs", 0, ctx.parent_pid)

      send(ctx.parent_pid, {ref, {:error, :summarizer_down}})

      assert_receive {:parent_infer, 1, woke_on}, 3_000
      assert woke_on =~ "please also check the logs"
      # The queued turn runs as a goal turn (no synthetic continuation prompt).
      refute woke_on =~ continuation("coordinate workers")
    end

    test "a report-woken goal turn counts toward the turn budget", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "report"} end)
      :ok = AgentMetadata.update(ctx.parent, %{goal_turns: 0})
      assert_goal_parked(ctx)

      release(child)
      assert_receive {:parent_infer, 1, _}, 2_000
      assert eventually(fn -> AgentMetadata.load(ctx.parent).goal_turns == 1 end)
    end

    test "cancelling a parked parent drops the wait", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:error, "late"} end)
      assert_goal_parked(ctx)

      assert {:ok, _} = Conversation.cancel(ctx.parent_pid)
      refute :sys.get_state(ctx.parent_pid).goal_waiting_children?
      assert AgentMetadata.load(ctx.parent).goal_status == "paused"

      release(child)
      refute_receive {:parent_infer, 1, _}, 400
    end

    test "clearing the goal drops the wait", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:error, "late"} end)
      assert_goal_parked(ctx)

      assert {:ok, _} = Conversation.clear_goal(ctx.parent_pid)
      refute :sys.get_state(ctx.parent_pid).goal_waiting_children?

      release(child)
      refute_receive {:parent_infer, 1, _}, 400
    end

    test "an idle child does not hold the goal back", ctx do
      child_id = "goal-idle-child-#{System.unique_integer([:positive])}"
      :ok = AgentMetadata.create(child_id)
      :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: ctx.parent})

      {:ok, _child} =
        Conversation.start_link(name: nil, agent_id: child_id, store: false, inference: nil)

      assert {:ok, _} = Conversation.set_goal("coordinate workers", ctx.parent_pid)
      assert_receive {:parent_infer, 0, _}, 2_000
      assert_receive {:parent_infer, 1, cont}, 2_000
      assert cont =~ continuation("coordinate workers")
    end

    test "a stale deferred relay mark never swallows the child's later silent stop", ctx do
      {child_id, child} = start_child(ctx.parent, nil)
      assert_goal_parked(ctx)
      always_continue(ctx)

      # The child has more queued work, so its first settlement relays a report
      # but keeps running (no settle notice for that settlement).
      {:ok, _} = Conversation.submit("follow-up work", child)
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        for _ <- 1..1_100, do: send(ctx.parent_pid, :mailbox_filler)
        release(child, {:ok, "first report"})
        assert_receive {:child_running, _second_task}, 2_000
        _ = :sys.get_state(Agents)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      # The deferred report wakes the parent, which re-parks on the busy child.
      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "first report"
      assert eventually(fn -> :sys.get_state(ctx.parent_pid).goal_waiting_children? end)
      assert [{^child_id, _}] = LiveStatus.active_children(ctx.parent)

      release(child, {:error, "second run failed"})
      assert_receive {:parent_infer, 2, cont}, 3_000
      assert cont =~ continuation("coordinate workers")
    end

    test "a report-woken loop pauses at the turn budget instead of parking again", ctx do
      {_a, reporter} = start_child(ctx.parent, fn -> {:ok, "partial report"} end)
      {_b, _busy} = start_child(ctx.parent, fn -> {:error, "late"} end)
      assert_goal_parked(ctx)
      always_continue(ctx)

      near_cap = Goal.max_turns() - 2
      :ok = AgentMetadata.update(ctx.parent, %{goal_turns: near_cap})

      :sys.replace_state(ctx.parent_pid, fn state ->
        %{state | settings: %{state.settings | goal_turns: near_cap}}
      end)

      release(reporter)
      assert_receive {:parent_infer, 1, _}, 3_000

      assert_receive {:conversation_event,
                      %{event: "goal.updated", goal: %{goal_status: "paused"}}},
                     3_000

      refute :sys.get_state(ctx.parent_pid).goal_waiting_children?
      refute_receive {:conversation_event, %{event: "goal.waiting"}}, 200
    end

    test "a restarted status table is refilled and cannot swallow a settle notice", ctx do
      child_id = "goal-child-#{System.unique_integer([:positive])}"
      {_child_id, child} = start_child(ctx.parent, fn -> {:error, "silent"} end, child_id)
      assert_goal_parked(ctx)

      owner = Process.whereis(LiveStatus)
      Process.exit(owner, :kill)

      assert eventually(fn ->
               pid = Process.whereis(LiveStatus)
               is_pid(pid) and pid != owner
             end)

      # Conversations republish their rows into the fresh table.
      assert eventually(fn -> LiveStatus.status(child_id, child) == "running" end)

      # Even if the row is lost again, the child's own memory drives the
      # running -> idle notice that wakes the parked parent.
      :ets.delete(:brood_live_status, child_id)
      release(child)
      assert_goal_resumed(ctx)
    end

    test "a report queued during a goal compaction runs before any continuation", ctx do
      :ok =
        AgentMetadata.update(ctx.parent, %{
          goal: "coordinate workers",
          goal_status: "active",
          goal_turns: 0
        })

      ref = make_ref()
      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)

      :sys.replace_state(ctx.parent_pid, fn state ->
        compact = %{
          ref: ref,
          pid: holder,
          baseline: state.messages,
          dropped: [],
          handoff: nil,
          kept: [],
          before_tokens: 0,
          context_limit: nil,
          resume?: false,
          mid_turn?: false,
          automatic?: true,
          overflow_reason: nil,
          goal_decision: :continue
        }

        state
        |> Map.put(:settings, AgentMetadata.load(ctx.parent))
        |> Map.put(:compact_task, compact)
      end)

      # Turn numbering: this is the parent's first inference in this test.
      assert {:ok, _} = Conversation.deliver("child-x", "last child report", 0, ctx.parent_pid)
      send(ctx.parent_pid, {ref, {:error, :summarizer_down}})

      assert_receive {:parent_infer, 0, woke_on}, 3_000
      assert woke_on =~ "last child report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "resuming a parked goal starts the budget at zero", ctx do
      {_child_id, _child} = start_child(ctx.parent, fn -> {:error, "late"} end)
      assert_goal_parked(ctx)

      assert {:ok, _} = Conversation.resume_goal(ctx.parent_pid)
      assert_receive {:parent_infer, 1, _}, 2_000
      assert eventually(fn -> AgentMetadata.load(ctx.parent).goal_status == "complete" end)
      assert AgentMetadata.load(ctx.parent).goal_turns == 0
    end

    test "a silent settlement never overtakes the same child's still-deferred report", ctx do
      {child_id, child} = start_child(ctx.parent, nil)
      assert_goal_parked(ctx)
      always_continue(ctx)

      {:ok, _} = Conversation.submit("follow-up work", child)
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        for _ <- 1..1_100, do: send(ctx.parent_pid, :mailbox_filler)
        # First settlement relays a report that must be retried (parent is
        # overloaded); the child keeps running its queued work.
        release(child, {:ok, "first report"})
        assert_receive {:child_running, _second_task}, 2_000
        # Its second run stops silently while that report is still pending.
        release(child, {:error, "second run failed"})
        assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)

        assert eventually(fn ->
                 match?(%{held?: true}, Map.get(:sys.get_state(Agents).deferred_relays, child_id))
               end)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      # The report, not a synthetic continuation, wakes the parent.
      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "first report"
    end

    test "parked waits are reconciled when Agents restarts and loses a settle notice", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:error, "silent"} end)
      assert_goal_parked(ctx)

      agents = Process.whereis(Agents)
      :ok = :sys.suspend(agents)
      release(child)
      assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)
      # The child's notice sits in the suspended Agents mailbox and dies with it.
      Process.exit(agents, :kill)

      assert eventually(fn ->
               pid = Process.whereis(Agents)
               is_pid(pid) and pid != agents
             end)

      assert_goal_resumed(ctx)
    end

    test "an explicit compaction at the last budgeted turn still pauses the goal", ctx do
      test_pid = self()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      # The goal turn blocks until released; any later call (the summarizer)
      # answers immediately.
      inference = fn _messages ->
        if Agent.get_and_update(counter, &{&1, &1 + 1}) == 0 do
          send(test_pid, :parent_turn)

          receive do
            :release -> {:ok, "still coordinating\n<goal-status>continue</goal-status>"}
          end
        else
          {:ok, "summary of the work so far"}
        end
      end

      :sys.replace_state(ctx.parent_pid, &Map.put(&1, :inference, inference))
      assert {:ok, _} = Conversation.set_goal("coordinate workers", ctx.parent_pid)
      assert_receive :parent_turn, 2_000

      # The running turn is the last one the budget allows.
      :ok = AgentMetadata.update(ctx.parent, %{goal_turns: Goal.max_turns() - 1})

      :sys.replace_state(ctx.parent_pid, fn state ->
        Map.put(state, :settings, AgentMetadata.load(ctx.parent))
      end)

      assert {:ok, _} = Conversation.compact(ctx.parent_pid)
      release(ctx.parent_pid)

      assert_receive {:conversation_event,
                      %{event: "goal.updated", goal: %{goal_status: "paused"}}},
                     5_000

      assert AgentMetadata.load(ctx.parent).goal_status == "paused"
    end

    test "a killed relay retry releases the child's held settle notice", ctx do
      {child_id, child} = start_child(ctx.parent, fn -> {:ok, "report that never lands"} end)
      assert_goal_parked(ctx)
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        for _ <- 1..1_100, do: send(ctx.parent_pid, :mailbox_filler)
        release(child)
        assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)

        assert eventually(fn ->
                 match?(%{held?: true}, Map.get(:sys.get_state(Agents).deferred_relays, child_id))
               end)

        # The retry dies before it can report back to Agents.
        [retry] = Conversation.inflight_deliveries(ctx.parent_pid)
        Process.exit(retry, :kill)

        assert eventually(fn ->
                 not Map.has_key?(:sys.get_state(Agents).deferred_relays, child_id)
               end)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      assert_goal_resumed(ctx)
    end

    test "a child crashing while its report is deferred cannot overtake the report", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "deferred report"} end)
      assert_goal_parked(ctx)
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        for _ <- 1..1_100, do: send(ctx.parent_pid, :mailbox_filler)
        release(child)
        assert eventually(fn -> Conversation.inflight_deliveries(ctx.parent_pid) != [] end)
        # The child's DOWN reaches the parent before the retried report.
        Process.unlink(child)
        Process.exit(child, :kill)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "deferred report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "a child killed before Agents handles its report relay cannot overtake the report",
         ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "unprocessed report"} end)
      assert_goal_parked(ctx)
      agents = Process.whereis(Agents)
      :ok = :sys.suspend(agents)

      try do
        # The child settles and casts its relay into the suspended Agents...
        release(child)
        assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)
        # ...then dies: the parent sees DOWN with no active child and no
        # registered retry, yet the report is still on its way.
        Process.unlink(child)
        Process.exit(child, :kill)
        refute_receive {:parent_infer, 1, _}, 300
      after
        :ok = :sys.resume(agents)
      end

      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "unprocessed report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "one watched delivery ending never overtakes a sibling delivery's queued report",
         ctx do
      d1 = start_fake_delivery(ctx.parent_pid)
      d2 = start_fake_delivery(ctx.parent_pid)
      assert {:ok, _} = Conversation.set_goal("coordinate workers", ctx.parent_pid)
      assert_receive {:parent_infer, 0, _}, 2_000
      refute_receive {:parent_infer, 1, _}, 200
      assert map_size(:sys.get_state(ctx.parent_pid).goal_delivery_monitors) == 2

      :ok = :sys.suspend(ctx.parent_pid)

      try do
        Process.exit(d1, :kill)
        send(d2, {:deliver_then_exit, "sibling report"})
        assert eventually(fn -> not Process.alive?(d2) end)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      assert_receive {:parent_infer, 1, woke_on}, 3_000
      assert woke_on =~ "sibling report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "an Agents restart reconciliation cannot overtake a report accepted after it", ctx do
      {_child_id, child} = start_child(ctx.parent, fn -> {:ok, "post-restart report"} end)
      assert_goal_parked(ctx)
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        # What a restarted Agents.init sends every live conversation (killing
        # Agents again here would trip the supervisor's restart intensity)...
        GenServer.cast(ctx.parent_pid, :reconcile_goal_wait)

        # ...then the child finishes and its report is accepted behind it.
        release(child)
        assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)
        _ = :sys.get_state(Agents)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "post-restart report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "an Agents restart while a report is deferred cannot overtake the report", ctx do
      {child_id, child} = start_child(ctx.parent, fn -> {:ok, "deferred report"} end)
      assert_goal_parked(ctx)
      :ok = :sys.suspend(ctx.parent_pid)

      try do
        for _ <- 1..1_100, do: send(ctx.parent_pid, :mailbox_filler)
        release(child)
        assert eventually(fn -> Conversation.snapshot(child).status == "idle" end)

        assert eventually(fn ->
                 Map.has_key?(:sys.get_state(Agents).deferred_relays, child_id)
               end)

        agents = Process.whereis(Agents)
        Process.exit(agents, :kill)

        # The new Agents asks the parent to reconcile; that lands before the
        # retried report.
        assert eventually(fn ->
                 pid = Process.whereis(Agents)
                 is_pid(pid) and pid != agents
               end)
      after
        :ok = :sys.resume(ctx.parent_pid)
      end

      assert_receive {:parent_infer, 1, woke_on}, 5_000
      assert woke_on =~ "deferred report"
      refute woke_on =~ continuation("coordinate workers")
    end

    test "a report queued during compaction at the turn cap still pauses the goal", ctx do
      test_pid = self()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      # Call 0 is the goal turn, call 1 the summarizer (both block until
      # released); later calls run queued work.
      inference = fn messages ->
        case Agent.get_and_update(counter, &{&1, &1 + 1}) do
          0 ->
            send(test_pid, {:blocked, :turn, self()})

            receive do
              :release -> {:ok, "still coordinating\n<goal-status>continue</goal-status>"}
            end

          1 ->
            send(test_pid, {:blocked, :summary, self()})

            receive do
              :release -> {:ok, "summary of the work so far"}
            end

          _ ->
            recent = messages |> Enum.take(-3) |> Enum.map_join("\n", &(&1[:text] || ""))
            send(test_pid, {:drained, recent})
            {:ok, "read it"}
        end
      end

      :sys.replace_state(ctx.parent_pid, &Map.put(&1, :inference, inference))
      assert {:ok, _} = Conversation.set_goal("coordinate workers", ctx.parent_pid)
      assert_receive {:blocked, :turn, turn}, 2_000

      :ok = AgentMetadata.update(ctx.parent, %{goal_turns: Goal.max_turns() - 1})

      :sys.replace_state(ctx.parent_pid, fn state ->
        Map.put(state, :settings, AgentMetadata.load(ctx.parent))
      end)

      assert {:ok, _} = Conversation.compact(ctx.parent_pid)
      send(turn, :release)
      assert_receive {:blocked, :summary, summarizer}, 5_000

      {:ok, _} = Conversation.deliver("goal-child-peer", "late report", 1, ctx.parent_pid)
      _ = :sys.get_state(ctx.parent_pid)
      send(summarizer, :release)

      assert_receive {:drained, recent}, 5_000
      assert recent =~ "late report"
      assert AgentMetadata.load(ctx.parent).goal_status == "paused"
    end

    defp always_continue(ctx) do
      test_pid = self()
      {:ok, counter} = Agent.start_link(fn -> 1 end)

      inference = fn messages ->
        n = Agent.get_and_update(counter, fn x -> {x, x + 1} end)
        recent = messages |> Enum.take(-3) |> Enum.map_join("\n", &(&1[:text] || ""))
        send(test_pid, {:parent_infer, n, recent})
        {:ok, "still coordinating\n<goal-status>continue</goal-status>"}
      end

      :sys.replace_state(ctx.parent_pid, &Map.put(&1, :inference, inference))
    end

    defp assert_goal_parked(ctx) do
      assert {:ok, _} = Conversation.set_goal("coordinate workers", ctx.parent_pid)
      assert_receive {:parent_infer, 0, _}, 2_000
      assert_receive {:conversation_event, %{event: "goal.waiting"}}, 2_000
      refute_receive {:parent_infer, 1, _}, 200
      assert AgentMetadata.load(ctx.parent).goal_turns == 0
    end

    defp assert_goal_resumed(ctx) do
      assert_receive {:parent_infer, 1, cont}, 3_000
      assert cont =~ continuation("coordinate workers")
      assert AgentMetadata.load(ctx.parent).goal_turns == 1
    end

    # A child subagent (metadata parent_id) whose run blocks until released.
    defp start_child(parent_id, finish, child_id \\ nil) do
      registered? = is_binary(child_id)
      child_id = child_id || "goal-child-#{System.unique_integer([:positive])}"
      :ok = AgentMetadata.create(child_id)
      :ok = AgentMetadata.update(child_id, %{subagent: true, parent_id: parent_id})
      test_pid = self()

      inference = fn _messages ->
        send(test_pid, {:child_running, self()})

        receive do
          :release -> finish.()
          {:release, result} -> result
        end
      end

      name = if registered?, do: Brood.Server.AgentWorker.conversation_name(child_id)

      {:ok, child} =
        Conversation.start_link(
          name: name,
          agent_id: child_id,
          store: false,
          inference: inference
        )

      {:ok, _} = Conversation.submit("do the work", child)
      assert_receive {:child_running, task}, 2_000
      # async_nolink: the task outlives a killed conversation.
      on_exit(fn -> Process.exit(task, :kill) end)
      assert Conversation.snapshot(child).status == "running"
      {child_id, child}
    end

    defp release(child, result \\ nil) do
      %{task: %{pid: task}} = :sys.get_state(child)
      send(task, if(result, do: {:release, result}, else: :release))
    end

    defp continuation(goal), do: goal |> Goal.continuation_prompt() |> String.trim()

    defp live_pid(id) do
      _ = Agents.context(id)
      [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, id)
      pid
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
  end
end
