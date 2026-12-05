defmodule Brood.Server.GitWorktreeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{GitWorktree, Paths}

  setup do
    on_exit(fn -> File.rm_rf(Path.join(Paths.state_dir(), "worktrees")) end)
    :ok
  end

  test "list returns the main checkout of a fresh repo" do
    repo = new_repo!()

    assert {:ok, [main]} = GitWorktree.list(repo)
    assert main.path == repo
    assert main.branch == "master" or main.branch == "main"
    refute main.detached?
    refute main.bare?
    assert GitWorktree.primary?(repo, repo)
    assert GitWorktree.current_branch(repo) == main.branch
  end

  test "list of a non-git directory is not_a_git_repository" do
    tmp = fresh_tmp!("not-git")
    assert {:error, :not_a_git_repository} = GitWorktree.list(tmp)
  end

  test "current_branch returns nil for non-existent directory without error" do
    non_existent =
      Path.join(System.tmp_dir!(), "brood-missing-#{System.unique_integer([:positive])}")

    assert GitWorktree.current_branch(non_existent) == nil
  end

  test "add creates a linked worktree on a new branch from HEAD" do
    repo = new_repo!()
    write!(repo, "README.txt", "changed on main\n")
    commit_all!(repo, "ahead")
    {:ok, [main]} = GitWorktree.list(repo)
    head = main.head

    assert {:ok, tree} = GitWorktree.add(repo, "feat/isolated")
    assert tree.created?
    assert tree.branch == "feat/isolated"
    assert tree.head == head
    assert File.dir?(tree.path)
    assert File.exists?(Path.join(tree.path, "README.txt"))
    assert GitWorktree.managed_path?(tree.path)
    refute GitWorktree.primary?(repo, tree.path)
    assert GitWorktree.same_repository?(repo, tree.path)
    assert GitWorktree.current_branch(tree.path) == "feat/isolated"

    # The original checkout did not move.
    assert GitWorktree.current_branch(repo) == main.branch
  end

  test "add of an already-checked-out branch reuses that worktree" do
    repo = new_repo!()
    {:ok, first} = GitWorktree.add(repo, "feat/reuse")
    assert first.created?

    assert {:ok, second} = GitWorktree.add(repo, "feat/reuse")
    refute second.created?
    assert second.path == first.path
    assert second.branch == "feat/reuse"
  end

  test "add of an existing unused branch checks it out in a new worktree" do
    repo = new_repo!()
    git!(repo, ["branch", "feat/existing"])

    assert {:ok, tree} = GitWorktree.add(repo, "feat/existing")
    assert tree.created?
    assert tree.branch == "feat/existing"
    assert GitWorktree.current_branch(tree.path) == "feat/existing"
  end

  test "add honors an explicit base other than HEAD" do
    repo = new_repo!()
    {:ok, [main]} = GitWorktree.list(repo)
    baseline = main.head
    write!(repo, "README.txt", "later\n")
    commit_all!(repo, "later")

    assert {:ok, tree} = GitWorktree.add(repo, "feat/from-base", base: baseline)
    assert tree.head == baseline
    assert File.read!(Path.join(tree.path, "README.txt")) == "baseline\n"
  end

  test "resolve accepts a path or a branch name" do
    repo = new_repo!()
    {:ok, tree} = GitWorktree.add(repo, "feat/find-me")

    assert {:ok, ^tree} = match_tree(GitWorktree.resolve(repo, tree.path), tree)
    assert {:ok, found} = GitWorktree.resolve(repo, "feat/find-me")
    assert found.path == tree.path
    assert {:error, :not_found} = GitWorktree.resolve(repo, "feat/missing")
  end

  test "remove deletes a linked worktree and leaves the main checkout" do
    repo = new_repo!()
    {:ok, tree} = GitWorktree.add(repo, "feat/gone")
    assert File.dir?(tree.path)

    assert :ok = GitWorktree.remove(repo, tree.path)
    refute File.dir?(tree.path)
    assert {:ok, [main]} = GitWorktree.list(repo)
    assert main.path == repo
  end

  test "add of a remote-only branch checks out the remote tip, not HEAD" do
    repo = new_repo!()
    {:ok, [main]} = GitWorktree.list(repo)
    baseline = main.head
    write!(repo, "README.txt", "later on main\n")
    commit_all!(repo, "later")
    {:ok, [later]} = GitWorktree.list(repo)
    refute later.head == baseline

    # Simulate a fetched remote branch that was never checked out locally.
    {_, 0} = git!(repo, ["update-ref", "refs/remotes/origin/feat/from-origin", baseline])

    refute match?(
             {_, 0},
             System.cmd("git", ["show-ref", "--verify", "--quiet", "refs/heads/feat/from-origin"],
               cd: repo
             )
           )

    assert {:ok, tree} = GitWorktree.add(repo, "feat/from-origin")
    assert tree.created?
    assert tree.branch == "feat/from-origin"
    assert tree.head == baseline
    assert File.read!(Path.join(tree.path, "README.txt")) == "baseline\n"
    assert GitWorktree.current_branch(tree.path) == "feat/from-origin"
  end

  test "add prefers a local branch when a remote of the same name also exists" do
    repo = new_repo!()
    git!(repo, ["branch", "feat/both"])
    {:ok, [main]} = GitWorktree.list(repo)
    write!(repo, "README.txt", "remote tip\n")
    commit_all!(repo, "remote tip")
    {:ok, [remote_tip]} = GitWorktree.list(repo)
    {_, 0} = git!(repo, ["update-ref", "refs/remotes/origin/feat/both", remote_tip.head])

    assert {:ok, tree} = GitWorktree.add(repo, "feat/both")
    assert tree.created?
    assert tree.head == main.head
    assert File.read!(Path.join(tree.path, "README.txt")) == "baseline\n"
  end

  test "default_path lives under the Brood-managed worktrees directory" do
    repo = new_repo!()
    path = GitWorktree.default_path(repo, "feat/foo")
    assert GitWorktree.managed_path?(path)
    assert String.ends_with?(path, "feat-foo")
  end

  defp match_tree({:ok, found}, expected) do
    assert found.path == expected.path
    assert found.branch == expected.branch
    {:ok, expected}
  end

  defp new_repo! do
    tmp = fresh_tmp!("repo")
    git!(tmp, ["init", "-q"])
    git!(tmp, ["config", "user.email", "test@brood.local"])
    git!(tmp, ["config", "user.name", "GitWorktree Test"])
    git!(tmp, ["config", "commit.gpgsign", "false"])
    write!(tmp, "README.txt", "baseline\n")
    commit_all!(tmp, "baseline")
    tmp
  end

  defp fresh_tmp!(label) do
    tmp = Path.join(System.tmp_dir!(), "brood-gwt-#{label}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    tmp
  end

  defp commit_all!(tmp, message) do
    {_, 0} = git!(tmp, ["add", "-A"])
    {_, 0} = git!(tmp, ["commit", "-q", "-m", message])
    tmp
  end

  defp git!(tmp, args) do
    {output, status} = System.cmd("git", args, cd: tmp, stderr_to_stdout: true)
    assert status == 0, output
    {output, status}
  end

  defp write!(tmp, path, contents) do
    File.mkdir_p!(Path.dirname(Path.join(tmp, path)))
    File.write!(Path.join(tmp, path), contents)
  end
end
