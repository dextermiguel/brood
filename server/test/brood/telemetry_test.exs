defmodule Brood.Server.TelemetryTest do
  # Serial: these tests attach process-global telemetry handlers and read the
  # daemon-wide Metrics aggregate.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Dispatch, Metrics, WorktreeLock}

  setup do
    # Scoped to the emitting process: these event names are global, and work
    # left running by an earlier test keeps emitting on them.
    Brood.TelemetryProbe.attach(Metrics.events())
    Metrics.reset()
    :ok
  end

  describe "eval duration" do
    test "a settled eval reports its duration, size, and status" do
      {:ok, repl} = AgentRepl.start_link([])
      assert {:ok, _} = AgentRepl.eval(repl, "Process.sleep(30); :done")

      assert_receive {:telemetry, [:brood, :eval, :stop], measurements, metadata, ^repl}, 2_000

      elapsed_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
      assert elapsed_ms >= 30
      assert metadata.status == :ok
      assert measurements.output_bytes > 0
      refute measurements.truncated
    end

    test "a failed eval is counted separately from a successful one" do
      {:ok, repl} = AgentRepl.start_link([])

      assert {:error, _} = AgentRepl.eval(repl, "raise \"boom\"")

      assert_receive {:telemetry, [:brood, :eval, :stop], _measurements,
                      %{status: :runtime_error}, ^repl},
                     2_000

      assert {:ok, _} = AgentRepl.eval(repl, ":fine")

      assert_receive {:telemetry, [:brood, :eval, :stop], _measurements, %{status: :ok}, ^repl},
                     2_000

      report = Metrics.report()
      assert report.eval.by_status["ok"] >= 1
      assert report.eval.by_status["runtime_error"] >= 1
      assert report.eval.count >= 2
      assert report.eval.duration_ms.max >= 0
    end

    test "compile failures are distinct from runtime failures" do
      {:ok, repl} = AgentRepl.start_link([])

      assert {:error, _} = AgentRepl.eval(repl, "value = (")

      assert_receive {:telemetry, [:brood, :eval, :stop], _measurements,
                      %{status: :compile_error}, ^repl},
                     2_000
    end

    test "truncated eval output is flagged" do
      {:ok, repl} = AgentRepl.start_link([])
      assert {:ok, _} = AgentRepl.eval(repl, ~S|String.duplicate("x", 200_000)|)

      assert_receive {:telemetry, [:brood, :eval, :stop], measurements, _metadata, ^repl}, 5_000
      assert measurements.truncated
      assert Metrics.report().eval.truncated >= 1
    end
  end

  describe "worktree lock contention" do
    test "a waiter blocked past the watchdog window emits a contention event" do
      previous = Application.get_env(:brood_server, :worktree_lock_watchdog_ms)
      Application.put_env(:brood_server, :worktree_lock_watchdog_ms, 50)

      # Putting `nil` back would leave the key SET to nil, so the module's
      # `Application.get_env/3` default never applies and every later
      # watchdog crashes in Process.sleep(nil).
      on_exit(fn ->
        case previous do
          nil -> Application.delete_env(:brood_server, :worktree_lock_watchdog_ms)
          value -> Application.put_env(:brood_server, :worktree_lock_watchdog_ms, value)
        end
      end)

      {:ok, lock} = WorktreeLock.start_link(name: :"lock_#{System.unique_integer([:positive])}")
      root = "root-#{System.unique_integer([:positive])}"
      parent = self()

      holder =
        spawn(fn ->
          WorktreeLock.with_lock(
            root,
            fn ->
              send(parent, :held)
              Process.sleep(:infinity)
            end,
            lock
          )
        end)

      assert_receive :held, 1_000
      waiter = spawn(fn -> WorktreeLock.with_lock(root, fn -> :ok end, lock) end)

      # The watchdog is an anonymous process, so the unique root scopes this
      # one instead of the emitter pid.
      assert_receive {:telemetry, [:brood, :worktree_lock, :contended], measurements,
                      %{root: ^root} = metadata, _watchdog},
                     2_000

      assert metadata.root == root
      assert measurements.held_ms >= 0
      assert Metrics.report().worktree_lock.contended >= 1

      Process.exit(waiter, :kill)
      Process.exit(holder, :kill)
    end
  end

  describe "aggregation" do
    test "provider turns keep the cache split and derive a hit rate" do
      # Figures are keyed by provider, so a synthetic id keeps a real turn
      # emitted by leftover work out of this test's totals.
      provider = "test-provider-#{System.unique_integer([:positive])}"

      :telemetry.execute(
        [:brood, :provider, :turn],
        %{
          input_tokens: 100,
          cache_read_tokens: 700,
          cache_creation_tokens: 200,
          output_tokens: 50
        },
        %{provider: provider, model: "claude-opus-5"}
      )

      :telemetry.execute(
        [:brood, :provider, :turn],
        %{
          input_tokens: 100,
          cache_read_tokens: 100,
          cache_creation_tokens: 0,
          output_tokens: 10
        },
        %{provider: provider, model: "claude-opus-5"}
      )

      figures = Metrics.report().provider[provider]

      assert figures.turns == 2
      assert figures.input_tokens == 200
      assert figures.cache_read_tokens == 800
      assert figures.cache_creation_tokens == 200
      assert figures.output_tokens == 60
      # 800 cache reads out of 1200 billed input tokens.
      assert_in_delta figures.cache_hit_rate, 0.6667, 0.001
    end

    test "histograms are bounded and still report percentiles" do
      before = Metrics.report().worktree_lock

      for value <- 1..600 do
        :telemetry.execute([:brood, :worktree_lock, :contended], %{held_ms: value}, %{root: "r"})
      end

      after_report = Metrics.report().worktree_lock
      summary = after_report.held_ms

      assert summary.count - before.held_ms.count == 600
      assert summary.samples <= 256
      assert summary.p50 <= summary.p95
      assert summary.p95 <= summary.max
      assert after_report.contended - before.contended == 600
    end

    test "reset clears counters and samples" do
      :telemetry.execute([:brood, :conversation, :crashed], %{count: 1}, %{
        agent_id: "a",
        reason: "boom"
      })

      assert Metrics.report().conversation.crashed >= 1
      Metrics.reset()
      assert Metrics.report().conversation.crashed == 0
      assert Metrics.report().eval.duration_ms.samples == 0
    end
  end

  describe "server.metrics operator surface" do
    test "the dispatch method returns the live aggregate over the existing socket protocol" do
      :telemetry.execute([:brood, :conversation, :crashed], %{count: 1}, %{
        agent_id: "agent-7",
        reason: "killed"
      })

      result = Dispatch.handle(%{"id" => "m1", "method" => "server.metrics"}, nil)

      assert result.conversation.crashed >= 1
      assert is_map(result.eval)
      assert is_map(result.provider)
      assert result.uptime_ms >= 0
      assert Jason.encode!(result) =~ "crashed"
    end
  end
end
