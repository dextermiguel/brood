defmodule Brood.SchedulerTest do
  use ExUnit.Case, async: true

  defp start_scheduler(opts \\ []) do
    id = System.unique_integer([:positive])
    tmp_dir = Path.join(System.tmp_dir!(), "brood-sched-test-#{id}")
    File.mkdir_p!(tmp_dir)
    store_path = Keyword.get(opts, :store_path, Path.join(tmp_dir, "schedules.json"))
    name = :"sched_test_#{id}"

    test_pid = self()

    wake_fn =
      Keyword.get(opts, :wake_fn, fn agent_id, notice ->
        send(test_pid, {:woke, agent_id, notice})
      end)

    start_opts =
      Keyword.merge(
        [
          name: name,
          store_path: store_path,
          min_interval_ms: 10,
          wake_fn: wake_fn
        ],
        opts
      )

    {:ok, pid} = start_supervised({Scheduler, start_opts}, id: name)

    on_exit(fn ->
      File.rm_rf(tmp_dir)
    end)

    %{server: pid, name: name, store_path: store_path, tmp_dir: tmp_dir}
  end

  setup do
    entry = Enum.find(Brood.extensions(), &(&1.name == "scheduler"))
    assert entry != nil
    assert entry.status == :ok
    %{sched: entry.module}
  end

  test "Scheduler.in/4 fires once and deletes itself from disk", %{sched: sched} do
    %{server: server, store_path: store_path} = start_scheduler()

    assert {:ok, entry} =
             sched.in("ping", 25, "time is up", server: server, agent_id: "agent-1")

    assert entry.name == "ping"
    assert entry.kind == :in
    assert File.regular?(store_path)
    assert length(sched.list("agent-1", server: server)) == 1

    assert_receive {:woke, "agent-1", "[scheduler: ping] time is up"}, 1_000
    refute_receive {:woke, _, _}, 80

    assert sched.list("agent-1", server: server) == []
    assert Jason.decode!(File.read!(store_path)) == []
  end

  test "Scheduler.every/4 with max_runs: 2 fires twice and stops", %{sched: sched} do
    %{server: server, store_path: store_path} = start_scheduler()

    assert {:ok, _} =
             sched.every("heartbeat", 20, "check in",
               server: server,
               agent_id: "agent-2",
               max_runs: 2
             )

    assert_receive {:woke, "agent-2", "[scheduler: heartbeat] check in"}, 1_000
    assert_receive {:woke, "agent-2", "[scheduler: heartbeat] check in"}, 1_000
    refute_receive {:woke, _, _}, 80

    assert sched.list("agent-2", server: server) == []
    assert Jason.decode!(File.read!(store_path)) == []
  end

  test "Scheduler.watch/3 with :change captures baseline, ignores unchanged, and wakes on change",
       %{sched: sched} do
    counter = :counters.new(1, [:atomics])

    cmd_fn = fn _cmd, _cd ->
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)

      if n < 2 do
        {"same output\n", 0}
      else
        {"changed output\n", 0}
      end
    end

    %{server: server} = start_scheduler(cmd_fn: cmd_fn)

    assert {:ok, _} =
             sched.watch("git-status", "git status",
               server: server,
               agent_id: "agent-3",
               interval: 15,
               on: :change
             )

    # First two polls: baseline ("same output") + unchanged ("same output") -> 0 wakes
    # Third poll: "changed output" -> wakes!
    assert_receive {:woke, "agent-3", notice}, 1_000
    assert notice =~ "[scheduler: git-status]"
    assert notice =~ "changed output"

    # Subsequent poll still returns "changed output" -> no second wake
    refute_receive {:woke, _, _}, 80
  end

  test "Scheduler.watch/3 with :exit_zero and once: true wakes once when command succeeds",
       %{sched: sched} do
    counter = :counters.new(1, [:atomics])

    cmd_fn = fn _cmd, _cd ->
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)

      if n == 0 do
        {"still building", 1}
      else
        {"build green", 0}
      end
    end

    %{server: server} = start_scheduler(cmd_fn: cmd_fn)

    assert {:ok, entry} =
             sched.watch("ci", "make test",
               server: server,
               agent_id: "agent-4",
               interval: 15,
               on: :exit_zero
             )

    assert entry.once == true
    assert_receive {:woke, "agent-4", notice}, 1_000
    assert notice =~ "[scheduler: ci]"
    assert notice =~ "build green"
    assert notice =~ "exit 0"

    refute_receive {:woke, _, _}, 80
    assert sched.list("agent-4", server: server) == []
  end

  test "Scheduler.watch/3 with {:match, regex} wakes only when output matches", %{sched: sched} do
    counter = :counters.new(1, [:atomics])

    cmd_fn = fn _cmd, _cd ->
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)

      if n == 0 do
        {"INFO starting up", 0}
      else
        {"FATAL: disk full", 0}
      end
    end

    %{server: server} = start_scheduler(cmd_fn: cmd_fn)

    assert {:ok, _} =
             sched.watch("log-err", "tail -n 5 app.log",
               server: server,
               agent_id: "agent-5",
               interval: 15,
               on: {:match, "FATAL|PANIC"}
             )

    assert_receive {:woke, "agent-5", notice}, 1_000
    assert notice =~ "[scheduler: log-err]"
    assert notice =~ "FATAL: disk full"
    assert sched.list("agent-5", server: server) == []
  end

  test "persists schedules across GenServer restart and reschedules them", %{sched: sched} do
    id = System.unique_integer([:positive])
    tmp_dir = Path.join(System.tmp_dir!(), "brood-sched-restart-#{id}")
    File.mkdir_p!(tmp_dir)
    store_path = Path.join(tmp_dir, "schedules.json")
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    test_pid = self()
    wake_fn = fn agent_id, notice -> send(test_pid, {:woke, agent_id, notice}) end

    {:ok, pid1} =
      sched.start_link(
        name: :"sched_r1_#{id}",
        store_path: store_path,
        min_interval_ms: 10,
        wake_fn: wake_fn
      )

    assert {:ok, _} =
             sched.in("survive", 80, "restarted wake", server: pid1, agent_id: "agent-6")

    GenServer.stop(pid1)

    {:ok, pid2} =
      sched.start_link(
        name: :"sched_r2_#{id}",
        store_path: store_path,
        min_interval_ms: 10,
        wake_fn: wake_fn
      )

    on_exit(fn -> if Process.alive?(pid2), do: GenServer.stop(pid2) end)

    assert length(sched.list("agent-6", server: pid2)) == 1
    assert_receive {:woke, "agent-6", "[scheduler: survive] restarted wake"}, 1_000
  end

  test "cancel/2 removes schedule and enforces min_interval_ms floor", %{sched: sched} do
    %{server: server, store_path: store_path} = start_scheduler(min_interval_ms: 500)

    assert {:error, :interval_too_short} =
             sched.in("too-fast", 100, "nope", server: server, agent_id: "agent-7")

    assert {:ok, _} =
             sched.in("cancellable", 5_000, "should not fire",
               server: server,
               agent_id: "agent-7"
             )

    assert :ok = sched.cancel("cancellable", server: server, agent_id: "agent-7")
    assert {:error, :not_found} = sched.cancel("cancellable", server: server, agent_id: "agent-7")
    assert sched.list("agent-7", server: server) == []
    assert Jason.decode!(File.read!(store_path)) == []
  end

  test "auto-cancels schedule when owning agent no longer exists", %{sched: sched} do
    %{server: server} =
      start_scheduler(agent_exists_fn: fn _agent_id -> false end)

    assert {:ok, _} =
             sched.every("orphan", 20, "hello?", server: server, agent_id: "gone-agent")

    refute_receive {:woke, _, _}, 100
    assert sched.list("gone-agent", server: server) == []
  end

  test "tolerates malformed schedules.json on boot without crashing", %{sched: sched} do
    id = System.unique_integer([:positive])
    tmp_dir = Path.join(System.tmp_dir!(), "brood-sched-bad-#{id}")
    File.mkdir_p!(tmp_dir)
    store_path = Path.join(tmp_dir, "schedules.json")
    File.write!(store_path, "{not valid json")
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    %{server: server} = start_scheduler(store_path: store_path)
    assert sched.list(:all, server: server) == []
  end

  test "broadcasts schedules.changed to Agents subscribers on register, cancel, and completion",
       %{
         sched: sched
       } do
    :ok = Brood.Server.Agents.subscribe(self(), :observer)

    %{server: server} = start_scheduler()

    assert {:ok, created} =
             sched.every("live-check", 500, "ping", server: server, agent_id: "agent-bcast")

    assert_receive {:conversation_event,
                    %{event: "schedules.changed", schedules: [%{id: id, name: "live-check"}]}},
                   1_000

    assert id == created.id
    assert Map.has_key?(created, :interval_ms)
    assert Map.has_key?(created, :command)
    assert Map.has_key?(created, :runs)

    assert :ok = sched.cancel("live-check", server: server, agent_id: "agent-bcast")

    assert_receive {:conversation_event, %{event: "schedules.changed", schedules: []}},
                   1_000

    assert {:ok, _} =
             sched.in("one-shot-bcast", 20, "done", server: server, agent_id: "agent-bcast")

    assert_receive {:conversation_event,
                    %{event: "schedules.changed", schedules: [%{name: "one-shot-bcast"}]}},
                   1_000

    assert_receive {:woke, "agent-bcast", "[scheduler: one-shot-bcast] done"}, 1_000

    assert_receive {:conversation_event, %{event: "schedules.changed", schedules: []}},
                   1_000
  end

  test "watch wakes agent when output stays unchanged for stale_after ms", %{sched: sched} do
    %{server: server} =
      start_scheduler(cmd_fn: fn _cmd, _cd -> {"linux:running windows:running", 0} end)

    assert {:ok, view} =
             sched.watch("stall-watch", "probe",
               interval: 25,
               on: :change,
               stale_after: 70,
               message: "build check",
               server: server,
               agent_id: "agent-stall"
             )

    assert view.stale_after_ms == 70

    assert_receive {:woke, "agent-stall", notice}, 1_000
    assert notice =~ "[scheduler: stall-watch]"
    assert notice =~ "build check"
    assert notice =~ "stalled (no change for"
    assert notice =~ "linux:running windows:running"

    # Watch stays armed after alerting so recovery/completion can still fire
    assert [%{name: "stall-watch"}] = sched.list("agent-stall", server: server)
  end

  test "watch resets stale_after timer whenever probe output advances on non-:change triggers",
       %{sched: sched} do
    counter = :atomics.new(1, [])

    %{server: server} =
      start_scheduler(
        cmd_fn: fn _cmd, _cd ->
          n = :atomics.add_get(counter, 1, 1)

          cond do
            n <= 3 -> {"step #{n}/10", 0}
            true -> {"step 3/10", 0}
          end
        end
      )

    assert {:ok, _} =
             sched.watch("progress-watch", "probe",
               interval: 25,
               on: {:match, "^done$"},
               stale_after: 90,
               server: server,
               agent_id: "agent-progress"
             )

    # While output advances (steps 1..3), no stall alert fires yet
    refute_receive {:woke, "agent-progress", _}, 80

    # Once output freezes at step 3/10 for >= 90ms, stall alert fires
    assert_receive {:woke, "agent-progress", notice}, 1_000
    assert notice =~ "stalled (no change for"
    assert notice =~ "step 3/10"
  end

  test "watch wakes agent and removes itself when timeout deadline elapses", %{sched: sched} do
    %{server: server} =
      start_scheduler(cmd_fn: fn _cmd, _cd -> {"still building", 0} end)

    assert {:ok, view} =
             sched.watch("deadline-watch", "probe",
               interval: 25,
               on: {:match, "complete"},
               timeout: 70,
               server: server,
               agent_id: "agent-timeout"
             )

    assert view.timeout_ms == 70

    assert_receive {:woke, "agent-timeout", notice}, 1_000
    assert notice =~ "timed out after"
    assert notice =~ "still building"
    assert sched.list("agent-timeout", server: server) == []
  end

  test "watch wakes agent after max_errors consecutive probe failures", %{sched: sched} do
    %{server: server} =
      start_scheduler(cmd_fn: fn _cmd, _cd -> raise "ssh connection refused" end)

    assert {:ok, view} =
             sched.watch("broken-probe", "probe",
               interval: 20,
               on: :change,
               max_errors: 2,
               server: server,
               agent_id: "agent-err"
             )

    assert view.max_errors == 2

    assert_receive {:woke, "agent-err", notice}, 1_000
    assert notice =~ "[scheduler: broken-probe]"
    assert notice =~ "probe failed 2 consecutive times"
    assert notice =~ "ssh connection refused"
  end
end
