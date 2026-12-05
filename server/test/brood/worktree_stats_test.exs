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
end
