defmodule Brood.Server.Provider.LoopPreClassifyTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.Loop

  defp spec(overrides) do
    Map.merge(
      %{
        request: fn _input -> {:ok, :round} end,
        final_text: fn _round -> {:ok, "done"} end,
        final_items: fn _round -> [] end,
        round_text: fn _round -> "" end,
        tool_round_items: fn _round, results -> results end,
        metadata: fn _round -> %{} end,
        tool_failure_result: fn call, reason -> {:failed, call, reason} end,
        encode_inbox: fn _messages -> [] end,
        on_tool: fn _event -> :ok end,
        on_inbox: fn -> [] end
      },
      overrides
    )
  end

  defp one_tool_round(calls) do
    {:ok, rounds} = Agent.start_link(fn -> 0 end)

    fn _round ->
      case Agent.get_and_update(rounds, &{&1, &1 + 1}) do
        0 -> calls
        _ -> []
      end
    end
  end

  test "every call in a round is inspected before the first one executes" do
    parent = self()
    {:ok, executed} = Agent.start_link(fn -> [] end)

    spec =
      spec(%{
        tool_calls: one_tool_round([:a, :b, :c]),
        pre_classify: fn calls ->
          send(parent, {:inspected, calls, Agent.get(executed, & &1)})
          Enum.map(calls, &{&1, {:allow, "ok #{&1}"}})
        end,
        tool_result: fn call, verdict ->
          Agent.update(executed, &(&1 ++ [call]))
          {:ran, call, verdict}
        end
      })

    assert {:ok, %{next_input: results}} = Loop.run(spec, [], [])

    # The whole round is classified up front, with nothing executed yet, and
    # each call receives its own verdict in provider order.
    assert_received {:inspected, [:a, :b, :c], []}
    assert Agent.get(executed, & &1) == [:a, :b, :c]

    assert results == [
             {:ran, :a, {:allow, "ok a"}},
             {:ran, :b, {:allow, "ok b"}},
             {:ran, :c, {:allow, "ok c"}}
           ]
  end

  test "a denied call short-circuits without executing while its siblings run" do
    {:ok, executed} = Agent.start_link(fn -> [] end)

    spec =
      spec(%{
        tool_calls: one_tool_round([:safe, :unsafe]),
        pre_classify: fn _calls ->
          [{:safe, {:allow, "routine"}}, {:unsafe, {:deny, :rejected, "unsafe"}}]
        end,
        tool_result: fn call, _verdict ->
          Agent.update(executed, &(&1 ++ [call]))
          {:ran, call}
        end,
        denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end
      })

    assert {:ok, %{next_input: results}} = Loop.run(spec, [], [])
    assert results == [{:ran, :safe}, {:denied, :unsafe, :rejected, "unsafe"}]
    assert Agent.get(executed, & &1) == [:safe]
  end

  test "a round without pre-classification still executes with a nil verdict" do
    spec =
      spec(%{
        tool_calls: one_tool_round([:only]),
        tool_result: fn call, verdict -> {:ran, call, verdict} end
      })

    assert {:ok, %{next_input: [{:ran, :only, nil}]}} = Loop.run(spec, [], [])
  end

  test "low-confidence deny skips that call without a resolve step while a sibling still runs" do
    {:ok, executed} = Agent.start_link(fn -> [] end)

    spec =
      spec(%{
        tool_calls: one_tool_round([:safe, :uncertain]),
        pre_classify: fn _calls ->
          [
            {:safe, {:allow, "routine"}},
            {:uncertain, {:deny, :unavailable, "TypeSafe uncertain (approve, confidence 0.4)"}}
          ]
        end,
        tool_result: fn call, verdict ->
          Agent.update(executed, &(&1 ++ [call]))
          {:ran, call, verdict}
        end,
        denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end
      })

    assert {:ok, %{next_input: results}} = Loop.run(spec, [], [])

    assert results == [
             {:ran, :safe, {:allow, "routine"}},
             {:denied, :uncertain, :unavailable, "TypeSafe uncertain (approve, confidence 0.4)"}
           ]

    assert Agent.get(executed, & &1) == [:safe]
  end

  test "manual deny parks through resolve_manual and allows when the user approves" do
    {:ok, executed} = Agent.start_link(fn -> [] end)

    spec =
      spec(%{
        tool_calls: one_tool_round([:write, :safe]),
        pre_classify: fn _calls ->
          [{:write, {:deny, :manual, "manual approval required"}}, {:safe, {:allow, "skip"}}]
        end,
        resolve_manual: fn call ->
          send(self(), {:parked, call})
          :allow
        end,
        tool_result: fn call, verdict ->
          Agent.update(executed, &(&1 ++ [{call, verdict}]))
          {:ran, call, verdict}
        end,
        denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end
      })

    assert {:ok, %{next_input: results}} = Loop.run(spec, [], [])
    assert_received {:parked, :write}
    assert results == [{:ran, :write, {:allow, "user approved"}}, {:ran, :safe, {:allow, "skip"}}]

    assert Agent.get(executed, & &1) == [
             {:write, {:allow, "user approved"}},
             {:safe, {:allow, "skip"}}
           ]
  end

  test "manual deny short-circuits that call when the user denies and siblings still run" do
    {:ok, executed} = Agent.start_link(fn -> [] end)

    spec =
      spec(%{
        tool_calls: one_tool_round([:write, :safe]),
        pre_classify: fn _calls ->
          [{:write, {:deny, :manual, "manual approval required"}}, {:safe, {:allow, "skip"}}]
        end,
        resolve_manual: fn _call -> :deny end,
        tool_result: fn call, verdict ->
          Agent.update(executed, &(&1 ++ [call]))
          {:ran, call, verdict}
        end,
        denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end
      })

    assert {:ok, %{next_input: results}} = Loop.run(spec, [], [])

    assert results == [
             {:denied, :write, :manual, "manual approval required"},
             {:ran, :safe, {:allow, "skip"}}
           ]

    assert Agent.get(executed, & &1) == [:safe]
  end

  test "manual timeout short-circuits that call with a timeout reason" do
    spec =
      spec(%{
        tool_calls: one_tool_round([:write]),
        pre_classify: fn _calls -> [{:write, {:deny, :manual, "manual approval required"}}] end,
        resolve_manual: fn _call -> :timeout end,
        tool_result: fn call, verdict -> {:ran, call, verdict} end,
        denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end
      })

    assert {:ok, %{next_input: [{:denied, :write, :manual, "manual approval timed out"}]}} =
             Loop.run(spec, [], [])
  end

  test "a denial handler that raises becomes that call's failure result" do
    spec =
      spec(%{
        tool_calls: one_tool_round([:doomed, :fine]),
        pre_classify: fn _calls -> [{:doomed, {:deny, :hard_banned, "no"}}] end,
        tool_result: fn call, _verdict -> {:ran, call} end,
        denied_result: fn _call, _kind, _reason -> raise "handler exploded" end
      })

    assert {:ok, %{next_input: [{:failed, :doomed, reason}, {:ran, :fine}]}} =
             Loop.run(spec, [], [])

    assert reason =~ "handler exploded"
  end

  test "a classifier service failure stops the turn before any call executes" do
    {:ok, executed} = Agent.start_link(fn -> [] end)

    spec =
      spec(%{
        tool_calls: one_tool_round([:safe, :broken]),
        pre_classify: fn _calls ->
          [
            {:safe, {:allow, "routine"}},
            {:broken, {:deny, :classifier_error, "TypeSafe classifier unavailable: HTTP 401"}}
          ]
        end,
        tool_result: fn call, verdict ->
          Agent.update(executed, &(&1 ++ [call]))
          {:ran, call, verdict}
        end,
        denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end
      })

    assert {:error, reason} = Loop.run(spec, [], [])
    assert reason =~ "401"
    assert Agent.get(executed, & &1) == []
  end
end
