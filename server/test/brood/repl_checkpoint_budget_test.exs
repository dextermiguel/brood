defmodule Brood.Server.ReplCheckpointBudgetTest do
  use ExUnit.Case, async: false

  alias Brood.Server.ReplCheckpoint

  setup %{tmp_dir: tmp} do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)

    :ok
  end

  defp oversized_rows do
    for _ <- 1..40_000 do
      %{path: String.duplicate("a", 60), line: 1, text: String.duplicate("x", 160)}
    end
  end

  @tag :tmp_dir
  test "one oversized binding no longer costs the session every other binding" do
    rows = oversized_rows()

    binding = [
      transcript_rows: rows,
      notes: %{answer: 42},
      label: "keep me",
      counts: [1, 2, 3]
    ]

    assert {:ok, %{dropped: dropped}} = ReplCheckpoint.save("budget-agent", binding, [])

    # The giant is named so the session can warn about it while it still holds
    # the value...
    assert "transcript_rows" in dropped

    # ...and everything that fits is still checkpointed, where previously the
    # whole write was abandoned with :checkpoint_too_large.
    assert {:ok, %{bindings: restored}} = ReplCheckpoint.load("budget-agent")
    restored_names = restored |> Keyword.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort()

    assert restored_names == ["counts", "label", "notes"]
    assert restored[:notes] == %{answer: 42}
    assert restored[:label] == "keep me"
  end

  @tag :tmp_dir
  test "an oversized session checkpoints in a fraction of the time it used to" do
    rows = oversized_rows()
    binding = [big_a: rows, big_b: rows, small: %{a: 1}]

    {microseconds, {:ok, _}} =
      :timer.tc(fn -> ReplCheckpoint.save("budget-timing-agent", binding, []) end)

    # This cost is paid on every successful eval, so it is a latency budget,
    # not a throughput one: encoding both giants took over a second before the
    # size pre-filter skipped them.
    assert div(microseconds, 1000) < 400
  end

  @tag :tmp_dir
  test "a session that fits is checkpointed whole" do
    binding = for index <- 1..50, do: {String.to_atom("v#{index}"), %{index: index}}

    assert {:ok, %{dropped: []}} = ReplCheckpoint.save("budget-small-agent", binding, [])
    assert {:ok, %{bindings: restored}} = ReplCheckpoint.load("budget-small-agent")
    assert length(restored) == 50
  end

  @tag :tmp_dir
  test "a non-encodable binding is still reported rather than silently skipped" do
    binding = [stamp: ~U[2024-01-01 00:00:00Z], plain: "fine"]

    assert {:ok, %{dropped: ["stamp"]}} = ReplCheckpoint.save("budget-struct-agent", binding, [])
    assert {:ok, %{bindings: restored}} = ReplCheckpoint.load("budget-struct-agent")
    assert Keyword.keys(restored) == [:plain]
  end
end
