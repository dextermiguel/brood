defmodule Brood.Server.ReplSpeedAndAttributionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{
    AgentMetadata,
    AgentRepl,
    Mutations,
    ProjectFiles,
    ReplCheckpoint,
    WorktreeLock,
    WorktreeStats
  }

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "brood-repl-speed-#{System.unique_integer([:positive])}"
      )

    state_dir = Path.join(tmp, "state")
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(state_dir)
    File.mkdir_p!(repo)

    git!(repo, ["init", "--quiet"])
    git!(repo, ["config", "user.email", "test@example.com"])
    git!(repo, ["config", "user.name", "REPL Speed Test"])
    File.write!(Path.join(repo, ".gitignore"), ".env\n")
    File.write!(Path.join(repo, "seed.txt"), "line1\nline2\nline3\n")
    File.write!(Path.join(repo, "second.txt"), "alpha\nbeta\n")
    File.write!(Path.join(repo, ".env"), "SECRET=nope\n")
    git!(repo, ["add", ".gitignore", "seed.txt", "second.txt"])
    git!(repo, ["commit", "--quiet", "-m", "initial"])

    prev_state = System.get_env("BROOD_STATE_DIR")
    prev_root = System.get_env("BROOD_PROJECT_ROOT")
    prev_git_exec = Application.get_env(:brood_server, :worktree_git_executable)
    prev_git_timeout = Application.get_env(:brood_server, :worktree_git_timeout_ms)

    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("BROOD_PROJECT_ROOT", repo)

    on_exit(fn ->
      stop_mutations_store(repo)

      if prev_state,
        do: System.put_env("BROOD_STATE_DIR", prev_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if prev_root,
        do: System.put_env("BROOD_PROJECT_ROOT", prev_root),
        else: System.delete_env("BROOD_PROJECT_ROOT")

      if prev_git_exec,
        do: Application.put_env(:brood_server, :worktree_git_executable, prev_git_exec),
        else: Application.delete_env(:brood_server, :worktree_git_executable)

      if prev_git_timeout,
        do: Application.put_env(:brood_server, :worktree_git_timeout_ms, prev_git_timeout),
        else: Application.delete_env(:brood_server, :worktree_git_timeout_ms)

      File.rm_rf!(tmp)
    end)

    %{tmp: tmp, state_dir: state_dir, repo: repo}
  end

  test "unrelated alias, saved closures, and large bindings do not disable read-only fast path",
       %{
         repo: repo
       } do
    holder_id = unique_id("holder")
    fast_id = unique_id("fast")

    :ok =
      AgentMetadata.save(holder_id, %{
        id: holder_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    :ok =
      AgentMetadata.save(fast_id, %{id: fast_id, project_root: repo, permission_mode: "allow_all"})

    {:ok, holder_repl} = start_supervised({AgentRepl, agent_id: holder_id}, id: :holder_repl)

    {:ok, fast_repl} =
      start_supervised({AgentRepl, agent_id: fast_id, checkpoint?: true}, id: :fast_repl)

    # Set up alias, mutating closure, module atom binding, and a large 2,000-entry map.
    assert {:ok, _} = AgentRepl.eval(fast_repl, "alias Enum, as: E")

    assert {:ok, _} =
             AgentRepl.eval(
               fast_repl,
               ~s|writer = fn -> File.write!(Path.join(project_root, "seed.txt"), "from_closure\\n") end; :ok|
             )

    assert {:ok, _} = AgentRepl.eval(fast_repl, "mod_atom = :init; :ok")

    assert {:ok, _} =
             AgentRepl.eval(
               fast_repl,
               ~s|big = Map.new(1..2_000, fn i -> {i, "val_\#{i}"} end); map_size(big)|
             )

    _ = WorktreeLock.take_stats(fast_id)

    # Holder takes WorktreeLock for 1.2s.
    holder_task =
      Task.async(fn ->
        AgentRepl.eval(holder_repl, "Process.sleep(1_200); :holder_done")
      end)

    Process.sleep(150)

    # Pure / read-only expressions that do not reference `writer` or `mod_atom`
    # must all bypass WorktreeLock and complete well below the 1.2s lock hold.
    {elapsed_us, _} =
      :timer.tc(fn ->
        assert {:ok, "2"} = AgentRepl.eval(fast_repl, "1 + 1")
        assert {:ok, "[2, 4, 6]"} = AgentRepl.eval(fast_repl, "E.map([1, 2, 3], &(&1 * 2))")
        assert {:ok, _} = AgentRepl.eval(fast_repl, "System.monotonic_time(:millisecond)")
        assert {:ok, _} = AgentRepl.eval(fast_repl, "DateTime.utc_now() |> DateTime.to_iso8601()")
        assert {:ok, out} = AgentRepl.eval(fast_repl, ~s|Brood.read("seed.txt")|)
        assert out =~ "line1"

        assert {:ok, g_out} =
                 AgentRepl.eval(
                   fast_repl,
                   ~s'Brood.gather(a: {:read, "seed.txt"}, c: {:read, "second.txt"}) |> Map.keys() |> Enum.sort()'
                 )

        assert g_out == "[:a, :c]"
      end)

    assert div(elapsed_us, 1_000) < 700
    assert {:ok, ":holder_done"} = Task.await(holder_task, 10_000)

    # Referencing the saved mutating closure still fails closed and captures the diff.
    assert {:ok, _} = AgentRepl.eval(fast_repl, "writer.()")
    stats = WorktreeLock.take_stats(fast_id)
    assert stats.files_changed == 1
    assert [%{path: "seed.txt", status: "modified"}] = stats.diff
  end

  test "Brood.edit, File.write!, and File.rm! attribute exact diffs to mutations.db without invoking git status",
       %{tmp: tmp, repo: repo} do
    spy_log = Path.join(tmp, "git_spy.log")
    spy_git = Path.join(tmp, "spy_git.sh")
    real_git = System.find_executable("git")

    File.write!(spy_git, """
    #!/bin/sh
    echo "$@" >> #{spy_log}
    exec #{real_git} "$@"
    """)

    File.chmod!(spy_git, 0o755)
    Application.put_env(:brood_server, :worktree_git_executable, spy_git)

    agent_id = unique_id("cw-agent")

    :ok =
      AgentMetadata.save(agent_id, %{
        id: agent_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    {:ok, repl} = start_supervised({AgentRepl, agent_id: agent_id}, id: :cw_repl)

    # 1. Brood.read warms ProjectFiles cache, then Brood.edit modifies seed.txt with zero git calls.
    assert {:ok, _} = AgentRepl.eval(repl, ~s|Brood.read("seed.txt")|)
    assert {:ok, _} = AgentRepl.eval(repl, ~s|Brood.edit("seed.txt", "line2", "LINE_TWO")|)
    edit_stats = WorktreeLock.take_stats(agent_id)
    assert edit_stats.files_changed == 1
    assert edit_stats.lines_changed == 2

    assert [%{path: "seed.txt", status: "modified", added: 1, removed: 1, patch: patch}] =
             edit_stats.diff

    assert patch =~ "-line2"
    assert patch =~ "+LINE_TWO"
    refute File.exists?(spy_log)

    # 2. File.mkdir_p! + File.write! creates a new file
    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|File.mkdir_p!(Path.join(project_root, "notes")); File.write!(Path.join(project_root, "notes/new.txt"), "hello\\nworld\\n")|
             )

    write_stats = WorktreeLock.take_stats(agent_id)
    assert write_stats.files_changed == 1
    assert [%{path: "notes/new.txt", status: "added", added: 2, removed: 0}] = write_stats.diff

    # 3. Aliased File.write! + piped File.rm!
    assert {:ok, _} = AgentRepl.eval(repl, "alias File, as: F")

    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|F.write!(Path.join(project_root, "temp.txt"), "a\\nb\\n")|)

    assert [%{path: "temp.txt", status: "added", added: 2, removed: 0}] =
             WorktreeLock.take_stats(agent_id).diff

    assert {:ok, _} = AgentRepl.eval(repl, ~s'Path.join(project_root, "temp.txt") |> File.rm!()')
    rm_stats = WorktreeLock.take_stats(agent_id)
    assert rm_stats.files_changed == 1
    assert [%{path: "temp.txt", status: "deleted", added: 0, removed: 2}] = rm_stats.diff

    # Zero `git status` scans should have been invoked for any controlled write!
    spy_before_sh = if File.exists?(spy_log), do: File.read!(spy_log), else: ""
    refute spy_before_sh =~ "status"

    # Verify mutations.db recorded exact attribution for every operation.
    assert [seed_mut] = Mutations.attribution(repo, "seed.txt")
    assert seed_mut.actor_id == agent_id
    assert seed_mut.op == "write"
    assert seed_mut.lines_added == 1
    assert seed_mut.lines_removed == 1
    assert seed_mut.patch =~ "+LINE_TWO"

    assert [new_mut] = Mutations.attribution(repo, "notes/new.txt")
    assert new_mut.op == "write"
    assert new_mut.lines_added == 2
    assert new_mut.lines_removed == 0

    temp_muts = Mutations.attribution(repo, "temp.txt")
    assert Enum.map(temp_muts, & &1.op) == ["write", "delete"]
    assert Enum.map(temp_muts, &{&1.lines_added, &1.lines_removed}) == [{2, 0}, {0, 2}]

    # 4. Brood.sh writing a file still falls back to WorktreeStats and attributes accurately.
    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|Brood.sh("printf 'sh_line\\n' > sh_out.txt")|)

    sh_stats = WorktreeLock.take_stats(agent_id)
    assert sh_stats.files_changed == 1
    assert [%{path: "sh_out.txt", status: "added", added: 1, removed: 0}] = sh_stats.diff
    assert File.exists?(spy_log)
    assert File.read!(spy_log) =~ "status --porcelain=v1"

    assert [sh_mut] = Mutations.attribution(repo, "sh_out.txt")
    assert sh_mut.actor_id == agent_id
    assert sh_mut.op == "write"
    assert sh_mut.lines_added == 1
  end

  test "adversarial alias shadowing File as Enum still tracks writes accurately", %{repo: repo} do
    agent_id = unique_id("adv-alias")

    :ok =
      AgentMetadata.save(agent_id, %{
        id: agent_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    {:ok, repl} = start_supervised({AgentRepl, agent_id: agent_id}, id: :adv_alias_repl)

    assert {:ok, _} = AgentRepl.eval(repl, "alias File, as: Enum")

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|Enum.write!(Path.join(project_root, "shadowed.txt"), "hi\\n")|
             )

    stats = WorktreeLock.take_stats(agent_id)
    assert stats.files_changed == 1
    assert [%{path: "shadowed.txt", status: "added", added: 1, removed: 0}] = stats.diff
    assert [%{path: "shadowed.txt", op: "write"}] = Mutations.attribution(repo, "shadowed.txt")
  end

  test "concurrent read-only evals run in parallel without blocking on WorktreeLock", %{
    repo: repo
  } do
    holder_id = unique_id("par-holder")
    ro1_id = unique_id("par-ro1")
    ro2_id = unique_id("par-ro2")

    for id <- [holder_id, ro1_id, ro2_id] do
      :ok = AgentMetadata.save(id, %{id: id, project_root: repo, permission_mode: "allow_all"})
    end

    {:ok, holder} = start_supervised({AgentRepl, agent_id: holder_id}, id: :par_holder)
    {:ok, ro1} = start_supervised({AgentRepl, agent_id: ro1_id}, id: :par_ro1)
    {:ok, ro2} = start_supervised({AgentRepl, agent_id: ro2_id}, id: :par_ro2)

    holder_task = Task.async(fn -> AgentRepl.eval(holder, "Process.sleep(1_200); :done") end)
    Process.sleep(150)

    {elapsed_us, results} =
      :timer.tc(fn ->
        t1 = Task.async(fn -> AgentRepl.eval(ro1, ~s|Brood.read("seed.txt")|) end)
        t2 = Task.async(fn -> AgentRepl.eval(ro2, ~s|Brood.read("second.txt")|) end)
        [Task.await(t1, 5_000), Task.await(t2, 5_000)]
      end)

    assert [{:ok, out1}, {:ok, out2}] = results
    assert out1 =~ "line1"
    assert out2 =~ "alpha"
    assert div(elapsed_us, 1_000) < 700
    assert {:ok, ":done"} = Task.await(holder_task, 10_000)
  end

  test "ControlledWrite excludes gitignored secrets and build artifacts from diffs and mutations.db",
       %{repo: repo} do
    File.write!(Path.join(repo, ".gitignore"), ".env*\nignored_dir/\ntracked_ignored.txt\n")
    File.write!(Path.join(repo, "tracked_ignored.txt"), "orig\n")
    git!(repo, ["add", "-f", ".gitignore", "tracked_ignored.txt"])
    git!(repo, ["commit", "--quiet", "-m", "add gitignore rules and tracked ignored file"])

    agent_id = unique_id("cw-ignore")

    :ok =
      AgentMetadata.save(agent_id, %{
        id: agent_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    {:ok, repl} = start_supervised({AgentRepl, agent_id: agent_id}, id: :cw_ignore_repl)

    # Write, edit, truncate, and delete gitignored `.env` and `ignored_dir/build.o`.
    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|File.write!(Path.join(project_root, ".env"), "SECRET=nope\nAPI_KEY=topsecret\n")|
             )

    assert %{files_changed: 0, lines_changed: 0, diff: []} = WorktreeLock.take_stats(agent_id)

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|Brood.edit(".env", "SECRET=nope", "SECRET=rotated")|
             )

    assert %{files_changed: 0, lines_changed: 0, diff: []} = WorktreeLock.take_stats(agent_id)

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|File.write!(Path.join(project_root, ".env"), ""); File.mkdir_p!(Path.join(project_root, "ignored_dir")); File.write!(Path.join(project_root, "ignored_dir/build.o"), "artifact\n")|
             )

    assert %{files_changed: 0, lines_changed: 0, diff: []} = WorktreeLock.take_stats(agent_id)

    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|File.rm!(Path.join(project_root, ".env"))|)

    assert %{files_changed: 0, lines_changed: 0, diff: []} = WorktreeLock.take_stats(agent_id)

    # Special-character gitignored filename (quotes) must not bypass check-ignore via C-quoting.
    quoted_env = ~S(.env."q")

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|File.write!(Path.join(project_root, #{inspect(quoted_env)}), "TOKEN=leak\n")|
             )

    assert %{files_changed: 0, lines_changed: 0, diff: []} = WorktreeLock.take_stats(agent_id)
    assert Mutations.attribution(repo, quoted_env) == []

    # Tracked files matching `.gitignore` must still be diffed and attributed.
    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|Brood.edit("tracked_ignored.txt", "orig", "updated")|)

    tracked_stats = WorktreeLock.take_stats(agent_id)
    assert tracked_stats.files_changed == 1
    assert [%{path: "tracked_ignored.txt", status: "modified"}] = tracked_stats.diff

    # Zero ignored paths or secret values may ever appear in mutations.db.
    assert Mutations.attribution(repo, ".env") == []
    assert Mutations.attribution(repo, "ignored_dir/build.o") == []

    all_events = Mutations.mutations_since(repo, agent_id, 0)
    assert Enum.map(all_events, & &1.path) == ["tracked_ignored.txt"]

    refute Enum.any?(all_events, fn ev ->
             is_binary(ev.patch) and (ev.patch =~ "SECRET" or ev.patch =~ "TOKEN=leak")
           end)
  end

  test "hung git subprocess terminates cleanly within deadline, skips second capture, and returns timed-out stats",
       %{tmp: tmp, repo: repo} do
    call_log = Path.join(tmp, "hung_calls.log")
    hung_git = Path.join(tmp, "hung_git.sh")

    File.write!(hung_git, """
    #!/bin/sh
    echo "$@" >> #{call_log}
    exec sleep 30
    """)

    File.chmod!(hung_git, 0o755)
    Application.delete_env(:brood_server, :worktree_git_timeout_ms)
    assert WorktreeStats.git_timeout_ms() == 15_000

    Application.put_env(:brood_server, :worktree_git_executable, hung_git)
    Application.put_env(:brood_server, :worktree_git_timeout_ms, 200)

    {capture_us, cap} = :timer.tc(fn -> WorktreeStats.capture(repo) end)
    assert div(capture_us, 1_000) < 1_000
    assert cap.mode == :timeout
    assert cap.timed_out == true

    stats = WorktreeStats.changes(cap, cap)
    assert stats.timed_out == true
    assert stats.incomplete == true
    assert stats.diff == []

    # Reset call log before running a full-tracking eval to prove the second
    # capture is skipped when `before` already timed out.
    File.rm!(call_log)

    agent_id = unique_id("timeout-agent")

    :ok =
      AgentMetadata.save(agent_id, %{
        id: agent_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    {:ok, repl} = start_supervised({AgentRepl, agent_id: agent_id}, id: :timeout_repl)

    {eval_us, eval_res} =
      :timer.tc(fn -> AgentRepl.eval(repl, "Process.sleep(10); :survived") end)

    assert {:ok, ":survived"} = eval_res
    assert div(eval_us, 1_000) < 1_000
    eval_stats = WorktreeLock.take_stats(agent_id)
    assert eval_stats.timed_out == true
    assert eval_stats.incomplete == true

    # Only the single `before` capture should have invoked git; `after` was skipped.
    calls = call_log |> File.read!() |> String.split("\n", trim: true)
    assert length(calls) == 1
  end

  test "failed checkpoint save retries on a subsequent no-op eval once unblocked", %{
    repo: repo
  } do
    agent_id = unique_id("ckpt-retry")

    :ok =
      AgentMetadata.save(agent_id, %{
        id: agent_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    {:ok, repl} =
      start_supervised({AgentRepl, agent_id: agent_id, checkpoint?: true}, id: :ckpt_retry_1)

    # 1. Initial save succeeds (`saved_once?` becomes true).
    assert {:ok, "1"} = AgentRepl.eval(repl, "a = 1")
    ckpt_path = ReplCheckpoint.path(agent_id)
    assert File.regular?(ckpt_path)

    # 2. Block checkpoint path by turning repl.json into a directory (atomic rename fails).
    File.rm!(ckpt_path)
    File.mkdir_p!(ckpt_path)

    assert {:ok, out_err} = AgentRepl.eval(repl, "b = 2")
    assert out_err =~ "checkpoint could not be written"
    assert File.dir?(ckpt_path)

    # 3. Unblock checkpoint path; next no-op eval must NOT short-circuit on `unchanged?`
    # and must persist both `a` and `b` to disk.
    File.rm_rf!(ckpt_path)
    assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")
    assert File.regular?(ckpt_path)

    # 4. Restart REPL and confirm `b = 2` survived reload.
    :ok = stop_supervised(:ckpt_retry_1)

    {:ok, repl2} =
      start_supervised({AgentRepl, agent_id: agent_id, checkpoint?: true}, id: :ckpt_retry_2)

    assert {:ok, "{1, 2}"} = AgentRepl.eval(repl2, "{a, b}")
  end

  test "incremental checkpointing skips rewriting unchanged sessions and survives restart recovery",
       %{repo: repo} do
    agent_id = unique_id("ckpt-inc")

    :ok =
      AgentMetadata.save(agent_id, %{
        id: agent_id,
        project_root: repo,
        permission_mode: "allow_all"
      })

    {:ok, repl} =
      start_supervised({AgentRepl, agent_id: agent_id, checkpoint?: true}, id: :ckpt_repl_1)

    assert {:ok, _} = AgentRepl.eval(repl, ~s|big = String.duplicate("z", 150_000); a = 10|)
    ckpt_path = ReplCheckpoint.path(agent_id)
    assert File.exists?(ckpt_path)
    stat_before = File.stat!(ckpt_path, time: :posix)

    # Pure eval that changes no bindings or declarations should not rewrite repl.json.
    assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")
    stat_after_noop = File.stat!(ckpt_path, time: :posix)
    assert stat_after_noop.inode == stat_before.inode
    assert stat_after_noop.size == stat_before.size

    # Adding a small binding updates the checkpoint while preserving `big` and `a`.
    assert {:ok, "20"} = AgentRepl.eval(repl, "b = a + 10")
    assert {:ok, _} = AgentRepl.eval(repl, "alias Enum, as: E")

    # Restart REPL and confirm all bindings and declarations recover intact.
    :ok = stop_supervised(:ckpt_repl_1)

    {:ok, repl2} =
      start_supervised({AgentRepl, agent_id: agent_id, checkpoint?: true}, id: :ckpt_repl_2)

    assert {:ok, "{150000, 10, 20}"} = AgentRepl.eval(repl2, "{byte_size(big), a, b}")
    assert {:ok, "[2, 4]"} = AgentRepl.eval(repl2, "E.map([1, 2], &(&1 * 2))")
  end

  test "ProjectFiles cache invalidates immediately on .gitignore edit or symlink swap", %{
    repo: repo
  } do
    # Warm the cache for second.txt
    assert {:ok, %{path: "second.txt", content: "alpha\nbeta\n"}} =
             ProjectFiles.read(repo, "second.txt")

    # Second read hits cache
    assert {:ok, %{path: "second.txt"}} = ProjectFiles.read(repo, "second.txt")

    # Immediately add second.txt to .gitignore (same second) -> must reject immediately!
    File.write!(Path.join(repo, ".gitignore"), ".env\nsecond.txt\n")
    git!(repo, ["rm", "--cached", "--quiet", "second.txt"])
    assert {:error, :file_not_listed} = ProjectFiles.read(repo, "second.txt")

    # Warm cache for seed.txt, then replace with a symlink -> must reject immediately!
    assert {:ok, %{path: "seed.txt"}} = ProjectFiles.read(repo, "seed.txt")
    outside = Path.join(Path.dirname(repo), "outside_secret.txt")
    File.write!(outside, "secret\n")
    File.rm!(Path.join(repo, "seed.txt"))
    File.ln_s!(outside, Path.join(repo, "seed.txt"))
    assert {:error, :symlink_not_allowed} = ProjectFiles.read(repo, "seed.txt")
  end

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp git!(root, args) do
    {out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    out
  end

  defp stop_mutations_store(project) do
    id =
      :crypto.hash(:sha256, Brood.Server.Paths.normalize_root(project))
      |> Base.encode16(case: :lower)
      |> String.slice(0, 12)

    case Registry.lookup(Brood.Server.MutationRegistry, id) do
      [{pid, _}] -> DynamicSupervisor.terminate_child(Brood.Server.MutationSupervisor, pid)
      [] -> :ok
    end
  end
end
