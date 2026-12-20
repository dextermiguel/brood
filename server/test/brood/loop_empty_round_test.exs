defmodule Brood.Server.Provider.LoopEmptyRoundTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.{Loop, Responses, Termination}

  defp spec(agent) do
    %{
      request: fn _input -> {:ok, agent.()} end,
      tool_calls: fn _round -> [] end,
      final_text: fn
        :empty -> {:error, "Codex returned no text: [\"reasoning\"]"}
        :text -> {:ok, "recovered"}
      end,
      final_items: fn _round -> [] end,
      round_text: fn _round -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _round -> %{} end,
      tool_result: fn _call, _verdict -> %{} end,
      encode_inbox: fn _messages -> [] end,
      on_tool: fn _event -> :ok end,
      on_inbox: fn -> [] end
    }
  end

  test "trim_wire_input retains recent tail and trims older bulky tool results" do
    long_output = String.duplicate("verbose stdout line\n", 50)

    input = [
      %{"role" => "user", "content" => "start"},
      %{"role" => "tool", "tool_call_id" => "call_1", "content" => long_output},
      %{"role" => "assistant", "content" => "step 2"},
      %{"role" => "tool", "tool_call_id" => "call_2", "content" => "recent short"},
      %{"role" => "tool", "tool_call_id" => "call_3", "content" => "recent short 2"}
    ]

    trimmed = Loop.trim_wire_input(input, 2)
    assert length(trimmed) == 5

    [_, t1, _, t2, t3] = trimmed
    assert t1["content"] =~ "[output trimmed; result bound in REPL]"
    assert String.length(t1["content"]) < String.length(long_output)
    assert t2["content"] == "recent short"
    assert t3["content"] == "recent short 2"
  end

  test "Loop.run keeps earlier bulky tool outputs unmodified across >2 rounds for cache stability" do
    parent = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    bulky = String.duplicate("stdout line with detail\n", 40)

    spec = %{
      request: fn input ->
        round = Agent.get_and_update(rounds, &{&1, &1 + 1})
        send(parent, {:loop_round, round, input})
        {:ok, round}
      end,
      tool_calls: fn
        n when n < 3 -> [n]
        _ -> []
      end,
      final_text: fn _ -> {:ok, "done"} end,
      final_items: fn _ -> [] end,
      round_text: fn _ -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _ -> %{} end,
      tool_result: fn call, _verdict ->
        %{"type" => "function_call_output", "call_id" => "call_#{call}", "output" => bulky}
      end,
      encode_inbox: fn _ -> [] end,
      on_tool: fn _ -> :ok end,
      on_inbox: fn -> [] end
    }

    assert {:ok, %{text: "done"}} = Loop.run(spec, [%{"role" => "user", "content" => "go"}], [])

    assert_receive {:loop_round, 1, r1}
    assert_receive {:loop_round, 2, r2}
    assert_receive {:loop_round, 3, r3}

    # Every later round must extend the previous round's wire input as a strict prefix.
    assert Enum.take(r2, length(r1)) == r1
    assert Enum.take(r3, length(r2)) == r2
    assert Enum.at(r3, 1)["output"] == bulky
  end

  test "one empty final round is retried and can recover" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    rounds = fn ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        0 -> :empty
        _ -> :text
      end
    end

    assert {:ok, %{text: "recovered"}} = Loop.run(spec(rounds), [], [])
    assert Agent.get(counter, & &1) == 2
  end

  test "a persistently empty round still fails after one retry" do
    assert {:error, reason} = Loop.run(spec(fn -> :empty end), [], [])
    assert reason =~ "returned no text"
  end

  test "an explicit no-reply control turn accepts one empty final without retrying" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    round = fn -> Agent.get_and_update(counter, &{:empty, &1 + 1}) end

    assert {:ok, %{text: "", context_items: [], next_input: []}} =
             Loop.run(spec(round), [], allow_empty_final?: true)

    assert Agent.get(counter, & &1) == 1
  end

  test "only the latest explicit hop-limit control message allows silence" do
    marker = "[Hop limit reached: do not automatically forward or reply to this message.]"

    assert Responses.silent_control_turn?([
             %{role: "user", text: "[from: daemon]\n\nnotice\n\n" <> marker}
           ])

    assert Responses.silent_control_turn?([%{"role" => "user", "text" => marker}])

    refute Responses.silent_control_turn?([
             %{role: "user", text: marker},
             %{role: "user", text: "hello"}
           ])

    refute Responses.silent_control_turn?([%{role: "user", text: "ordinary request"}])
  end

  test "converts tool exceptions and exits into ordered tool failures" do
    parent = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    {:ok, executions} = Agent.start_link(fn -> [] end)

    spec = %{
      request: fn input ->
        round = Agent.get_and_update(rounds, &{&1, &1 + 1})
        send(parent, {:request, round, input})
        {:ok, round}
      end,
      tool_calls: fn
        0 -> [:raises, :exits, :succeeds]
        _ -> []
      end,
      final_text: fn _ -> {:ok, "recovered"} end,
      final_items: fn _ -> [] end,
      round_text: fn _ -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _ -> %{} end,
      tool_result: fn call, _verdict ->
        Agent.update(executions, &(&1 ++ [call]))

        case call do
          :raises -> raise "boom"
          :exits -> exit(:worker_stopped)
          :succeeds -> {:ok, :succeeds}
        end
      end,
      tool_failure_result: fn call, reason -> {:error, call, reason} end,
      encode_inbox: fn _ -> [] end,
      on_tool: fn _ -> :ok end,
      on_inbox: fn -> [] end
    }

    assert {:ok, %{text: "recovered", next_input: results}} = Loop.run(spec, [], [])
    assert [{:error, :raises, raised}, {:error, :exits, exited}, {:ok, :succeeds}] = results
    assert raised =~ "RuntimeError"
    assert raised =~ "boom"
    assert exited =~ "worker_stopped"

    # Siblings after a failing call still run, and the loop advances to the
    # next model round carrying every result in provider order.
    assert Agent.get(executions, & &1) == [:raises, :exits, :succeeds]
    assert_receive {:request, 1, ^results}
  end

  test "accepts every tool call in provider order before the next round" do
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    {:ok, executions} = Agent.start_link(fn -> [] end)

    spec = %{
      request: fn input ->
        round = Agent.get_and_update(rounds, &{&1, &1 + 1})
        {:ok, {round, input}}
      end,
      tool_calls: fn
        {0, _} -> [:first, :second]
        _ -> []
      end,
      final_text: fn _ -> {:ok, "done"} end,
      final_items: fn _ -> [] end,
      round_text: fn _ -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _ -> %{} end,
      tool_result: fn call, _verdict ->
        Agent.update(executions, &(&1 ++ [call]))
        {:result, call}
      end,
      encode_inbox: fn _ -> [] end,
      on_tool: fn _ -> :ok end,
      on_inbox: fn -> [] end
    }

    assert {:ok, %{text: "done", next_input: [{:result, :first}, {:result, :second}]}} =
             Loop.run(spec, [], [])

    assert Agent.get(executions, & &1) == [:first, :second]
  end

  test "max_tokens recovery ceiling holds across subsequent tool rounds (cap -> tool -> cap exhausts)" do
    parent = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    {:ok, executions} = Agent.start_link(fn -> [] end)
    {:ok, inbox_calls} = Agent.start_link(fn -> 0 end)

    cap = Termination.normalize("Google AI Studio", "MAX_TOKENS")

    spec = %{
      request: fn input ->
        round = Agent.get_and_update(rounds, &{&1, &1 + 1})
        send(parent, {:req, round, input})
        {:ok, round}
      end,
      tool_calls: fn
        1 -> [:small_step]
        _ -> []
      end,
      final_text: fn
        0 -> {:error, cap}
        2 -> {:error, cap}
        _ -> {:ok, "unexpected"}
      end,
      final_items: fn _ -> [] end,
      round_text: fn _ -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn round -> %{input_tokens: 100 + round * 50, output_tokens: 500} end,
      tool_result: fn call, _verdict ->
        Agent.update(executions, &(&1 ++ [call]))
        %{role: "tool", call_id: "c1", output: "ok"}
      end,
      encode_inbox: fn messages -> messages end,
      on_tool: fn event -> send(parent, {:tool_event, event}) end,
      on_inbox: fn ->
        Agent.update(inbox_calls, &(&1 + 1))
        []
      end
    }

    initial = [%{role: "user", text: "big task"}]
    assert {:error, reason} = Loop.run(spec, initial, [])
    assert reason =~ "MAX_TOKENS"

    # Exactly 3 requests: initial cap, recovered tool round, second cap (no 2nd recovery).
    assert Agent.get(rounds, & &1) == 3
    assert Agent.get(executions, & &1) == [:small_step]
    # on_inbox runs ONLY after the tool round (round 1), never during cap recovery.
    assert Agent.get(inbox_calls, & &1) == 1

    assert_receive {:req, 0, r0}
    assert_receive {:req, 1, r1}
    assert_receive {:req, 2, r2}

    assert r0 == initial
    assert length(r1) == 2
    assert List.last(r1).role == "user"
    # Round 2 (after tool execution) must NOT retain the one-request steering suffix.
    assert r2 == initial ++ [%{role: "tool", call_id: "c1", output: "ok"}]

    # No provider.retry event is emitted for guided recovery.
    refute_receive {:tool_event, %{event: "provider.retry"}}, 0
  end

  test "max_tokens recovery and empty-round retry keep independent budgets" do
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    cap = Termination.normalize("OpenAI", "max_output_tokens")
    empty = Termination.normalize("OpenAI", nil)

    spec = %{
      request: fn _input ->
        {:ok, Agent.get_and_update(rounds, &{&1, &1 + 1})}
      end,
      tool_calls: fn _ -> [] end,
      final_text: fn
        0 -> {:error, empty}
        1 -> {:error, cap}
        2 -> {:ok, "done after empty then cap"}
      end,
      final_items: fn _ -> [%{role: "assistant", text: "done after empty then cap"}] end,
      round_text: fn _ -> "" end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn _ -> %{} end,
      tool_result: fn _call, _verdict -> %{} end,
      encode_inbox: fn messages -> messages end,
      on_tool: fn _ -> :ok end,
      on_inbox: fn -> [] end
    }

    initial = [%{role: "user", text: "go"}]

    assert {:ok,
            %{
              text: "done after empty then cap",
              context_items: context_items,
              next_input: next_input
            }} =
             Loop.run(spec, initial, [])

    assert Agent.get(rounds, & &1) == 3
    assert context_items == [%{role: "assistant", text: "done after empty then cap"}]
    assert next_input == initial ++ context_items
  end

  test "partial-text max_tokens recovery commits boundary prose, keeps steering out of next_input, and drops incomplete native items" do
    parent = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)
    cap = Termination.normalize("Anthropic", "max_tokens")

    spec = %{
      request: fn input ->
        round = Agent.get_and_update(rounds, &{&1, &1 + 1})
        send(parent, {:req, round, input})
        {:ok, round}
      end,
      tool_calls: fn _ -> [] end,
      final_text: fn
        0 -> {:error, cap}
        1 -> {:ok, "part two."}
      end,
      final_items: fn
        0 -> [%{role: "assistant", corrupted_native_tool_use: true}]
        1 -> [%{role: "assistant", text: "part two."}]
      end,
      round_text: fn
        0 -> "part one, "
        _ -> ""
      end,
      tool_round_items: fn _round, results -> results end,
      metadata: fn round -> %{input_tokens: 100 + round * 20, output_tokens: 50} end,
      tool_result: fn _call, _verdict -> %{} end,
      encode_inbox: fn messages -> messages end,
      on_tool: fn event -> send(parent, {:tool_event, event}) end,
      on_inbox: fn -> [] end
    }

    initial = [%{role: "user", text: "write two parts"}]

    # The settled text carries the whole reply (committed head + continuation)
    # so callers that ignore message.completed lose nothing; committed_prefix
    # names the head already persisted at the boundary.
    assert {:ok,
            %{
              text: "part one, part two.",
              committed_prefix: "part one, ",
              context_items: context_items,
              next_input: next_input
            }} = Loop.run(spec, initial, [])

    assert_receive {:tool_event, %{event: "message.completed", text: "part one, "}}
    assert_receive {:req, 1, second_input}

    # Second request carries canonical assistant partial text + one-request user steering,
    # never the incomplete provider-native final_items from round 0.
    assert [
             %{role: "user", text: "write two parts"},
             %{role: "assistant", text: "part one, "},
             %{role: "user", text: steering_text}
           ] = second_input

    assert is_binary(steering_text) and steering_text != ""
    refute Enum.any?(second_input, &Map.has_key?(&1, :corrupted_native_tool_use))

    # Returned context_items and next_input keep canonical partial + continuation assistant
    # turns and exclude the synthetic steering user message.
    assert context_items == [
             %{role: "assistant", text: "part one, "},
             %{role: "assistant", text: "part two."}
           ]

    assert next_input == initial ++ context_items
  end

  describe "max_tokens steering survives an empty-round retry" do
    # Round scripts: {final_text, round_text}. Requests are recorded verbatim so
    # every outgoing payload can be pinned exactly.
    defp steering_spec(script) do
      parent = self()
      {:ok, rounds} = Agent.start_link(fn -> 0 end)

      %{
        request: fn input ->
          round = Agent.get_and_update(rounds, &{&1, &1 + 1})
          send(parent, {:req, round, input})
          {:ok, round}
        end,
        tool_calls: fn _ -> [] end,
        final_text: fn round -> script |> Enum.at(round) |> elem(0) end,
        final_items: fn round ->
          case Enum.at(script, round) do
            {{:ok, text}, _} -> [%{role: "assistant", text: text}]
            _ -> [%{role: "assistant", native_round: round}]
          end
        end,
        round_text: fn round -> script |> Enum.at(round) |> elem(1) end,
        tool_round_items: fn _round, results -> results end,
        metadata: fn _ -> %{} end,
        tool_result: fn _call, _verdict -> %{} end,
        encode_inbox: fn messages -> messages end,
        on_tool: fn event -> send(parent, {:tool_event, event}) end,
        on_inbox: fn -> [] end
      }
    end

    test "cap with partial text -> empty round -> ok keeps steering on the retry" do
      cap = Termination.normalize("Anthropic", "max_tokens")
      empty = Termination.normalize("Anthropic", nil)

      spec =
        steering_spec([
          {{:error, cap}, "Head, "},
          {{:error, empty}, ""},
          {{:ok, "tail."}, "tail."}
        ])

      initial = [%{role: "user", text: "go"}]

      assert {:ok, %{text: "Head, tail.", committed_prefix: "Head, ", next_input: next_input}} =
               Loop.run(spec, initial, [])

      assert_receive {:req, 0, first}
      assert_receive {:req, 1, second}
      assert_receive {:req, 2, third}

      assert first == initial

      assert [
               %{role: "user", text: "go"},
               %{role: "assistant", text: "Head, "},
               %{role: "user", text: steering}
             ] = second

      assert is_binary(steering) and steering != ""
      # The retry re-sends the guided payload, never an assistant-terminated prefill.
      assert third == second

      assert next_input == [
               %{role: "user", text: "go"},
               %{role: "assistant", text: "Head, "},
               %{role: "assistant", text: "tail."}
             ]
    end

    test "cap without partial text -> empty round -> ok never re-sends the capped payload" do
      cap = Termination.normalize("Anthropic", "max_tokens")
      empty = Termination.normalize("Anthropic", nil)

      spec =
        steering_spec([
          {{:error, cap}, ""},
          {{:error, empty}, ""},
          {{:ok, "done"}, "done"}
        ])

      initial = [%{role: "user", text: "go"}]

      assert {:ok, %{text: "done"} = result} = Loop.run(spec, initial, [])
      refute Map.has_key?(result, :committed_prefix)

      assert_receive {:req, 0, first}
      assert_receive {:req, 1, second}
      assert_receive {:req, 2, third}

      assert first == initial
      assert [%{role: "user", text: "go"}, %{role: "user", text: steering}] = second
      assert is_binary(steering) and steering != ""
      assert third == second
      refute third == first
      refute_received {:tool_event, %{event: "message.completed"}}
    end

    test "a second cap commits its streamed prose, discards forming calls, and still fails" do
      cap = Termination.normalize("Anthropic", "max_tokens")

      spec =
        steering_spec([
          {{:error, cap}, "First, "},
          {{:error, cap}, "second cut"}
        ])

      assert {:error, reason} = Loop.run(spec, [%{role: "user", text: "go"}], [])
      assert is_binary(reason)

      assert_receive {:req, 1, _}
      refute_received {:req, 2, _}

      events =
        Stream.repeatedly(fn ->
          receive do
            {:tool_event, event} -> event
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)
        |> Enum.reject(&(&1.event == "metadata.updated"))

      assert events == [
               %{event: "tool.calls.discarded"},
               %{event: "message.completed", text: "First, "},
               %{event: "tool.calls.discarded"},
               %{event: "message.completed", text: "second cut"}
             ]
    end
  end
end
