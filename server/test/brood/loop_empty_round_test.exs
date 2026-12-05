defmodule Brood.Server.Provider.LoopEmptyRoundTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.{Loop, Responses}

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
end
