defmodule Brood.Server.SecretConversationTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, SecretRequest, Secrets}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-secret-conv-#{System.unique_integer([:positive])}")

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

    :ok = AgentMetadata.create("secret-agent")
    %{agent: "secret-agent"}
  end

  defp payload do
    {:ok, payload} =
      SecretRequest.normalize(%{
        name: "EXA_API_KEY",
        prompt: "Exa search",
        hint: "https://exa.ai"
      })

    payload
  end

  test "ask_secret posts unread prose and pending state without a value", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    :ok = AgentMetadata.mark_read(agent)

    assert :ok = Conversation.ask_secret(payload(), conversation)

    assert_receive {:conversation_event, %{event: "message.created", message: %{text: rendered}}}
    assert rendered =~ "EXA_API_KEY"
    refute rendered =~ "sk-"

    assert_receive {:conversation_event,
                    %{event: "secret.pending", secret: %{name: "EXA_API_KEY"}}}

    snapshot = Conversation.snapshot(conversation)
    assert snapshot.pending_secret.name == "EXA_API_KEY"
    refute inspect(snapshot) =~ "sk-exa"
    assert AgentMetadata.unread(agent) == 1
    assert Conversation.question_pending?(conversation)
  end

  test "store_secret writes the vault, clears pending, and never echoes the value",
       %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)
    assert {:ok, snapshot} = Conversation.store_secret("sk-exa-never-leak", conversation)

    refute Map.has_key?(snapshot, :pending_secret)
    assert Secrets.exists?("EXA_API_KEY")
    assert {:ok, "sk-exa-never-leak"} = Secrets.fetch("EXA_API_KEY")

    notice = List.last(snapshot.messages).text
    assert notice == "[secret stored] EXA_API_KEY is available as ${EXA_API_KEY}"
    refute notice =~ "sk-exa"
    refute inspect(snapshot) =~ "sk-exa-never-leak"

    assert_receive {:conversation_event, %{event: "secret.cleared"}}
  end

  test "cancel_secret declines without writing the vault", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)
    assert {:ok, snapshot} = Conversation.cancel_secret(conversation)

    refute Map.has_key?(snapshot, :pending_secret)
    refute Secrets.exists?("EXA_API_KEY")
    assert List.last(snapshot.messages).text == "[secret declined] EXA_API_KEY was not stored"
    assert_receive {:conversation_event, %{event: "secret.cleared"}}
  end

  test "a regular user reply does not clear a pending secret", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert :ok = Conversation.ask_secret(payload(), conversation)
    assert {:ok, _} = Conversation.submit("working on something else", conversation)
    assert Conversation.snapshot(conversation).pending_secret.name == "EXA_API_KEY"
  end

  test "pending secret survives a conversation restart", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert :ok = Conversation.ask_secret(payload(), conversation)
    snapshot = Conversation.snapshot(conversation)
    GenServer.stop(conversation)

    {:ok, restarted} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        register?: false,
        inference: fn _messages -> {:ok, "ok"} end
      )

    restored = Conversation.snapshot(restarted)
    assert restored.pending_secret.name == "EXA_API_KEY"
    assert List.last(restored.messages).text == List.last(snapshot.messages).text
  end

  test "store_secret without a pending request is an error", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert {:error, "no secret request pending"} =
             Conversation.store_secret("sk-nope", conversation)
  end

  test "ask_secret halts the asking turn, but a postponed secret does not halt subsequent turns (including after restart)",
       %{agent: agent} do
    parent = self()
    turn_counter = :counters.new(1, [:atomics])

    inference = fn _messages, _on_delta, on_tool, halt? ->
      turn = :counters.get(turn_counter, 1) + 1
      :counters.put(turn_counter, 1, turn)
      owner = Process.get(:brood_conversation)

      case turn do
        1 ->
          emit_tool(on_tool, "c1", "Brood.ask_secret(\"EXA_API_KEY\")")
          :ok = Conversation.ask_secret(payload(), owner)
          halted? = halt?.()
          send(parent, {:turn, 1, halted?})
          {:ok, %{text: ""}}

        2 ->
          emit_tool(on_tool, "c2a", "step_one()")
          first_halt? = halt?.()
          emit_tool(on_tool, "c2b", "step_two()")
          second_halt? = halt?.()
          send(parent, {:turn, 2, first_halt?, second_halt?})
          {:ok, %{text: "completed without halting"}}

        3 ->
          emit_tool(on_tool, "c3", "after_restart()")
          halted? = halt?.()
          send(parent, {:turn, 3, halted?})
          {:ok, %{text: "still works after restart"}}
      end
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("configure exa", conversation)
    assert_receive {:turn, 1, true}, 3_000
    assert_receive {:conversation_event, %{event: "assistant.completed", message: nil}}, 3_000
    assert Conversation.snapshot(conversation).pending_secret.name == "EXA_API_KEY"

    # User postpones the secret (Esc in TUI) and sends a normal message.
    assert {:ok, _} = Conversation.submit("actually run step one and two", conversation)
    assert_receive {:turn, 2, false, false}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "completed without halting"}}},
                   3_000

    # Postponed secret stays available for /answer.
    assert Conversation.snapshot(conversation).pending_secret.name == "EXA_API_KEY"

    # Survives a conversation/daemon restart without wedging the next turn.
    GenServer.stop(conversation)

    {:ok, restarted} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        register?: false,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), restarted)
    assert Conversation.snapshot(restarted).pending_secret.name == "EXA_API_KEY"

    assert {:ok, _} = Conversation.submit("run after restart", restarted)
    assert_receive {:turn, 3, false}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "still works after restart"}}},
                   3_000

    assert Conversation.snapshot(restarted).pending_secret.name == "EXA_API_KEY"
  end

  test "re-asking a secret during a later turn halts that round, unless cleared before the round ends",
       %{agent: agent} do
    parent = self()
    turn_counter = :counters.new(1, [:atomics])

    inference = fn _messages, _on_delta, on_tool, halt? ->
      turn = :counters.get(turn_counter, 1) + 1
      :counters.put(turn_counter, 1, turn)
      owner = Process.get(:brood_conversation)

      case turn do
        1 ->
          emit_tool(on_tool, "c1", "reask_secret()")
          :ok = Conversation.ask_secret(payload(), owner)
          send(parent, {:turn_halt, 1, halt?.()})
          {:ok, %{text: ""}}

        2 ->
          emit_tool(on_tool, "c2", "ask_then_cancel()")
          :ok = Conversation.ask_secret(payload(), owner)
          assert halt?.() == true
          {:ok, _} = Conversation.cancel_secret(owner)
          send(parent, {:turn_halt, 2, halt?.()})
          {:ok, %{text: "continued after cancel"}}

        3 ->
          send(parent, {:turn_declined_followup, 3})
          {:ok, %{text: "noted secret declined"}}
      end
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)

    assert {:ok, _} = Conversation.submit("ask again", conversation)
    assert_receive {:turn_halt, 1, true}, 3_000
    assert_receive {:conversation_event, %{event: "assistant.completed", message: nil}}, 3_000

    assert {:ok, _} = Conversation.submit("ask and cancel mid-round", conversation)
    assert_receive {:turn_halt, 2, false}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "continued after cancel"}}},
                   3_000

    # cancel_secret queues the "[secret declined]" message while turn 2 is running,
    # so wait for its follow-up turn to settle cleanly before test teardown.
    assert_receive {:turn_declined_followup, 3}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "noted secret declined"}}},
                   3_000
  end

  test "an in-turn question halts while a prior secret is postponed, and answering mid-round unblocks it without clearing the secret",
       %{agent: agent} do
    {:ok, question} =
      Brood.Server.Question.normalize(%{
        question: "Which mode?",
        options: [%{label: "Fast"}, %{label: "Safe"}]
      })

    parent = self()
    turn_counter = :counters.new(1, [:atomics])

    inference = fn _messages, _on_delta, on_tool, halt? ->
      turn = :counters.get(turn_counter, 1) + 1
      :counters.put(turn_counter, 1, turn)
      owner = Process.get(:brood_conversation)

      case turn do
        1 ->
          emit_tool(on_tool, "q1", "ask_mode()")
          :ok = Conversation.ask(question, owner)
          send(parent, {:q_turn_halt, 1, halt?.()})
          {:ok, %{text: ""}}

        2 ->
          emit_tool(on_tool, "q2", "ask_and_answer_mid_round()")
          :ok = Conversation.ask(question, owner)
          assert halt?.() == true
          {:ok, _} = Conversation.submit("Fast", owner)
          send(parent, {:q_turn_halt, 2, halt?.()})
          {:ok, %{text: "continued with Fast"}}

        3 ->
          send(parent, {:q_answer_followup, 3})
          {:ok, %{text: "followup done"}}
      end
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)

    assert {:ok, _} = Conversation.submit("ask a question", conversation)
    assert_receive {:q_turn_halt, 1, true}, 3_000
    assert_receive {:conversation_event, %{event: "assistant.completed", message: nil}}, 3_000

    # Submitting answers the prior question, then turn 2 asks and gets answered mid-round.
    assert {:ok, _} = Conversation.submit("Safe", conversation)
    assert_receive {:q_turn_halt, 2, false}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "continued with Fast"}}},
                   3_000

    assert_receive {:q_answer_followup, 3}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "followup done"}}},
                   3_000

    # Earlier postponed secret is still untouched.
    assert Conversation.snapshot(conversation).pending_secret.name == "EXA_API_KEY"
  end

  test "explicit compact plus ask_secret in the same turn compacts without auto-resuming past the prompt",
       %{agent: agent} do
    previous_compaction = Application.get_env(:brood_server, :compaction_inference)

    on_exit(fn ->
      if is_nil(previous_compaction),
        do: Application.delete_env(:brood_server, :compaction_inference),
        else: Application.put_env(:brood_server, :compaction_inference, previous_compaction)
    end)

    parent = self()
    calls = :counters.new(1, [:atomics])

    inference = fn _messages, _on_delta, on_tool, halt? ->
      n = :counters.get(calls, 1) + 1
      :counters.put(calls, 1, n)
      owner = Process.get(:brood_conversation)
      send(parent, {:compact_and_ask_call, n})

      emit_tool(on_tool, "ca-1", "compact_and_ask()")

      assert {:ok, %{accepted: true, deferred: true}} =
               Conversation.request_agent_compact("keep key", owner)

      :ok = Conversation.ask_secret(payload(), owner)
      assert halt?.() == true
      {:ok, %{text: ""}}
    end

    Application.put_env(:brood_server, :compaction_inference, fn _messages, focus ->
      send(parent, {:explicit_compacted, focus})
      {:ok, "### Goal\nWait for secret\n\n### Next action\nAwait EXA_API_KEY"}
    end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("compact and ask", conversation)
    assert_receive {:compact_and_ask_call, 1}, 3_000
    assert_receive {:explicit_compacted, "keep key"}, 3_000
    assert_receive {:conversation_event, %{event: "conversation.replaced"}}, 3_000

    # Must stay idle waiting on the user's secret rather than auto-resuming turn 2.
    refute_receive {:compact_and_ask_call, 2}, 300
    snap = Conversation.snapshot(conversation)
    assert snap.status == "idle"
    assert snap.pending_secret.name == "EXA_API_KEY"
  end

  test "daemon wakeup while a previous question is pending does not halt on its first tool call",
       %{agent: agent} do
    {:ok, question} =
      Brood.Server.Question.normalize(%{
        question: "Pick one?",
        options: [%{label: "A"}, %{label: "B"}]
      })

    parent = self()

    inference = fn _messages, _on_delta, on_tool, halt? ->
      emit_tool(on_tool, "bg-1", "inspect_job()")
      send(parent, {:daemon_halt, halt?.()})
      {:ok, %{text: "handled background notice"}}
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask(question, conversation)
    assert Conversation.snapshot(conversation).pending_question == question

    assert {:ok, _} =
             Conversation.enqueue("background", "[background job] finished", 8, conversation)

    assert_receive {:daemon_halt, false}, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "handled background notice"}}},
                   3_000

    assert Conversation.snapshot(conversation).pending_question == question
  end

  test "a postponed secret does not disable automatic post-turn compaction", %{agent: agent} do
    meta = AgentMetadata.load(agent)
    :ok = AgentMetadata.update(agent, %{context_limit: 10_000})

    previous_compaction = Application.get_env(:brood_server, :compaction_inference)

    on_exit(fn ->
      AgentMetadata.put_context_limit(meta.provider, meta.model, nil)

      if is_nil(previous_compaction),
        do: Application.delete_env(:brood_server, :compaction_inference),
        else: Application.put_env(:brood_server, :compaction_inference, previous_compaction)
    end)

    parent = self()
    calls = :counters.new(1, [:atomics])

    inference = fn _messages, _on_delta, on_tool, halt? ->
      n = :counters.get(calls, 1) + 1
      :counters.put(calls, 1, n)

      if n == 1 do
        emit_tool(on_tool, "c-big", "big_read()", String.duplicate("x", 20_000))
        # Halts due to auto-compaction threshold (not postponed secret).
        send(parent, {:compact_halt, halt?.()})
        {:ok, %{text: "", input_tokens: 9_500}}
      else
        send(parent, :resumed_after_compact)
        {:ok, %{text: "done after compaction", input_tokens: 900}}
      end
    end

    Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
      send(parent, :compacted_with_postponed_secret)
      {:ok, "### Goal\nContinue\n\n### Next action\nFinish"}
    end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: inference
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)

    assert {:ok, _} = Conversation.submit("inspect large log", conversation)
    assert_receive {:compact_halt, true}, 3_000
    assert_receive :compacted_with_postponed_secret, 3_000
    assert_receive :resumed_after_compact, 3_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "done after compaction"}}},
                   3_000
  end

  defp emit_tool(on_tool, call_id, code, output \\ "ok") do
    on_tool.(%{
      event: "tool.started",
      tool: "elixir_repl",
      call_id: call_id,
      code: code
    })

    on_tool.(%{
      event: "tool.completed",
      tool: "elixir_repl",
      call_id: call_id,
      code: code,
      status: "success",
      output: output
    })
  end
end
