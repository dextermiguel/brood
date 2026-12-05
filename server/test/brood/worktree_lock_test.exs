defmodule Brood.Server.WorktreeLockTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, WorktreeLock}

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

  test "acquire retries then waits for the holder to release" do
    {:ok, lock} = WorktreeLock.start_link(name: :"wt_lock_#{System.unique_integer([:positive])}")
    root = "root-#{System.unique_integer([:positive])}"
    parent = self()
    hold_ms = 500

    previous = Application.get_env(:brood_server, :worktree_lock_acquire_timeout)
    Application.put_env(:brood_server, :worktree_lock_acquire_timeout, 50)
    Application.put_env(:brood_server, :worktree_lock_watchdog_ms, 30)

    on_exit(fn ->
      Application.delete_env(:brood_server, :worktree_lock_watchdog_ms)

      if previous,
        do: Application.put_env(:brood_server, :worktree_lock_acquire_timeout, previous),
        else: Application.delete_env(:brood_server, :worktree_lock_acquire_timeout)
    end)

    holder =
      Task.async(fn ->
        WorktreeLock.with_lock(
          root,
          fn ->
            send(parent, {:held, System.monotonic_time(:millisecond)})
            Process.sleep(hold_ms)
          end,
          lock
        )
      end)

    assert_receive {:held, hold_start}, 1_000

    waited_from = System.monotonic_time(:millisecond)
    waiter = Task.async(fn -> WorktreeLock.with_lock(root, fn -> :acquired end, lock) end)
    assert Task.await(waiter, 5_000) == :acquired
    waited = System.monotonic_time(:millisecond) - waited_from
    remaining = hold_ms - (waited_from - hold_start)

    assert waited >= remaining
    Task.await(holder, 5_000)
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
      Task.async(fn -> AgentRepl.eval(repl_b, ":b_done", fn _ -> :ok end, stats: true) end)

    assert {:ok, b_output} = Task.await(task_b, 10_000)
    assert b_output =~ ":b_done"
    refute b_output =~ "timed out"
    refute b_output =~ "detached"

    assert {:ok, _} = Task.await(task_a, 10_000)
  end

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
