defmodule Brood.Server.WorktreeStatsTest do
  use ExUnit.Case, async: true

  alias Brood.Server.WorktreeStats

  test "counts only files and lines whose worktree stats changed" do
    before = %{"changed.ex" => {2, 1}, "untouched.ex" => {4, 0}}
    after_snapshot = %{"changed.ex" => {5, 2}, "untouched.ex" => {4, 0}, "new.ex" => {3, 0}}

    assert WorktreeStats.delta(before, after_snapshot) == %{
             files_changed: 2,
             lines_changed: 7
           }
  end

  test "identical non-nil trees (e.g. git commit without worktree edits) do not double-count" do
    before = %{root: "/tmp", files: %{"a.ex" => {10, 2}, "b.ex" => {3, 0}}, tree: "same"}
    current = %{root: "/tmp", files: %{}, tree: "same"}

    assert WorktreeStats.changes(before, current) == %{
             files_changed: 0,
             lines_changed: 0,
             diff: []
           }
  end

  test "nil-tree fallback reports deleted untracked files as removals, not additions" do
    before = %{root: "/tmp", files: %{"untracked.log" => {50, 0}}, tree: nil}
    current = %{root: "/tmp", files: %{}, tree: nil}

    changes = WorktreeStats.changes(before, current)
    assert changes.files_changed == 1
    assert changes.lines_changed == 50
    assert [%{path: "untracked.log", added: 0, removed: 50, patch: ""}] = changes.diff
  end

  test "committing staged edits in a real git repo reports zero worktree changes" do
    tmp = Path.join(System.tmp_dir!(), "brood-wtcommit-98178")
    File.mkdir_p!(tmp)

    try do
      {_, 0} = System.cmd("git", ["init", "-q"], cd: tmp)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: tmp)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: tmp)
      {_, 0} = System.cmd("git", ["config", "commit.gpgsign", "false"], cd: tmp)

      File.write!(Path.join(tmp, "a.txt"), "one\n")
      {_, 0} = System.cmd("git", ["add", "a.txt"], cd: tmp)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "init"], cd: tmp)

      # Eval 1: edit a.txt
      before_edit = WorktreeStats.capture(tmp)
      File.write!(Path.join(tmp, "a.txt"), "one\ntwo\nthree\n")
      after_edit = WorktreeStats.capture(tmp)
      edit_changes = WorktreeStats.changes(before_edit, after_edit)
      assert edit_changes.files_changed == 1
      assert [%{path: "a.txt", added: 2, removed: 0}] = edit_changes.diff

      # Eval 2: git commit moves HEAD without changing the working tree
      before_commit = WorktreeStats.capture(tmp)
      {_, 0} = System.cmd("git", ["add", "a.txt"], cd: tmp)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "add lines"], cd: tmp)
      after_commit = WorktreeStats.capture(tmp)

      assert WorktreeStats.changes(before_commit, after_commit) == %{
               files_changed: 0,
               lines_changed: 0,
               diff: []
             }
    after
      File.rm_rf!(tmp)
    end
  end

  test "snapshot and capture degrade when git cannot describe the tree" do
    tmp = Path.join(System.tmp_dir!(), "brood-wtstats-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    File.write!(Path.join(tmp, "hello.txt"), "hello")

    try do
      assert WorktreeStats.snapshot(tmp) == %{}

      captured = WorktreeStats.capture(tmp)
      assert captured.root == tmp
      assert captured.files == %{}
      assert captured.tree == nil
    after
      File.rm_rf!(tmp)
    end
  end

  @tag :tmp_dir
  test "capture writes zero objects to .git/objects, handles large untracked binaries, same-size edits, and renames",
       %{tmp_dir: tmp} do
    {_, 0} = System.cmd("git", ["init", "-q"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "commit.gpgsign", "false"], cd: tmp)

    File.write!(Path.join(tmp, "tracked.txt"), "aaa\n")
    {_, 0} = System.cmd("git", ["add", "tracked.txt"], cd: tmp)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "init"], cd: tmp)

    # Large untracked binary (> 256 KB) sitting in the worktree
    File.write!(Path.join(tmp, "big.mp4"), :binary.copy(<<0, 1, 2, 3>>, 100_000))

    objects_before = Path.wildcard(Path.join(tmp, ".git/objects/??/*")) |> Enum.sort()

    # 1. Capture + same-size same-second edit on already-dirty tracked file
    File.write!(Path.join(tmp, "tracked.txt"), "bbb\n")
    c1 = WorktreeStats.capture(tmp)
    File.write!(Path.join(tmp, "tracked.txt"), "ccc\n")
    c2 = WorktreeStats.capture(tmp)
    changes1 = WorktreeStats.changes(c1, c2)

    assert changes1.files_changed == 1

    assert [%{path: "tracked.txt", status: "modified", added: 1, removed: 1, patch: patch}] =
             changes1.diff

    assert patch =~ "-bbb"
    assert patch =~ "+ccc"

    # 2. Exact rename detected cleanly
    c3 = WorktreeStats.capture(tmp)
    File.rename!(Path.join(tmp, "tracked.txt"), Path.join(tmp, "renamed.txt"))
    c4 = WorktreeStats.capture(tmp)
    changes2 = WorktreeStats.changes(c3, c4)

    assert [%{path: "renamed.txt", status: "renamed", patch: rpatch}] = changes2.diff
    assert rpatch =~ "rename from tracked.txt"
    assert rpatch =~ "rename to renamed.txt"

    # Zero loose objects written into .git/objects across all captures/diffs!
    objects_after = Path.wildcard(Path.join(tmp, ".git/objects/??/*")) |> Enum.sort()
    assert objects_after == objects_before
  end

  @tag :tmp_dir
  test "diff_contents ignores GIT_EXTERNAL_DIFF and unborn-HEAD commit of >256 files emits no false binary diffs",
       %{tmp_dir: tmp} do
    # I4: external diff helper must never break unified hunk parsing
    prev_ext = System.get_env("GIT_EXTERNAL_DIFF")
    System.put_env("GIT_EXTERNAL_DIFF", "/bin/true")

    on_exit(fn ->
      if prev_ext,
        do: System.put_env("GIT_EXTERNAL_DIFF", prev_ext),
        else: System.delete_env("GIT_EXTERNAL_DIFF")
    end)

    entry =
      Brood.Server.WorktreeDiff.diff_contents("sample.txt", {:text, "old\n"}, {:text, "new\n"})

    assert %{path: "sample.txt", status: "modified", added: 1, removed: 1, patch: patch} = entry
    assert patch =~ "-old"
    assert patch =~ "+new"

    # I5: unborn-HEAD repo with >256 staged files committed in one eval -> 0 false binary changes
    {_, 0} = System.cmd("git", ["init", "-q"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "commit.gpgsign", "false"], cd: tmp)

    for i <- 1..270 do
      File.write!(Path.join(tmp, "f#{i}.txt"), "line #{i}\n")
    end

    {_, 0} = System.cmd("git", ["add", "-A"], cd: tmp)

    before_commit = WorktreeStats.capture(tmp)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "initial bulk commit"], cd: tmp)
    after_commit = WorktreeStats.capture(tmp)

    changes = WorktreeStats.changes(before_commit, after_commit)
    assert changes.files_changed == 0
    assert changes.diff == []
  end

  describe "git subprocess ports" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "brood-wtports-#{System.unique_integer([:positive])}")
      repo = Path.join(tmp, "repo")
      File.mkdir_p!(repo)
      on_exit(fn -> File.rm_rf!(tmp) end)

      for n <- 1..30, do: File.write!(Path.join(repo, "f#{n}.txt"), "one\n")

      {_, 0} = System.cmd("git", ["init", "-q"], cd: repo)
      {_, 0} = System.cmd("git", ["add", "."], cd: repo)

      {_, 0} =
        System.cmd(
          "git",
          ~w(-c user.email=test@example.com -c user.name=Test -c commit.gpgsign=false
             commit -q -m init),
          cd: repo
        )

      {:ok, repo: repo, outside: tmp}
    end

    # Port.list/0 is VM-wide and other async tests open ports, so only count the
    # ones this process owns. A leaked port stays owned until its caller exits.
    defp owned_ports do
      Enum.filter(Port.list(), &(Port.info(&1, :connected) == {:connected, self()}))
    end

    # Each file is clean before the edit, so its pre-image comes from git.
    defp edit_and_diff(repo) do
      before = WorktreeStats.capture(repo)
      for n <- 1..30, do: File.write!(Path.join(repo, "f#{n}.txt"), "one\ntwo\n")
      WorktreeStats.changes(before, WorktreeStats.capture(repo))
    end

    test "are closed while the calling process is still alive", %{repo: repo, outside: outside} do
      baseline = owned_ports()

      assert %{files_changed: 30, lines_changed: 30} = edit_and_diff(repo)
      assert owned_ports() == baseline

      # git exits non-zero outside a repository.
      assert %{tree: nil} = WorktreeStats.capture(outside)
      assert owned_ports() == baseline

      assert %{timed_out: true} = WorktreeStats.capture(repo, timeout_ms: 0)
      assert owned_ports() == baseline
    end

    test "leave nothing in the mailbox of a caller that traps exits", %{repo: repo} do
      Process.flag(:trap_exit, true)

      for _ <- 1..20, do: assert(%{mode: :porcelain} = WorktreeStats.capture(repo))
      assert Process.info(self(), :messages) == {:messages, []}
    end
  end
end
