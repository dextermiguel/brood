defmodule Brood.Server.ReplFailureTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Paths, ReplFailure}

  test "persists exact source in a private unique per-agent file" do
    id = "failure-test-#{System.unique_integer([:positive])}"
    root = Path.join([Paths.state_dir(), "agents", id])
    on_exit(fn -> File.rm_rf(root) end)

    assert {:ok, first} = ReplFailure.persist(id, "broken =")
    assert {:ok, second} = ReplFailure.persist(id, "raise \"boom\"")
    assert first != second
    assert Path.extname(first) == ".exs"
    assert File.read!(first) == "broken ="
    assert Bitwise.band(File.stat!(first).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.dirname(first)).mode, 0o777) == 0o700
  end

  # Regression: failures written inside one millisecond were ordered by a
  # non-monotonic tiebreaker, so "newest first" flipped at random and the
  # suite failed intermittently.
  test "failures written in the same millisecond still list newest first" do
    id = "failure-order-#{System.unique_integer([:positive])}"
    root = Path.join([Paths.state_dir(), "agents", id])
    on_exit(fn -> File.rm_rf(root) end)

    # Each write runs in its own process, one at a time: creation order stays
    # deterministic while the writes land on different schedulers, which is
    # where a per-scheduler tiebreaker stops being ordered.
    written =
      1..25
      |> Task.async_stream(
        fn index ->
          {:ok, path} = ReplFailure.persist(id, "eval #{index}")
          path
        end,
        max_concurrency: 1,
        ordered: true
      )
      |> Enum.map(fn {:ok, path} -> path end)

    listed = ReplFailure.list(id, 25) |> Enum.map(& &1.path)

    assert listed == Enum.reverse(written)
    assert {:ok, newest, "eval 25"} = ReplFailure.latest(id)
    assert newest == List.last(written)
  end

  test "latest, list, and consume manage the retry lifecycle" do
    id = "failure-test-#{System.unique_integer([:positive])}"
    root = Path.join([Paths.state_dir(), "agents", id])
    on_exit(fn -> File.rm_rf(root) end)

    assert {:error, :no_failed_eval} = ReplFailure.latest(id)
    assert ReplFailure.list(id) == []

    assert {:ok, _older} = ReplFailure.persist(id, "older = 1 +\nsecond line")
    assert {:ok, newer} = ReplFailure.persist(id, "newer = 2 +")

    assert {:ok, ^newer, "newer = 2 +"} = ReplFailure.latest(id)

    assert [%{path: ^newer, preview: "newer = 2 +", failed_at: %DateTime{}}, older_entry] =
             ReplFailure.list(id, 5)

    assert older_entry.preview == "older = 1 +\nsecond line"
    assert [%{path: ^newer}] = ReplFailure.list(id, 1)

    assert :ok = ReplFailure.consume(newer)
    assert {:ok, older_path, _} = ReplFailure.latest(id)
    assert older_path == older_entry.path
  end
end
