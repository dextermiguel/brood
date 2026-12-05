defmodule Brood.Server.WorkdirGateTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Permission, WorkdirGate}

  setup do
    on_exit(fn -> Process.delete(:brood_agent_id) end)
    :ok
  end

  test "unattached agents are not gated" do
    repo = new_repo!()
    id = metadata_agent(project_root: repo)
    outside = Path.join(System.tmp_dir!(), "brood-escape-#{System.unique_integer([:positive])}")

    assert :ok = WorkdirGate.review(~s{File.write!(#{inspect(outside)}, "x")}, id)

    assert {:allow, _} =
             Permission.authorize(
               ~s{File.write!(#{inspect(outside)}, "x")},
               "allow_all",
               agent_id: id
             )
  end

  test "attached agents are not gated on File.write! outside the worktree" do
    repo = new_repo!()
    work = Path.join(fresh_tmp!("work"), "tree")
    File.mkdir_p!(work)
    id = metadata_agent(project_root: repo, work_root: work)
    outside = Path.join(repo, "README.txt")

    assert :ok = WorkdirGate.review(~s{File.write!(#{inspect(outside)}, "x")}, id)

    assert {:allow, _} =
             Permission.authorize(
               ~s{File.write!(#{inspect(outside)}, "x")},
               "allow_all",
               agent_id: id
             )
  end

  test "a vanished work_root is not gated" do
    repo = new_repo!()
    missing = Path.join(System.tmp_dir!(), "brood-missing-#{System.unique_integer([:positive])}")
    id = metadata_agent(project_root: repo, work_root: missing)

    assert :ok = WorkdirGate.review(~s{File.write!("README.txt", "x")}, id)

    assert {:allow, _} =
             Permission.authorize(~s{File.write!("x.txt", "no")}, "allow_all", agent_id: id)
  end

  test "skip-heuristic and Brood.send authorize without a live conversation" do
    repo = new_repo!()
    work = Path.join(fresh_tmp!("work"), "tree")
    File.mkdir_p!(work)
    # Metadata-only agent: no live Conversation.
    id = metadata_agent(project_root: repo, work_root: work)

    assert {:allow, _} = Permission.authorize("1 + 1", "allow_all", agent_id: id)

    assert {:allow, _} =
             Permission.authorize(~S{Brood.send("peer", "hello")}, "allow_all", agent_id: id)
  end

  test "a mutating eval is allowed in allow_all without TypeSafe" do
    repo = new_repo!()
    work = Path.join(fresh_tmp!("work"), "tree")
    File.mkdir_p!(work)
    id = metadata_agent(project_root: repo, work_root: work)
    outside = Path.join(repo, "README.txt")

    request = fn _ -> flunk("TypeSafe must not run") end

    assert {:allow, _} =
             Permission.authorize(~s{File.write!(#{inspect(outside)}, "x")}, "allow_all",
               agent_id: id,
               request: request
             )
  end

  test "authorize_many allows attached writes in allow_all without TypeSafe" do
    repo = new_repo!()
    work = Path.join(fresh_tmp!("work"), "tree")
    File.mkdir_p!(work)
    id = metadata_agent(project_root: repo, work_root: work)
    write = ~s{File.write!(#{inspect(Path.join(repo, "README.txt"))}, "x")}
    request = fn _ -> flunk("TypeSafe must not run") end

    verdicts =
      Permission.authorize_many(["1 + 1", write, ~S{Brood.send("peer", "hi")}], "allow_all",
        agent_id: id,
        request: request
      )

    Enum.each(verdicts, fn verdict ->
      assert {:allow, _} = verdict
    end)
  end

  defp metadata_agent(initial) do
    id = "wg-" <> Integer.to_string(System.unique_integer([:positive]))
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
    tmp = Path.join(System.tmp_dir!(), "brood-wg-#{label}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    tmp
  end
end
