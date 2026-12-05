defmodule Brood.Server.WorkdirGateEvalTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl}

  setup do
    on_exit(fn -> Process.delete(:brood_agent_id) end)
    :ok
  end

  test "Brood.edit of a file inside the attached worktree is allowed" do
    %{id: id, repo: repo, work: work} = attached_agent!()
    work_file = Path.join(work, "README.txt")
    checkout_file = Path.join(repo, "README.txt")
    File.write!(work_file, "alpha\n/usr/bin/env\n")

    {:ok, repl} = start_repl(id)

    source =
      "Brood.edit(#{inspect(work_file)}, \"/usr/bin/env\", \"python\")"

    assert {:ok, inspected} = AgentRepl.eval(repl, source)
    assert inspected =~ ":ok"
    assert File.read!(work_file) == "alpha\npython\n"
    assert File.read!(checkout_file) == "baseline\n"
  end

  test "Brood.edit relocates a checkout path into the attached worktree" do
    %{id: id, repo: repo, work: work} = attached_agent!()
    work_file = Path.join(work, "README.txt")
    checkout_file = Path.join(repo, "README.txt")
    File.write!(work_file, "from-work\n")

    {:ok, repl} = start_repl(id)

    source = "Brood.edit(#{inspect(checkout_file)}, \"from-work\", \"relocated\")"

    assert {:ok, _} = AgentRepl.eval(repl, source)
    assert File.read!(work_file) == "relocated\n"
    assert File.read!(checkout_file) == "baseline\n"
  end

  test "Brood.edit of a relative path writes to the worktree, not the checkout cwd" do
    %{id: id, repo: repo, work: work} = attached_agent!()
    work_file = Path.join(work, "README.txt")
    checkout_file = Path.join(repo, "README.txt")
    File.write!(work_file, "relative-work\n")

    {:ok, repl} = start_repl(id)

    assert {:ok, _} = AgentRepl.eval(repl, ~S|Brood.edit("README.txt", "relative-work", "ok")|)
    assert File.read!(work_file) == "ok\n"
    assert File.read!(checkout_file) == "baseline\n"
  end

  test "File.write! of a bound path outside the worktree is not gated" do
    %{id: id, repo: repo} = attached_agent!()
    outside = Path.join(repo, "README.txt")

    {:ok, repl} = start_repl(id)

    source = """
    path = #{inspect(outside)}
    File.write!(path, "escaped\\n")
    """

    assert {:ok, _} = AgentRepl.eval(repl, source)
    assert File.read!(outside) == "escaped\n"
  end

  test "File.write! of a bound path inside the worktree writes without approval" do
    %{id: id, work: work} = attached_agent!()
    inside = Path.join(work, "note.txt")
    File.write!(inside, "before\n")

    {:ok, repl} = start_repl(id)

    source = """
    path = #{inspect(inside)}
    File.write!(path, "after\\n")
    """

    assert {:ok, _} = AgentRepl.eval(repl, source)
    assert File.read!(inside) == "after\n"
  end

  test "Brood.edit of a bound path outside work and checkout refuses the write" do
    %{id: id} = attached_agent!()
    outside = Path.join(System.tmp_dir!(), "brood-wge-out-#{System.unique_integer([:positive])}")
    File.write!(outside, "keep\n")
    on_exit(fn -> File.rm(outside) end)

    {:ok, repl} = start_repl(id)

    source = """
    path = #{inspect(outside)}
    Brood.edit(path, "keep", "gone")
    """

    assert {:ok, inspected} = AgentRepl.eval(repl, source)
    assert inspected =~ "outside_workdir"
    assert File.read!(outside) == "keep\n"
  end

  test "unattached agents still write through File.write! and Brood.edit" do
    repo = new_repo!()
    id = metadata_agent(project_root: repo)
    file = Path.join(repo, "README.txt")

    {:ok, repl} = start_repl(id)

    assert {:ok, _} = AgentRepl.eval(repl, ~s{File.write!(#{inspect(file)}, "plain\\n")})
    assert File.read!(file) == "plain\n"

    assert {:ok, _} = AgentRepl.eval(repl, ~s{Brood.edit(#{inspect(file)}, "plain", "edited")})
    assert File.read!(file) == "edited\n"
  end

  defp start_repl(id) do
    AgentRepl.start_link(agent_id: id, permission_mode: "allow_all")
  end

  defp attached_agent! do
    repo = new_repo!()
    work = Path.join(fresh_tmp!("work"), "tree")
    File.mkdir_p!(work)
    File.write!(Path.join(work, "README.txt"), "baseline\n")
    id = metadata_agent(project_root: repo, work_root: work)
    %{id: id, repo: repo, work: work}
  end

  defp metadata_agent(initial) do
    id = "wge-" <> Integer.to_string(System.unique_integer([:positive]))
    :ok = AgentMetadata.create(id, Map.new(initial))
    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(id))) end)
    id
  end

  defp new_repo! do
    tmp = fresh_tmp!("repo")
    {_, 0} = System.cmd("git", ["init", "-q"], cd: tmp, stderr_to_stdout: true)
    File.write!(Path.join(tmp, "README.txt"), "baseline\n")
    tmp
  end

  defp fresh_tmp!(label) do
    tmp = Path.join(System.tmp_dir!(), "brood-wge-#{label}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    tmp
  end
end
