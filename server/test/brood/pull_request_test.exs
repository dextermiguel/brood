defmodule Brood.Server.PullRequestTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, PullRequest}

  setup do
    previous_runner = Application.get_env(:brood_server, :gh_runner)
    previous_exec = Application.get_env(:brood_server, :gh_executable)
    previous_timeout = Application.get_env(:brood_server, :gh_timeout_ms)

    on_exit(fn ->
      restore_env(:gh_runner, previous_runner)
      restore_env(:gh_executable, previous_exec)
      restore_env(:gh_timeout_ms, previous_timeout)
      Process.delete(:brood_agent_id)
    end)

    :ok
  end

  test "lookup is nil when gh is not on PATH" do
    repo = new_repo!()
    Application.put_env(:brood_server, :gh_executable, fn _name -> nil end)

    assert PullRequest.lookup(repo) == nil
    refute PullRequest.available?()
  end

  test "lookup is nil when the repo has no remotes" do
    repo = new_repo!()
    Application.put_env(:brood_server, :gh_executable, fn _name -> "/usr/bin/gh" end)

    assert PullRequest.lookup(repo) == nil
  end

  test "lookup returns an allowlisted PR from gh pr view" do
    repo = new_repo!()

    stub_runner!(fn args, cd ->
      assert cd == repo
      assert "view" in args
      assert Enum.any?(args, &String.contains?(&1, "feat/pr"))

      {:ok,
       Jason.encode!(%{
         number: 3556,
         title: "Native git worktree support",
         url: "https://github.com/org/repo/pull/3556",
         state: "open",
         headRefName: "feat/pr",
         body: "do not leak",
         token: "gho_should_not_appear"
       })}
    end)

    pr = PullRequest.lookup(repo, branch: "feat/pr")
    assert pr.number == 3556
    assert pr.title == "Native git worktree support"
    assert pr.url == "https://github.com/org/repo/pull/3556"
    assert pr.state == "OPEN"
    assert pr.branch == "feat/pr"
    refute Map.has_key?(pr, :body)
    refute Map.has_key?(pr, :token)
    refute inspect(pr) =~ "gho_"
  end

  test "lookup is nil for non-json or failed gh output" do
    repo = new_repo!()

    stub_runner!(fn _args, _cd ->
      {:ok, "gh: To get started, run: gh auth login\nTOKEN=gho_secret\n"}
    end)

    assert PullRequest.lookup(repo, branch: "feat/x") == nil

    stub_runner!(fn _args, _cd -> {:error, :failed} end)
    assert PullRequest.lookup(repo, branch: "feat/x") == nil
  end

  test "lookup rejects non-https urls and missing numbers" do
    repo = new_repo!()

    stub_runner!(fn _args, _cd ->
      {:ok,
       Jason.encode!(%{
         number: 1,
         title: "nope",
         url: "javascript:alert(1)",
         state: "OPEN"
       })}
    end)

    assert PullRequest.lookup(repo, branch: "feat/x") == nil

    stub_runner!(fn _args, _cd ->
      {:ok,
       Jason.encode!(%{title: "no number", url: "https://github.com/o/r/pull/1", state: "OPEN"})}
    end)

    assert PullRequest.lookup(repo, branch: "feat/x") == nil
  end

  test "lookup is nil on a detached HEAD" do
    repo = new_repo!()
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: repo, stderr_to_stdout: true)

    {_, 0} =
      System.cmd("git", ["checkout", "-q", String.trim(sha)], cd: repo, stderr_to_stdout: true)

    called = :counters.new(1, [])

    stub_runner!(fn _args, _cd ->
      :counters.add(called, 1, 1)
      {:ok, "{}"}
    end)

    assert PullRequest.lookup(repo) == nil
    assert :counters.get(called, 1) == 0
  end

  test "index matches open PRs onto worktree branches" do
    repo = new_repo!()

    stub_runner!(fn args, _cd ->
      assert "list" in args

      {:ok,
       Jason.encode!([
         %{
           number: 10,
           title: "Feature",
           url: "https://github.com/o/r/pull/10",
           state: "OPEN",
           headRefName: "feat/one"
         },
         %{
           number: 11,
           title: "Other",
           url: "https://github.com/o/r/pull/11",
           state: "OPEN",
           headRefName: "feat/other"
         }
       ])}
    end)

    trees = [%{path: repo, branch: "feat/one"}, %{path: "/tmp/x", branch: "feat/missing"}]
    attached = PullRequest.attach(trees, repo)

    assert Enum.at(attached, 0).pr.number == 10
    assert Enum.at(attached, 1).pr == nil
  end

  test "index is empty when gh is missing" do
    repo = new_repo!()
    Application.put_env(:brood_server, :gh_executable, fn _name -> nil end)

    assert PullRequest.index(repo, [%{branch: "feat/one"}]) == %{}
  end

  test "a slow gh runner times out to nil rather than raising" do
    repo = new_repo!()
    Application.put_env(:brood_server, :gh_timeout_ms, 30)

    stub_runner!(fn _args, _cd ->
      Process.sleep(500)

      {:ok,
       Jason.encode!(%{
         number: 1,
         title: "late",
         url: "https://github.com/o/r/pull/1",
         state: "OPEN"
       })}
    end)

    assert PullRequest.lookup(repo, branch: "feat/x") == nil
  end

  test "Brood.pull_request/0 and worktrees/0 use the current worktree branch" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)

    {branch_out, 0} = System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"], cd: repo)
    branch = String.trim(branch_out)

    stub_runner!(fn args, _cd ->
      cond do
        "view" in args ->
          {:ok,
           Jason.encode!(%{
             number: 99,
             title: "Current",
             url: "https://github.com/o/r/pull/99",
             state: "OPEN",
             headRefName: branch
           })}

        "list" in args ->
          {:ok,
           Jason.encode!([
             %{
               number: 99,
               title: "Current",
               url: "https://github.com/o/r/pull/99",
               state: "OPEN",
               headRefName: branch
             }
           ])}

        true ->
          {:error, :failed}
      end
    end)

    pr = Brood.pull_request()
    assert pr.number == 99
    assert pr.url == "https://github.com/o/r/pull/99"

    [tree] = Brood.worktrees()
    assert tree.current?
    assert tree.pr.number == 99
  end

  test "Brood.pull_request/0 is nil when gh is absent" do
    repo = new_repo!()
    {:ok, agent} = Agents.create(project_root: repo)
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)
    Application.put_env(:brood_server, :gh_executable, fn _name -> nil end)

    assert Brood.pull_request() == nil
    assert Enum.all?(Brood.worktrees(), &(&1.pr == nil))
  end

  defp stub_runner!(fun) do
    Application.put_env(:brood_server, :gh_runner, fun)
  end

  defp restore_env(key, nil), do: Application.delete_env(:brood_server, key)
  defp restore_env(key, value), do: Application.put_env(:brood_server, key, value)

  defp new_repo! do
    tmp = Path.join(System.tmp_dir!(), "brood-pr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    git!(tmp, ["init", "-q"])
    git!(tmp, ["config", "user.email", "test@brood.local"])
    git!(tmp, ["config", "user.name", "PullRequest Test"])
    git!(tmp, ["config", "commit.gpgsign", "false"])
    File.write!(Path.join(tmp, "README.txt"), "baseline\n")
    git!(tmp, ["add", "-A"])
    git!(tmp, ["commit", "-q", "-m", "baseline"])
    tmp
  end

  defp git!(tmp, args) do
    {output, status} = System.cmd("git", args, cd: tmp, stderr_to_stdout: true)
    assert status == 0, output
    {output, status}
  end
end
