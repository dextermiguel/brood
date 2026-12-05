defmodule Brood.Server.WorktreeRuntimeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, Agents, Paths}

  setup do
    on_exit(fn ->
      Process.delete(:brood_agent_id)
      File.rm_rf(Path.join(Paths.state_dir(), "worktrees"))
    end)

    :ok
  end

  test "agent_project_root prefers an attached work_root over the scope" do
    repo = new_repo!()
    work = Path.join(fresh_tmp!("work"), "tree")
    File.mkdir_p!(work)
    id = metadata_agent(project_root: repo, work_root: work)

    assert Paths.agent_scope_root(id) == repo
    assert Paths.agent_project_root(id) == work
  end

  test "a vanished work_root stays attached and does not fall back to the checkout" do
    repo = new_repo!()
    missing = Path.join(System.tmp_dir!(), "brood-missing-#{System.unique_integer([:positive])}")
    id = metadata_agent(project_root: repo, work_root: missing)

    assert Paths.agent_project_root(id) == missing
    assert Paths.agent_scope_root(id) == repo
    assert Paths.work_root_missing?(id)
    assert Paths.agent_git_root(id) == repo
  end

  test "worktree_add attaches this agent without changing roster scope" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    assert {:ok, wt} = Brood.worktree_add("feat/runtime")
    assert wt.created?
    assert wt.attached?
    assert wt.branch == "feat/runtime"
    assert File.dir?(wt.path)
    assert File.exists?(Path.join(wt.path, "README.txt"))

    metadata = AgentMetadata.load(agent.id)
    assert metadata.project_root == Paths.normalize_root(repo)
    assert metadata.work_root == Paths.normalize_root(wt.path)
    assert Paths.agent_project_root(agent.id) == metadata.work_root
    assert Paths.agent_scope_root(agent.id) == metadata.project_root

    # Still the same project in the roster.
    peers = Brood.agents()
    assert Enum.any?(peers, &(&1.id == agent.id))
    me = Enum.find(peers, &(&1.id == agent.id))
    assert me.work_root == metadata.work_root
    assert me.git_branch == "feat/runtime"

    trees = Brood.worktrees()
    current = Enum.find(trees, & &1.current?)
    assert current.branch == "feat/runtime"
    assert current.managed?
    assert current.pr == nil
  end

  test "use_worktree :root returns the agent to the original checkout" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    assert {:ok, wt} = Brood.worktree_add("feat/roundtrip")
    assert {:ok, back} = Brood.use_worktree(:root)
    assert Paths.normalize_root(back.path) == Paths.normalize_root(repo)
    assert AgentMetadata.load(agent.id).work_root == nil
    assert Paths.agent_project_root(agent.id) == Paths.normalize_root(repo)

    # The linked worktree is still there to reattach by branch.
    assert {:ok, again} = Brood.use_worktree("feat/roundtrip")
    assert again.path == wt.path
    assert AgentMetadata.load(agent.id).work_root == Paths.normalize_root(wt.path)
  end

  test "worktree_remove detaches agents and deletes a managed worktree" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    assert {:ok, wt} = Brood.worktree_add("feat/remove-me")
    assert File.dir?(wt.path)
    assert {:ok, _} = Brood.worktree_remove("feat/remove-me")
    refute File.dir?(wt.path)
    assert AgentMetadata.load(agent.id).work_root == nil
    assert {:error, "cannot remove the repository's main worktree"} = Brood.worktree_remove(repo)
  end

  test "the next eval seeds project_root from the attached worktree" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    {:ok, repl} =
      AgentRepl.start_link(agent_id: agent.id, permission_mode: "allow_all")

    on_exit(fn ->
      if Process.alive?(repl), do: GenServer.stop(repl)
    end)

    assert {:ok, inspected} = AgentRepl.eval(repl, "project_root")
    assert inspected =~ repo

    assert {:ok, wt} = Brood.worktree_add("feat/rebind")
    assert {:ok, inspected} = AgentRepl.eval(repl, "project_root")
    assert inspected =~ wt.path
    refute inspected =~ repo
  end

  test "spawn worktree: true gives the child its own branch and working tree" do
    repo = new_repo!()
    {:ok, parent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "default", "work in isolation", 0, worktree: true)

    on_exit(fn -> Agents.delete(child_id) end)

    child = AgentMetadata.load(child_id)
    assert child.project_root == Paths.normalize_root(repo)
    assert is_binary(child.work_root)
    assert child.work_root != child.project_root
    assert File.dir?(child.work_root)
    assert String.starts_with?(Brood.Server.GitWorktree.current_branch(child.work_root), "brood/")
    # Parent checkout did not move.
    assert Brood.Server.GitWorktree.current_branch(repo) in ~w(main master)
  end

  test "spawn worktree: branch name shares that tree and keeps parent scope" do
    repo = new_repo!()
    {:ok, parent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(parent.id) end)
    Process.put(:brood_agent_id, parent.id)
    assert {:ok, wt} = Brood.worktree_add("feat/shared", attach: false)

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "default", "join the branch", 0, worktree: "feat/shared")

    on_exit(fn -> Agents.delete(child_id) end)

    child = AgentMetadata.load(child_id)
    assert child.work_root == Paths.normalize_root(wt.path)
    assert child.project_root == Paths.normalize_root(repo)
  end

  test "a child inherits its parent's work_root unless told otherwise" do
    repo = new_repo!()
    {:ok, parent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(parent.id) end)
    Process.put(:brood_agent_id, parent.id)
    assert {:ok, wt} = Brood.worktree_add("feat/inherit")

    assert {:ok, child_id} = Agents.spawn(parent.id, "default", "same tree", 0)
    on_exit(fn -> Agents.delete(child_id) end)
    assert AgentMetadata.load(child_id).work_root == Paths.normalize_root(wt.path)

    assert {:ok, isolated} =
             Agents.spawn(parent.id, "default", "back on the checkout", 0, worktree: false)

    on_exit(fn -> Agents.delete(isolated) end)
    assert AgentMetadata.load(isolated).work_root == nil
  end

  test "board stays on the scope root after a worktree attach" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    %{card: card} = Brood.board_open("Worktree board stays put", claim: true)
    assert {:ok, _} = Brood.worktree_add("feat/board")
    snapshot = Brood.board()
    ids = Enum.map(snapshot.backlog ++ snapshot.active, & &1.id)
    assert card.id in ids
  end

  test "unattached roster summaries include the checkout branch" do
    repo = new_repo!()
    {raw, 0} = git!(repo, ["rev-parse", "--abbrev-ref", "HEAD"])
    branch = String.trim(raw)

    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    me = Enum.find(Brood.agents(), &(&1.id == agent.id))
    assert me.work_root in [nil, ""]
    assert me.git_branch == branch
  end

  defp metadata_agent(initial) do
    id = "wt-" <> Integer.to_string(System.unique_integer([:positive]))
    :ok = AgentMetadata.create(id, Map.new(initial))
    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(id))) end)
    id
  end

  defp new_repo! do
    tmp = fresh_tmp!("repo")
    git!(tmp, ["init", "-q"])
    git!(tmp, ["config", "user.email", "test@brood.local"])
    git!(tmp, ["config", "user.name", "Worktree Runtime Test"])
    git!(tmp, ["config", "commit.gpgsign", "false"])
    File.write!(Path.join(tmp, "README.txt"), "baseline\n")
    {_, 0} = git!(tmp, ["add", "-A"])
    {_, 0} = git!(tmp, ["commit", "-q", "-m", "baseline"])
    tmp
  end

  defp fresh_tmp!(label) do
    tmp = Path.join(System.tmp_dir!(), "brood-wtr-#{label}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    tmp
  end

  defp git!(tmp, args) do
    {output, status} = System.cmd("git", args, cd: tmp, stderr_to_stdout: true)
    assert status == 0, output
    {output, status}
  end
end
