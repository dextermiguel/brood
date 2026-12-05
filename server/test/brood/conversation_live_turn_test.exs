defmodule Brood.Server.ConversationLiveTurnTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentMetadata, Conversation}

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
