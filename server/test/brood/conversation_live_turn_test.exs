defmodule Brood.Server.ConversationLiveTurnTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}
  alias Brood.Server.Provider.{Loop, Termination}

  # Re-entering a conversation is a fresh snapshot, not a replay of events the
  # client already missed. These tests pin what a mid-turn snapshot must carry
  # so a reattaching terminal renders the turn instead of an idle-looking gap.

  setup do
    agent = "live-turn-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent, %{name: agent})
    {:ok, agent: agent}
  end

  # Drives a run that parks mid-turn after emitting whatever `emit` sends, so
  # the test can snapshot while the turn is genuinely in flight.
  defp start_mid_turn(agent, emit) do
    parent = self()

    inference = fn _messages, on_delta, on_tool ->
      emit.(on_delta, on_tool)
      send(parent, :mid_turn)

      receive do
        {:finish, text} -> {:ok, text}
      end
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: agent,
        register?: false
      )

    {:ok, _} = Conversation.submit("go", conversation)
    assert_receive :mid_turn, 1_000
    conversation
  end

  test "ordinary delivery survives a reload from before manual turns", %{agent: agent} do
    pid = start_mid_turn(agent, fn _, _ -> :ok end)
    :sys.replace_state(pid, &Map.delete(&1, :manual_owner))
    assert {:ok, :accepted} = Conversation.deliver("child", "result", 3, pid)
    assert [%{text: "result"}] = :sys.get_state(pid).steer_queue
    assert {:ok, _} = Conversation.cancel(pid)
  end

  test "a snapshot taken mid-call carries the running tool call", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn _on_delta, on_tool ->
        on_tool.(%{
          event: "tool.started",
          tool: "elixir_repl",
          call_id: "call-1",
          description: "listing files",
          code: "File.ls!()"
        })

        on_tool.(%{event: "tool.output", tool: "elixir_repl", call_id: "call-1", text: "partial"})
      end)

    snapshot = Conversation.snapshot(conversation)

    assert snapshot.status == "running"

    assert [
             %{
               call_id: "call-1",
               tool: "elixir_repl",
               description: "listing files",
               code: "File.ls!()",
               output: "partial",
               status: "running"
             }
           ] = snapshot.live_tools
  end

  test "streamed code accumulates before the call starts", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn _on_delta, on_tool ->
        on_tool.(%{event: "tool.call.delta", tool: "elixir_repl", call_id: "c", code: "1 + "})
        on_tool.(%{event: "tool.call.delta", tool: "elixir_repl", call_id: "c", code: "1"})
      end)

    assert [%{call_id: "c", code: "1 + 1", status: "pending"}] =
             Conversation.snapshot(conversation).live_tools
  end

  # The shared cause of the ✅/⏳ duplication across the TUI and Telegram: a
  # call's argument stream and its execution can disagree on call_id. The arg
  # stream keys deltas off a placeholder id ("streaming" on OpenAI-style
  # providers) or an id from a different namespace than the tool_use id the
  # start/completion carry. Both clients reconcile this churn in place; the
  # server must too, or the forming entry is stranded in live_tools and every
  # later snapshot re-renders it as a perpetual in-flight row.
  test "tool.started reconciles a forming call whose arg stream used a different id",
       %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn _on_delta, on_tool ->
        on_tool.(%{
          event: "tool.call.delta",
          tool: "elixir_repl",
          call_id: "streaming",
          code: "1 + 1"
        })

        on_tool.(%{
          event: "tool.started",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "1 + 1",
          description: "adding"
        })
      end)

    # One live call, keyed by the real id — not a stranded "streaming" twin.
    assert [%{call_id: "call-1", status: "running", code: "1 + 1", description: "adding"}] =
             Conversation.snapshot(conversation).live_tools
  end

  test "a call reconciled from a streaming id leaves no orphan after completion",
       %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn _on_delta, on_tool ->
        on_tool.(%{
          event: "tool.call.delta",
          tool: "elixir_repl",
          call_id: "streaming",
          code: "1 + 1"
        })

        on_tool.(%{
          event: "tool.started",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "1 + 1"
        })

        on_tool.(%{
          event: "tool.completed",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "1 + 1",
          description: nil,
          status: "success",
          output: "2"
        })
      end)

    snapshot = Conversation.snapshot(conversation)

    # The completed call left the live set entirely: no ⏳ orphan survives
    # beside its own ✅ transcript row.
    assert snapshot.live_tools == []
    assert Enum.any?(snapshot.messages, &(&1[:role] == "tool" and &1[:call_id] == "call-1"))
  end

  test "a completed call leaves the live set for the transcript", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn _on_delta, on_tool ->
        on_tool.(%{
          event: "tool.started",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "1 + 1"
        })

        on_tool.(%{
          event: "tool.completed",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "1 + 1",
          description: nil,
          status: "success",
          output: "2"
        })
      end)

    snapshot = Conversation.snapshot(conversation)

    assert snapshot.live_tools == []
    assert Enum.any?(snapshot.messages, &(&1[:role] == "tool" and &1[:call_id] == "call-1"))
  end

  test "a snapshot mid-turn carries streamed assistant text and reasoning", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn on_delta, on_tool ->
        on_tool.(%{event: "reasoning.delta", text: "thinking hard"})
        on_delta.("partial reply")
      end)

    snapshot = Conversation.snapshot(conversation)

    assert snapshot.draft == "partial reply"
    assert snapshot.reasoning == "thinking hard"
  end

  test "settling the run clears live turn state", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn on_delta, on_tool ->
        on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c", code: "x"})
        on_delta.("draft")
      end)

    assert [_] = Conversation.snapshot(conversation).live_tools

    send(inference_owner(conversation), {:finish, "done"})
    :ok = Conversation.subscribe(self(), conversation)

    wait_until(fn ->
      snapshot = Conversation.snapshot(conversation)
      snapshot.status == "idle" and snapshot.live_tools == [] and snapshot.draft == ""
    end)
  end

  test "cancelling mid-call records the running call as cancelled", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn _on_delta, on_tool ->
        on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c", code: "x"})
      end)

    assert [_] = Conversation.snapshot(conversation).live_tools

    {:ok, snapshot} = Conversation.cancel(conversation)
    assert snapshot.live_tools == []
    assert Conversation.snapshot(conversation).live_tools == []

    cancelled = Enum.filter(snapshot.messages, &(&1.role == "tool"))
    assert [%{call_id: "c", status: "cancelled", tool: "elixir_repl"}] = cancelled
  end

  test "a provider response without usage does not blank the token count", %{agent: agent} do
    parent = self()

    inference = fn _messages, _on_delta, _on_tool ->
      send(parent, :ran)
      # No :input_tokens key: this response describes text only.
      {:ok, %{text: "hi"}}
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)

    {:ok, _} = Conversation.submit("first", conversation)
    assert_receive :ran, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    # A measured count arrives out of band, exactly as a provider reports usage.
    send(
      conversation,
      {:tool_event, current_run_id(conversation),
       %{
         event: "metadata.updated",
         metadata: %{input_tokens: 12_345}
       }}
    )

    wait_until(fn -> Conversation.snapshot(conversation)[:input_tokens] == 12_345 end)

    {:ok, _} = Conversation.submit("second", conversation)
    assert_receive :ran, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    # The usage-free second response must not reset the bar to the module default.
    assert Conversation.snapshot(conversation)[:input_tokens] == 12_345
  end

  test "prose that precedes a call is durable, not live, and sits above it",
       %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn on_delta, on_tool ->
        # Exactly the sequence the user sees: the model says what it is about
        # to do, and only then issues the call.
        on_delta.("Let me check the actual state.")

        on_tool.(%{
          event: "tool.started",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "1 + 1"
        })
      end)

    snapshot = Conversation.snapshot(conversation)

    # The call boundary settled the prose, so a reattaching client reads its
    # position from the transcript rather than from live ordering.
    assert Enum.map(snapshot.messages, & &1.role) == ["user", "assistant"]
    assert List.last(snapshot.messages).text == "Let me check the actual state."
    assert snapshot.draft == ""
    assert [%{call_id: "call-1"}] = snapshot.live_tools
  end

  test "prose that follows a call sorts after it", %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn on_delta, on_tool ->
        on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c", code: "x"})
        on_delta.("and here is what it showed")
      end)

    snapshot = Conversation.snapshot(conversation)
    [tool] = snapshot.live_tools

    assert snapshot.draft_seq > tool.seq
  end

  test "prose resumed after a call keeps its place as it keeps filling",
       %{agent: agent} do
    conversation =
      start_mid_turn(agent, fn on_delta, on_tool ->
        on_delta.("first ")
        on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c", code: "x"})
        # The call settled "first "; what follows is a new buffer that opened
        # after the call and must stay below it, however much it grows.
        on_delta.("second ")
        on_delta.("third")
      end)

    snapshot = Conversation.snapshot(conversation)
    [tool] = snapshot.live_tools

    assert List.last(snapshot.messages).text == "first "
    assert snapshot.draft == "second third"
    assert snapshot.draft_seq > tool.seq
  end

  # The reattach bug: live rendering showed prose above the call it preceded,
  # but the durable transcript stored that prose after every tool row of the
  # turn, so coming back to the conversation reordered it.
  defp run_to_completion(agent, inference) do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("go", conversation)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
    Conversation.snapshot(conversation)
  end

  test "prose streamed before a tool call is stored before it", %{agent: agent} do
    # Mirrors claude_code: text and tool calls stream in one turn and the run's
    # final text is the concatenation of every text block.
    inference = fn _messages, on_delta, on_tool ->
      on_delta.("Let me check.")

      on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c1", code: "x"})

      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: "c1",
        code: "x",
        description: nil,
        status: "success",
        output: "2"
      })

      on_delta.(" Done.")
      {:ok, "Let me check. Done."}
    end

    snapshot = run_to_completion(agent, inference)

    assert Enum.map(snapshot.messages, & &1.role) == ["user", "assistant", "tool", "assistant"]
    assert Enum.at(snapshot.messages, 1).text == "Let me check."
    # The final text repeats the committed prose; it must not be stored twice.
    assert Enum.at(snapshot.messages, 3).text == "Done."
  end

  test "prose committed via message.completed is stripped from the run's final text", %{
    agent: agent
  } do
    inference = fn _messages, _on_delta, on_tool ->
      on_tool.(%{event: "message.completed", text: "Let me check."})

      on_tool.(%{event: "tool.started", tool: "elixir_repl", call_id: "c1", code: "x"})

      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: "c1",
        code: "x",
        description: nil,
        status: "success",
        output: "2"
      })

      {:ok, "Let me check."}
    end

    snapshot = run_to_completion(agent, inference)

    assert Enum.map(snapshot.messages, & &1.role) == ["user", "assistant", "tool"]
    assert Enum.at(snapshot.messages, 1).text == "Let me check."
  end

  test "prose is committed once per tool boundary across several rounds", %{agent: agent} do
    inference = fn _messages, on_delta, on_tool ->
      for round <- 1..2 do
        on_delta.("step #{round}.")

        on_tool.(%{
          event: "tool.completed",
          tool: "elixir_repl",
          call_id: "c#{round}",
          code: "x",
          description: nil,
          status: "success",
          output: "ok"
        })
      end

      {:ok, "step 1.step 2.final."}
    end

    snapshot = run_to_completion(agent, inference)

    assert Enum.map(snapshot.messages, & &1.role) ==
             ["user", "assistant", "tool", "assistant", "tool", "assistant"]

    assert Enum.map(snapshot.messages, & &1[:text]) ==
             ["go", "step 1.", nil, "step 2.", nil, "final."]
  end

  test "completion metrics span provider and tool rounds", %{agent: agent} do
    inference = fn _messages, on_delta, on_tool ->
      on_delta.("checking")

      on_tool.(%{
        event: "metadata.updated",
        metadata: %{input_tokens: 10, output_tokens: 7, ttft_ms: 1, duration_ms: 2}
      })

      Process.sleep(25)

      {:ok,
       %{
         text: "checking done",
         input_tokens: 12,
         output_tokens: 5,
         ttft_ms: 1,
         duration_ms: 2
       }}
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("go", conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed", metadata: metadata}},
                   1_000

    assert metadata.output_tokens == 12
    assert metadata.duration_ms >= 20
    assert metadata.duration_ms > 2
    assert is_integer(metadata.ttft_ms)
    assert metadata.ttft_ms <= metadata.duration_ms
  end

  test "a turn with no tool calls still stores exactly one assistant message",
       %{agent: agent} do
    inference = fn _messages, on_delta, _on_tool ->
      on_delta.("just an answer")
      {:ok, "just an answer"}
    end

    snapshot = run_to_completion(agent, inference)

    assert Enum.map(snapshot.messages, & &1.role) == ["user", "assistant"]
    assert Enum.at(snapshot.messages, 1).text == "just an answer"
  end

  test "partial-prose max_tokens recovery settles canonical boundaries, keeps steering out of JSONL/next_input, and accounts combined usage",
       %{agent: agent} do
    test_pid = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    cap = Termination.normalize("Google AI Studio", "MAX_TOKENS")

    inference = fn messages, on_delta, on_tool ->
      spec = %{
        request: fn input ->
          send(test_pid, {:wire, input})
          round = Agent.get_and_update(rounds, &{&1, &1 + 1})

          case round do
            0 ->
              on_delta.("First half of reply.")
              {:ok, :capped}

            _ ->
              on_delta.("Second half of reply.")
              {:ok, :settled}
          end
        end,
        tool_calls: fn _ -> [] end,
        final_text: fn
          :capped -> {:error, cap}
          :settled -> {:ok, "Second half of reply."}
        end,
        round_text: fn
          :capped -> "First half of reply."
          :settled -> "Second half of reply."
        end,
        final_items: fn
          :settled -> [%{role: "assistant", text: "Second half of reply."}]
          :capped -> [%{role: "assistant", incomplete: true}]
        end,
        tool_round_items: fn _round, results -> results end,
        metadata: fn
          :capped ->
            %{
              input_tokens: 1_000,
              cached_input_tokens: 400,
              output_tokens: 16_384,
              ttft_ms: 12,
              duration_ms: 40
            }

          :settled ->
            %{
              input_tokens: 1_250,
              cached_input_tokens: 900,
              output_tokens: 210,
              ttft_ms: 15,
              duration_ms: 25
            }
        end,
        tool_result: fn _call, _verdict -> %{} end,
        encode_inbox: fn items -> items end,
        on_tool: on_tool,
        on_inbox: fn -> [] end
      }

      Loop.run(spec, messages, [])
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: true,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("Write a full explanation", conversation)

    assert_receive {:conversation_event,
                    %{event: "message.completed", text: "First half of reply."}},
                   1_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", metadata: completed_metrics}},
                   1_000

    snapshot = Conversation.snapshot(conversation)
    state = :sys.get_state(conversation)
    {:ok, replayed} = ConversationStore.load_with_context(agent)

    # Canonical assistant boundaries survive in live state and durable JSONL replay,
    # with zero synthetic steering user rows anywhere.
    assert Enum.map(snapshot.messages, &{&1.role, &1[:text]}) == [
             {"user", "Write a full explanation"},
             {"assistant", "First half of reply."},
             {"assistant", "Second half of reply."}
           ]

    assert Enum.map(replayed.messages, &{&1.role, &1[:text]}) == [
             {"user", "Write a full explanation"},
             {"assistant", "First half of reply."},
             {"assistant", "Second half of reply."}
           ]

    # state.input has zero synthetic steering messages (only original user + runtime context +
    # canonical assistant rows).
    # The one-request steering item seen on the recovery wire never reaches
    # durable input.
    steering = recovery_steering()
    assert %{role: "user"} = steering
    refute Enum.member?(state.input, steering)

    assert Enum.filter(state.input, &(&1[:role] == "assistant")) == [
             %{role: "assistant", text: "First half of reply."},
             %{role: "assistant", text: "Second half of reply."}
           ]

    # Combined usage across capped round + recovery round is accounted accurately
    # without double-counting or dropping the final round.
    assert snapshot.usage_turns == 2
    assert snapshot.usage_input_tokens == 2_250
    assert snapshot.usage_cache_tokens == 1_300
    assert snapshot.usage_output_tokens == 16_594
    assert snapshot.input_tokens == 1_250
    assert completed_metrics.output_tokens == 16_594
    assert replayed.metadata.usage_turns == 2
    assert replayed.metadata.usage_output_tokens == 16_594
  end

  test "thinking-only max_tokens recovery keeps JSONL and next_input free of steering while accounting both rounds",
       %{agent: agent} do
    test_pid = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    cap = Termination.normalize("Google AI Studio", "MAX_TOKENS")

    inference = fn messages, on_delta, on_tool ->
      spec = %{
        request: fn input ->
          send(test_pid, {:wire, input})

          case Agent.get_and_update(rounds, &{&1, &1 + 1}) do
            0 ->
              {:ok, :capped}

            _ ->
              on_delta.("Compact final answer.")
              {:ok, :settled}
          end
        end,
        tool_calls: fn _ -> [] end,
        final_text: fn
          :capped -> {:error, cap}
          :settled -> {:ok, "Compact final answer."}
        end,
        round_text: fn
          :capped -> ""
          :settled -> "Compact final answer."
        end,
        final_items: fn
          :settled -> [%{role: "assistant", text: "Compact final answer."}]
          :capped -> []
        end,
        tool_round_items: fn _round, results -> results end,
        metadata: fn
          :capped -> %{input_tokens: 500, cached_input_tokens: 100, output_tokens: 8_000}
          :settled -> %{input_tokens: 520, cached_input_tokens: 450, output_tokens: 120}
        end,
        tool_result: fn _call, _verdict -> %{} end,
        encode_inbox: fn items -> items end,
        on_tool: on_tool,
        on_inbox: fn -> [] end
      }

      Loop.run(spec, messages, [])
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: true,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("Solve cleanly", conversation)

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", metadata: completed_metrics}},
                   1_000

    snapshot = Conversation.snapshot(conversation)
    state = :sys.get_state(conversation)
    {:ok, replayed} = ConversationStore.load_with_context(agent)

    assert Enum.map(snapshot.messages, &{&1.role, &1[:text]}) == [
             {"user", "Solve cleanly"},
             {"assistant", "Compact final answer."}
           ]

    assert Enum.map(replayed.messages, &{&1.role, &1[:text]}) == [
             {"user", "Solve cleanly"},
             {"assistant", "Compact final answer."}
           ]

    # The one-request steering item seen on the recovery wire never reaches
    # durable input.
    steering = recovery_steering()
    assert %{role: "user"} = steering
    refute Enum.member?(state.input, steering)

    assert Enum.filter(state.input, &(&1[:role] == "assistant")) == [
             %{role: "assistant", text: "Compact final answer."}
           ]

    assert snapshot.usage_turns == 2
    assert snapshot.usage_input_tokens == 1_020
    assert snapshot.usage_cache_tokens == 550
    assert snapshot.usage_output_tokens == 8_120
    assert snapshot.input_tokens == 520
    assert completed_metrics.output_tokens == 8_120
  end

  # Spec for a scripted Loop run: each round is `{deltas_fun, final, round_text}`.
  defp scripted_cap_spec(rounds, script, on_tool) do
    %{
      request: fn _input ->
        round = Agent.get_and_update(rounds, &{&1, &1 + 1})
        {emit, _final, _text} = Enum.at(script, round)
        emit.()
        {:ok, round}
      end,
      tool_calls: fn _ -> [] end,
      final_text: fn round -> script |> Enum.at(round) |> elem(1) end,
      round_text: fn round -> script |> Enum.at(round) |> elem(2) end,
      final_items: fn round ->
        [%{role: "assistant", text: script |> Enum.at(round) |> elem(2)}]
      end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _ -> %{input_tokens: 10, output_tokens: 5} end,
      tool_result: fn _call, _verdict -> %{} end,
      encode_inbox: fn items -> items end,
      on_tool: on_tool,
      on_inbox: fn -> [] end
    }
  end

  test "a tool call cut off by max_tokens leaves no phantom pending row after recovery",
       %{agent: agent} do
    test_pid = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    cap = Termination.normalize("Anthropic", "max_tokens")

    inference = fn messages, on_delta, on_tool ->
      script = [
        {fn ->
           on_delta.("Let me check.")

           on_tool.(%{
             event: "tool.call.delta",
             tool: "elixir_repl",
             call_id: "toolu-cut",
             code: ~s({"code":"File.write!(huge)
           })
         end, {:error, cap}, "Let me check."},
        {fn ->
           send(test_pid, {:recovering, self()})

           receive do
             :resume -> on_delta.("All done.")
           end
         end, {:ok, "All done."}, "All done."}
      ]

      Loop.run(scripted_cap_spec(rounds, script, on_tool), messages, [])
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("go", conversation)
    assert_receive {:recovering, owner}, 1_000

    assert_receive {:conversation_event, %{event: "tool.discarded", call_id: "toolu-cut"}},
                   1_000

    assert Conversation.snapshot(conversation).live_tools == []

    send(owner, :resume)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    # The streamed head is stored once and the continuation once: neither the
    # draft flush at the tool boundary nor the combined final text duplicates it.
    assert Enum.map(Conversation.snapshot(conversation).messages, &{&1.role, &1[:text]}) == [
             {"user", "go"},
             {"assistant", "Let me check."},
             {"assistant", "All done."}
           ]
  end

  test "an exhausted second cap keeps both streamed drafts in the transcript and still fails",
       %{agent: agent} do
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    cap = Termination.normalize("Anthropic", "max_tokens")

    inference = fn messages, on_delta, on_tool ->
      script = [
        {fn -> on_delta.("First draft, ") end, {:error, cap}, "First draft, "},
        {fn -> on_delta.("second draft cut") end, {:error, cap}, "second draft cut"}
      ]

      Loop.run(scripted_cap_spec(rounds, script, on_tool), messages, [])
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: true,
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("go", conversation)
    assert_receive {:conversation_event, %{event: "assistant.failed"}}, 1_000

    assert Agent.get(rounds, & &1) == 2
    {:ok, replayed} = ConversationStore.load_with_context(agent)

    for messages <- [Conversation.snapshot(conversation).messages, replayed.messages] do
      assert [
               {"user", "go"},
               {"assistant", "First draft, "},
               {"assistant", "second draft cut"},
               {"system", _failure}
             ] = Enum.map(messages, &{&1.role, &1[:text]})
    end
  end

  # The steering item is the trailing item the recovery request appended past
  # the capped request's input.
  defp recovery_steering do
    assert_received {:wire, capped}
    assert_received {:wire, recovery}
    assert [_ | _] = recovery -- capped
    List.last(recovery)
  end

  defp current_run_id(conversation) do
    :sys.get_state(conversation).run_id
  end

  defp inference_owner(conversation) do
    :sys.get_state(conversation).task.pid
  end

  defp wait_until(fun, remaining \\ 50) do
    cond do
      fun.() -> :ok
      remaining == 0 -> flunk("condition never became true")
      true -> Process.sleep(20) && wait_until(fun, remaining - 1)
    end
  end
end
