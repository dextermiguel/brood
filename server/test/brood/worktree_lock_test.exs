defmodule Brood.Server.WorktreeLockTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Brood.Server.{AgentMetadata, AgentRepl, WorktreeLock}

  defmodule SlowMcpClient do
    use GenServer

    def start_link(server_id) do
      GenServer.start_link(__MODULE__, :ok,
        name: {:via, Registry, {Brood.Server.MCP.ClientRegistry, server_id}}
      )
    end

    @impl true
    def init(:ok), do: {:ok, %{}}

    @impl true
    def handle_call({:call_tool, _name, args}, _from, state) do
      Process.sleep(Map.get(args, "sleep_ms", 0))
      {:reply, {:ok, %{"content" => [%{"type" => "text", "text" => "slow mcp ok"}]}}, state}
    end
  end

  test "eval stats are keyed by agent id, not a process id" do
    agent_id = "stats-#{System.unique_integer([:positive])}"
    stats = %{files_changed: 2, lines_changed: 4, diff: []}

    assert :ok = WorktreeLock.put_stats(agent_id, stats)
    assert WorktreeLock.take_stats(self()) == nil
    assert WorktreeLock.take_stats(agent_id) == stats
    assert WorktreeLock.take_stats(agent_id) == nil
    assert :ok = WorktreeLock.put_stats(nil, stats)
    assert WorktreeLock.take_stats(nil) == nil
  end

  test "with_lock serializes holders of the same root" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    first =
      Task.async(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            send(parent, :first_in)
            Process.sleep(200)
            send(parent, :first_out)
          end,
          lock
        )
      end)

    assert_receive :first_in, 1_000

    second =
      Task.async(fn ->
        WorktreeLock.with_lock(root, fn -> send(parent, :second_in) end, lock)
      end)

    refute_receive :second_in, 100
    assert_receive :first_out, 1_000
    assert_receive :second_in, 1_000
    Task.await(first)
    Task.await(second)
  end

  test "with_lock is reentrant for the same process" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"

    assert :nested =
             WorktreeLock.with_lock(
               root,
               fn -> WorktreeLock.with_lock(root, fn -> :nested end, lock) end,
               lock
             )
  end

  test "a crashed holder releases the lock for waiters" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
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
    Process.exit(holder, :kill)

    task = Task.async(fn -> WorktreeLock.with_lock(root, fn -> :acquired end, lock) end)
    assert Task.await(task, 2_000) == :acquired
  end

  test "force_release hands the lock to a waiter while the holder keeps running" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    holder =
      spawn(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            send(parent, {:held, self()})
            Process.sleep(:infinity)
          end,
          lock
        )
      end)

    assert_receive {:held, ^holder}, 1_000

    waiter = Task.async(fn -> WorktreeLock.with_lock(root, fn -> :acquired end, lock) end)
    refute_receive _, 100
    assert Task.yield(waiter, 100) == nil

    :ok = WorktreeLock.force_release(root, holder, lock)

    assert Task.await(waiter, 2_000) == :acquired
    # The holder never stopped: a detached eval keeps running after releasing.
    assert Process.alive?(holder)
    Process.exit(holder, :kill)
  end

  test "a release cast from a force-released worker does not steal the lock" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    holder =
      spawn(fn ->
        WorktreeLock.with_lock(root, fn -> send(parent, {:held, self()}) end, lock)
        send(parent, :holder_done)
      end)

    assert_receive {:held, ^holder}, 1_000
    :ok = WorktreeLock.force_release(root, holder, lock)

    next =
      spawn(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            send(parent, :next_in)
            Process.sleep(300)
          end,
          lock
        )
      end)

    assert_receive :next_in, 1_000
    assert_receive :holder_done, 1_000

    # The stale release cast from the original holder must not free `next`'s lock.
    Process.sleep(50)
    assert %{holder: ^next} = WorktreeLock.holder(root, lock)
  end

  test "concurrent with_lock intervals on the same root are disjoint" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"

    run = fn ->
      started = System.monotonic_time(:millisecond)
      Process.sleep(300)
      finished = System.monotonic_time(:millisecond)
      {started, finished}
    end

    first = Task.async(fn -> WorktreeLock.with_lock(root, run, lock) end)
    second = Task.async(fn -> WorktreeLock.with_lock(root, run, lock) end)
    {start_a, end_a} = Task.await(first, 5_000)
    {start_b, end_b} = Task.await(second, 5_000)

    assert end_a <= start_b or end_b <= start_a
  end

  @tag :tmp_dir
  test "concurrent locked runs do not observe each other's mutations", %{tmp_dir: tmp} do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    dir = Path.join(tmp, "shared")
    File.mkdir_p!(dir)

    first =
      Task.async(fn ->
        capture_window(dir, lock, fn ->
          File.write!(Path.join(dir, "a.txt"), "from a")
          Process.sleep(200)
        end)
      end)

    Process.sleep(50)

    second =
      Task.async(fn ->
        capture_window(dir, lock, fn ->
          File.write!(Path.join(dir, "b.txt"), "from b")
        end)
      end)

    {before_a, after_a} = Task.await(first, 5_000)
    {before_b, after_b} = Task.await(second, 5_000)

    assert after_a -- before_a == ["a.txt"]
    assert after_b -- before_b == ["b.txt"]
  end

  test "acquire retries and acquires when holder releases within the bounded retry cap" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    # Longer than a single 60ms acquire attempt, shorter than 3 attempts (3 * 60 + 2 * 100 = 380ms).
    hold_ms = 140

    previous_timeout = Application.get_env(:brood_server, :worktree_lock_acquire_timeout)
    previous_watchdog = Application.get_env(:brood_server, :worktree_lock_watchdog_ms)
    Application.put_env(:brood_server, :worktree_lock_acquire_timeout, 60)
    Application.put_env(:brood_server, :worktree_lock_watchdog_ms, 40)

    on_exit(fn ->
      restore_env(:worktree_lock_watchdog_ms, previous_watchdog)
      restore_env(:worktree_lock_acquire_timeout, previous_timeout)
    end)

    holder =
      Task.async(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            send(parent, :held)
            Process.sleep(hold_ms)
            System.monotonic_time(:millisecond)
          end,
          lock
        )
      end)

    assert_receive :held, 1_000

    waiter =
      Task.async(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            started = System.monotonic_time(:millisecond)
            %{holder: holder_pid} = WorktreeLock.holder(root, lock)
            {started, holder_pid == self()}
          end,
          lock
        )
      end)

    holder_finished = Task.await(holder, 5_000)
    {waiter_started, owns_lock?} = Task.await(waiter, 5_000)

    assert owns_lock?
    assert waiter_started >= holder_finished
  end

  test "acquire degrades open after bounded retries when a holder stays wedged, without stealing the lock" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    previous_timeout = Application.get_env(:brood_server, :worktree_lock_acquire_timeout)
    previous_watchdog = Application.get_env(:brood_server, :worktree_lock_watchdog_ms)
    Application.put_env(:brood_server, :worktree_lock_acquire_timeout, 40)
    Application.put_env(:brood_server, :worktree_lock_watchdog_ms, 25)

    handler_id = "wl-degraded-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:brood, :worktree_lock, :degraded],
      &__MODULE__.forward_telemetry/4,
      parent
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      restore_env(:worktree_lock_watchdog_ms, previous_watchdog)
      restore_env(:worktree_lock_acquire_timeout, previous_timeout)
    end)

    holder =
      spawn(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            send(parent, {:held, self()})
            Process.sleep(:infinity)
          end,
          lock
        )
      end)

    on_exit(fn -> if Process.alive?(holder), do: Process.exit(holder, :kill) end)
    assert_receive {:held, ^holder}, 1_000

    {elapsed_us, {result, log}} =
      :timer.tc(fn ->
        capture_log(fn ->
          res = WorktreeLock.with_lock(root, fn -> :ran_unlocked end, lock)
          send(parent, {:waiter_result, res})
        end)
        |> then(fn log ->
          assert_receive {:waiter_result, res}, 1_000
          {res, log}
        end)
      end)

    assert result == :ran_unlocked
    # Bounded wait: 3 attempts * 40ms + 2 sleeps * 100ms ≈ 320ms, never hangs.
    assert div(elapsed_us, 1000) < 2_000
    assert log =~ "degrading open"
    assert log =~ inspect(holder)
    assert log =~ "Process.sleep"

    assert_receive {:telemetry, [:brood, :worktree_lock, :degraded], %{attempts: 3},
                    %{root: ^root}},
                   1_000

    # Degrading open must leave the original holder's lock intact (not stolen or freed).
    assert %{holder: ^holder} = WorktreeLock.holder(root, lock)

    # Once the wedged holder exits, the lock is cleanly available again.
    Process.exit(holder, :kill)
    assert WorktreeLock.with_lock(root, fn -> :recovered end, lock) == :recovered
  end

  test "without_lock re-acquire degrades open cleanly if a peer wedges the lock while suspended" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    previous_timeout = Application.get_env(:brood_server, :worktree_lock_acquire_timeout)
    previous_watchdog = Application.get_env(:brood_server, :worktree_lock_watchdog_ms)
    Application.put_env(:brood_server, :worktree_lock_acquire_timeout, 30)
    Application.put_env(:brood_server, :worktree_lock_watchdog_ms, 20)

    on_exit(fn ->
      restore_env(:worktree_lock_watchdog_ms, previous_watchdog)
      restore_env(:worktree_lock_acquire_timeout, previous_timeout)
    end)

    wedger =
      spawn(fn ->
        receive do
          :grab ->
            WorktreeLock.with_lock(
              root,
              fn ->
                send(parent, :wedger_holding)
                Process.sleep(:infinity)
              end,
              lock
            )
        end
      end)

    on_exit(fn -> if Process.alive?(wedger), do: Process.exit(wedger, :kill) end)

    result =
      WorktreeLock.with_lock(
        root,
        fn ->
          WorktreeLock.without_lock(
            root,
            fn ->
              send(wedger, :grab)
              assert_receive :wedger_holding, 1_000
              :external_work_done
            end,
            lock
          )
        end,
        lock
      )

    # Returned cleanly without MatchError or deadlock, and did not steal wedger's lock.
    assert result == :external_work_done
    assert %{holder: ^wedger} = WorktreeLock.holder(root, lock)
  end

  test "a raised function still releases the lock" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"

    assert_raise RuntimeError, fn ->
      WorktreeLock.with_lock(root, fn -> raise "boom" end, lock)
    end

    assert WorktreeLock.with_lock(root, fn -> :reacquired end, lock) == :reacquired
  end

  test "without_lock suspends and restores the lock with its reentrancy count" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    # No-op when the caller does not hold the lock.
    assert :direct == WorktreeLock.without_lock(root, fn -> :direct end, lock)
    assert WorktreeLock.holder(root, lock) == nil

    result =
      WorktreeLock.with_lock(
        root,
        fn ->
          WorktreeLock.with_lock(
            root,
            fn ->
              WorktreeLock.without_lock(
                root,
                fn ->
                  # Another process can acquire the lock while suspended.
                  peer =
                    Task.async(fn ->
                      WorktreeLock.with_lock(root, fn -> :peer_ran end, lock)
                    end)

                  assert Task.await(peer, 2_000) == :peer_ran
                  :suspended_done
                end,
                lock
              )
              |> tap(fn _ ->
                # Re-acquired with reentrancy count 2: the inner release must
                # leave the outer lock held until the outer with_lock exits.
                assert %{holder: holder} = WorktreeLock.holder(root, lock)
                assert holder == parent
              end)
            end,
            lock
          )
          |> tap(fn _ ->
            assert %{holder: holder} = WorktreeLock.holder(root, lock)
            assert holder == parent
          end)
        end,
        lock
      )

    assert result == :suspended_done
    assert WorktreeLock.holder(root, lock) == nil
  end

  test "without_lock restores the lock even when the body raises" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    WorktreeLock.with_lock(
      root,
      fn ->
        assert_raise RuntimeError, "inside without_lock", fn ->
          WorktreeLock.without_lock(root, fn -> raise "inside without_lock" end, lock)
        end

        assert %{holder: ^parent} = WorktreeLock.holder(root, lock)
      end,
      lock
    )

    assert WorktreeLock.holder(root, lock) == nil
  end

  test "holder reports the current owner and how long it has held" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()

    assert WorktreeLock.holder(root, lock) == nil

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
    Process.sleep(120)

    assert %{holder: ^holder, held_ms: held_ms} = WorktreeLock.holder(root, lock)
    assert held_ms >= 100

    Process.exit(holder, :kill)
  end

  @tag :tmp_dir
  test "concurrent evals on a shared worktree each get only their own diff", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    work = Path.join(tmp, "worktree")
    File.mkdir_p!(work)
    git!(work, ["init", "--quiet"])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "WorktreeLock Test"])
    git!(work, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    a_id = "wt-agent-a-#{System.unique_integer([:positive])}"
    b_id = "wt-agent-b-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(a_id, %{project_root: work})
    :ok = AgentMetadata.update(b_id, %{project_root: work})

    {:ok, repl_a} =
      AgentRepl.start_link(agent_id: a_id, permission_mode: "allow_all")

    {:ok, repl_b} =
      AgentRepl.start_link(agent_id: b_id, permission_mode: "allow_all")

    slow = """
    File.write!(Path.join(project_root, "a.txt"), "from a")
    Process.sleep(400)
    :a_done
    """

    fast = """
    File.write!(Path.join(project_root, "b.txt"), "from b")
    :b_done
    """

    task_a = Task.async(fn -> AgentRepl.eval(repl_a, slow, fn _ -> :ok end, stats: true) end)
    # Let A take the lock first so B's whole eval overlaps A's window.
    Process.sleep(100)
    task_b = Task.async(fn -> AgentRepl.eval(repl_b, fast, fn _ -> :ok end, stats: true) end)

    assert {:ok, _} = Task.await(task_a, 10_000)
    assert {:ok, _} = Task.await(task_b, 10_000)

    stats_a = WorktreeLock.take_stats(a_id)
    stats_b = WorktreeLock.take_stats(b_id)

    assert Enum.map(stats_a.diff, & &1.path) == ["a.txt"]
    assert Enum.map(stats_b.diff, & &1.path) == ["b.txt"]
    assert stats_a.files_changed == 1
    assert stats_b.files_changed == 1

    # The stash is take-once: a second read reports nothing stale.
    assert WorktreeLock.take_stats(a_id) == nil
  end

  @tag :tmp_dir
  test "a detached eval releases the worktree lock instead of wedging siblings", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    work = Path.join(tmp, "worktree")
    File.mkdir_p!(work)
    git!(work, ["init", "--quiet"])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "WorktreeLock Test"])
    git!(work, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    stuck_id = "wt-stuck-#{System.unique_integer([:positive])}"
    other_id = "wt-other-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(stuck_id, %{project_root: work})
    :ok = AgentMetadata.update(other_id, %{project_root: work})

    {:ok, stuck_repl} =
      AgentRepl.start_link(
        agent_id: stuck_id,
        permission_mode: "allow_all",
        eval_timeout: 300
      )

    {:ok, other_repl} =
      AgentRepl.start_link(agent_id: other_id, permission_mode: "allow_all")

    # Mirrors the outage: an eval wedged on something external outlives its
    # budget and detaches, but keeps running.
    assert {:ok, detach_message} =
             AgentRepl.eval(stuck_repl, "Process.sleep(60_000)", fn _ -> :ok end, stats: true)

    assert detach_message =~ "detached to background job"

    # The wedged worker is still alive; the lock must no longer be its hostage.
    assert {:ok, output} =
             AgentRepl.eval(other_repl, ":sibling_ran", fn _ -> :ok end, stats: true)

    assert output =~ ":sibling_ran"

    # And the freed lock is genuinely usable: stats for the sibling are real.
    assert %{} = WorktreeLock.take_stats(other_id)

    for job <- Brood.background_jobs(), do: Brood.cancel_background(job.id)
  end

  @tag :tmp_dir
  test "an eval queued behind the lock is not charged for the wait", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    work = Path.join(tmp, "worktree")
    File.mkdir_p!(work)
    git!(work, ["init", "--quiet"])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "WorktreeLock Test"])
    git!(work, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    a_id = "wt-slow-#{System.unique_integer([:positive])}"
    b_id = "wt-queued-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(a_id, %{project_root: work})
    :ok = AgentMetadata.update(b_id, %{project_root: work})

    {:ok, repl_a} =
      AgentRepl.start_link(agent_id: a_id, permission_mode: "allow_all")

    # B's whole budget is shorter than A's hold: charged for the wait it would
    # report a 500ms timeout (and detach) for code that never ran a line.
    {:ok, repl_b} =
      AgentRepl.start_link(
        agent_id: b_id,
        permission_mode: "allow_all",
        eval_timeout: 500
      )

    slow = """
    Process.sleep(1_200)
    :a_done
    """

    task_a = Task.async(fn -> AgentRepl.eval(repl_a, slow, fn _ -> :ok end, stats: true) end)
    Process.sleep(150)

    task_b =
      Task.async(fn ->
        AgentRepl.eval(
          repl_b,
          ~s|File.write!(Path.join(project_root, "b.txt"), "ok"); :b_done|,
          fn _ -> :ok end,
          stats: true
        )
      end)

    assert {:ok, b_output} = Task.await(task_b, 10_000)
    assert b_output =~ ":b_done"
    refute b_output =~ "timed out"
    refute b_output =~ "detached"

    assert {:ok, _} = Task.await(task_a, 10_000)
  end

  @tag :tmp_dir
  test "read-only evals bypass WorktreeLock while mutating closures still capture diffs", %{
    tmp_dir: tmp
  } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    work = Path.join(tmp, "worktree")
    File.mkdir_p!(work)
    git!(work, ["init", "--quiet"])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "WorktreeLock Test"])
    File.write!(Path.join(work, "seed.txt"), "hello\n")
    git!(work, ["add", "seed.txt"])
    git!(work, ["commit", "--quiet", "-m", "seed"])

    a_id = "wt-hold-#{System.unique_integer([:positive])}"
    b_id = "wt-ro-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(a_id, %{project_root: work})
    :ok = AgentMetadata.update(b_id, %{project_root: work})

    {:ok, repl_a} = AgentRepl.start_link(agent_id: a_id, permission_mode: "allow_all")
    {:ok, repl_b} = AgentRepl.start_link(agent_id: b_id, permission_mode: "allow_all")

    # A holds WorktreeLock for 1.2s with a mutating eval.
    task_a =
      Task.async(fn ->
        AgentRepl.eval(repl_a, "Process.sleep(1_200); :a_done", fn _ -> :ok end, stats: true)
      end)

    Process.sleep(150)

    # B runs a read-only eval (including defining & calling a read-only closure):
    # it must finish in << 1s without waiting for A's WorktreeLock.
    {ro_us, {:ok, ro_out}} =
      :timer.tc(fn ->
        AgentRepl.eval(
          repl_b,
          ~s|read_fn = fn p -> File.read!(Path.join(project_root, p)) end; read_fn.("seed.txt")|,
          fn _ -> :ok end,
          stats: true
        )
      end)

    assert ro_out =~ "hello"
    assert div(ro_us, 1000) < 600

    assert {:ok, _} = Task.await(task_a, 10_000)

    # A mutating closure bound in a prior mutating eval must still take the lock
    # and capture its diff when invoked in a later eval.
    assert {:ok, _} =
             AgentRepl.eval(
               repl_b,
               ~s|writer = fn -> File.write!(Path.join(project_root, "seed.txt"), "mutated\n") end; :ok|,
               fn _ -> :ok end,
               stats: true
             )

    # Structs (non-Enumerable) and improper lists in bindings must never crash contains_fun?/2.
    assert {:ok, _} =
             AgentRepl.eval(
               repl_b,
               ~s{s = URI.parse("https://example.com"); imp = [:a | :b]; imp_nil = [:a | nil]; long_list = [1, 2, 3, 4, 5, 6, 7, 8]; :ok},
               fn _ -> :ok end,
               stats: true
             )

    assert {:ok, _} = AgentRepl.eval(repl_b, "writer.()", fn _ -> :ok end, stats: true)
    stats = WorktreeLock.take_stats(b_id)
    assert stats.files_changed == 1
    assert [%{path: "seed.txt", status: "modified"}] = stats.diff
  end

  @tag :tmp_dir
  test "lock bypass fails closed on struct literals, carried-over imports, IO devices, and deeply nested closures",
       %{tmp_dir: tmp} do
    git!(tmp, ["init", "-q"])
    git!(tmp, ["config", "user.email", "test@example.com"])
    git!(tmp, ["config", "user.name", "Test"])
    File.write!(Path.join(tmp, "a.txt"), "seed\n")
    git!(tmp, ["add", "a.txt"])
    git!(tmp, ["commit", "-q", "-m", "init"])

    id = "agent-fail-closed-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.save(id, %{id: id, project_root: tmp, permission_mode: "allow_all"})
    {:ok, repl} = start_supervised({AgentRepl, agent_id: id, project_root: tmp})

    # 1. Struct literal %File.Stream{} write must still capture diffs (I1)
    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~S|Enum.into(["from_struct\n"], %File.Stream{path: Path.join(project_root, "struct.txt"), modes: [:binary], raw: true, line_or_bytes: :line, node: node()}); :ok|,
               fn _ -> :ok end,
               stats: true
             )

    s1 = WorktreeLock.take_stats(id)
    assert s1.files_changed == 1
    assert [%{path: "struct.txt", status: "added"}] = s1.diff

    # 2. Deeply nested function (> depth 6) fails closed and captures later call (I2)
    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~S|deep = [[[[[[[fn -> File.write!(Path.join(project_root, "deep.txt"), "deep\n") end]]]]]]]; :ok|,
               fn _ -> :ok end,
               stats: true
             )

    _ = WorktreeLock.take_stats(id)

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~S|hd(hd(hd(hd(hd(hd(hd(deep))))))).(); :ok|,
               fn _ -> :ok end,
               stats: true
             )

    s2 = WorktreeLock.take_stats(id)
    assert s2.files_changed == 1
    assert [%{path: "deep.txt", status: "added"}] = s2.diff

    # 3. Clear deep binding, then import File in one eval and call bare write!/2 in next (I1)
    assert {:ok, _} =
             AgentRepl.eval(repl, "deep = nil; import File; :ok", fn _ -> :ok end, stats: true)

    _ = WorktreeLock.take_stats(id)

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~S|write!(Path.join(project_root, "imported.txt"), "imp\n")|,
               fn _ -> :ok end,
               stats: true
             )

    s3 = WorktreeLock.take_stats(id)
    assert s3.files_changed == 1
    assert [%{path: "imported.txt", status: "added"}] = s3.diff

    # 4. Variable-module capture (`m = File; f = &m.write!/2; f.(...)`) must fail closed on a fresh REPL
    id2 = "agent-cap-closed-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.save(id2, %{id: id2, project_root: tmp, permission_mode: "allow_all"})
    {:ok, repl2} = start_supervised({AgentRepl, agent_id: id2, project_root: tmp}, id: :repl_cap)

    assert {:ok, _} =
             AgentRepl.eval(
               repl2,
               ~S|m = File; f = &m.write!/2; f.(Path.join(project_root, "captured.txt"), "cap\n"); :ok|,
               fn _ -> :ok end,
               stats: true
             )

    s4 = WorktreeLock.take_stats(id2)
    assert s4.files_changed == 1
    assert [%{path: "captured.txt", status: "added"}] = s4.diff
  end

  @tag :tmp_dir
  test "foreground Brood.sh suspends WorktreeLock for both out-of-root and in-project commands",
       %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    work = Path.join(tmp, "repo")
    # Prefix-trap sibling ("repo-other" starts with "repo") proves boundary check works.
    other_repo = Path.join(tmp, "repo-other")
    File.mkdir_p!(work)
    File.mkdir_p!(other_repo)
    git!(work, ["init", "--quiet"])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "WorktreeLock Test"])
    git!(work, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    a_id = "wt-sh-a-#{System.unique_integer([:positive])}"
    b_id = "wt-sh-b-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(a_id, %{project_root: work})
    :ok = AgentMetadata.update(b_id, %{project_root: work})

    {:ok, repl_a} = AgentRepl.start_link(agent_id: a_id, permission_mode: "allow_all")
    {:ok, repl_b} = AgentRepl.start_link(agent_id: b_id, permission_mode: "allow_all")

    # 1. Out-of-root Brood.sh suspends the lock so sibling B is NOT starved.
    out_of_root_code = ~s|Brood.sh("sleep 1.2 && echo done", cd: #{inspect(other_repo)})|

    task_a =
      Task.async(fn -> AgentRepl.eval(repl_a, out_of_root_code, fn _ -> :ok end, stats: true) end)

    Process.sleep(200)

    {peer_us, {:ok, peer_out}} =
      :timer.tc(fn ->
        AgentRepl.eval(
          repl_b,
          ~s|File.write!(Path.join(project_root, "peer_unblocked.txt"), "ok"); :peer_done|,
          fn _ -> :ok end,
          stats: true
        )
      end)

    assert peer_out =~ ":peer_done"
    assert div(peer_us, 1000) < 600
    peer_stats = WorktreeLock.take_stats(b_id)
    assert Enum.map(peer_stats.diff, & &1.path) == ["peer_unblocked.txt"]

    assert {:ok, a_out} = Task.await(task_a, 10_000)
    assert a_out =~ "done"
    _ = WorktreeLock.take_stats(a_id)

    # 2. In-project Brood.sh also suspends the lock so a long test/build/SSH command
    # never stalls peer agents on the same project_root.
    in_root_code = ~s|Brood.sh("sleep 1.2 && echo from_sh > in_project.txt")|

    task_a2 =
      Task.async(fn -> AgentRepl.eval(repl_a, in_root_code, fn _ -> :ok end, stats: true) end)

    Process.sleep(200)

    {peer2_us, {:ok, peer2_out}} =
      :timer.tc(fn ->
        AgentRepl.eval(
          repl_b,
          ~s|File.write!(Path.join(project_root, "during_sh.txt"), "ok"); :b2_done|,
          fn _ -> :ok end,
          stats: true
        )
      end)

    assert peer2_out =~ ":b2_done"
    assert div(peer2_us, 1000) < 600

    assert {:ok, _} = Task.await(task_a2, 10_000)
    stats_a2 = WorktreeLock.take_stats(a_id)
    assert "in_project.txt" in Enum.map(stats_a2.diff, & &1.path)
  end

  @tag :tmp_dir
  test "Brood.mcp/3 suspends WorktreeLock so peers on the same project_root are not starved", %{
    tmp_dir: tmp
  } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    work = Path.join(tmp, "worktree")
    File.mkdir_p!(work)
    git!(work, ["init", "--quiet"])
    git!(work, ["config", "user.email", "test@example.com"])
    git!(work, ["config", "user.name", "WorktreeLock Test"])
    git!(work, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    server_id = "slow-mcp-#{System.unique_integer([:positive])}"
    {:ok, _mcp_pid} = start_supervised({SlowMcpClient, server_id})

    a_id = "wt-mcp-a-#{System.unique_integer([:positive])}"
    b_id = "wt-mcp-b-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(a_id, %{project_root: work})
    :ok = AgentMetadata.update(b_id, %{project_root: work})

    {:ok, repl_a} = AgentRepl.start_link(agent_id: a_id, permission_mode: "allow_all")
    {:ok, repl_b} = AgentRepl.start_link(agent_id: b_id, permission_mode: "allow_all")

    mcp_code = ~s|Brood.mcp(#{inspect(server_id)}, "slow", %{"sleep_ms" => 1_200})|
    task_a = Task.async(fn -> AgentRepl.eval(repl_a, mcp_code, fn _ -> :ok end, stats: true) end)
    Process.sleep(150)

    {peer_us, {:ok, peer_out}} =
      :timer.tc(fn ->
        AgentRepl.eval(
          repl_b,
          ~s|File.write!(Path.join(project_root, "during_mcp.txt"), "ok"); :mcp_peer_done|,
          fn _ -> :ok end,
          stats: true
        )
      end)

    assert peer_out =~ ":mcp_peer_done"
    assert div(peer_us, 1000) < 600
    peer_stats = WorktreeLock.take_stats(b_id)
    assert Enum.map(peer_stats.diff, & &1.path) == ["during_mcp.txt"]

    assert {:ok, a_out} = Task.await(task_a, 10_000)
    assert a_out =~ "slow mcp ok"
  end

  def forward_telemetry(event, measurements, metadata, target) do
    send(target, {:telemetry, event, measurements, metadata})
  end

  defp restore_env(key, nil), do: Application.delete_env(:brood_server, key)
  defp restore_env(key, value), do: Application.put_env(:brood_server, key, value)

  defp capture_window(dir, lock, work) do
    WorktreeLock.with_lock(
      dir,
      fn ->
        before = dir |> File.ls!() |> Enum.sort()
        work.()
        {before, dir |> File.ls!() |> Enum.sort()}
      end,
      lock
    )
  end

  defp git!(root, args) do
    {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
  end
end
