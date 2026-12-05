defmodule Brood.Server.EvalAttributionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, Paths}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-eval-attr-#{System.unique_integer([:positive])}")

    project = Path.join(state_dir, "project")
    File.mkdir_p!(project)
    git!(project, ["init", "--quiet"])
    git!(project, ["config", "user.email", "test@example.com"])
    git!(project, ["config", "user.name", "Eval Attribution"])
    git!(project, ["config", "commit.gpgsign", "false"])
    git!(project, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_root = System.get_env("BROOD_PROJECT_ROOT")
    previous_agent = Process.get(:brood_agent_id)
    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("BROOD_PROJECT_ROOT", project)

    agent_id = "eval-attr-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(agent_id, %{project_root: project})
    Process.put(:brood_agent_id, agent_id)

    {:ok, repl} = AgentRepl.start_link(agent_id: agent_id, permission_mode: "allow_all")

    on_exit(fn ->
      stop_store(project)

      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_root,
        do: System.put_env("BROOD_PROJECT_ROOT", previous_root),
        else: System.delete_env("BROOD_PROJECT_ROOT")

      if previous_agent,
        do: Process.put(:brood_agent_id, previous_agent),
        else: Process.delete(:brood_agent_id)

      File.rm_rf(state_dir)
    end)

    %{project: project, agent_id: agent_id, repl: repl}
  end

  test "non-provider REPL eval attributes a written file to the running agent", %{
    repl: repl,
    agent_id: agent_id
  } do
    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s|File.write!(Path.join(project_root, "written.txt"), "from repl")|
             )

    [event] = Brood.attribution("written.txt")
    assert event.actor_kind == "agent"
    assert event.actor_id == agent_id
    assert event.op == "write"
  end

  test "eval_file attributes a written file to the running agent", %{
    repl: repl,
    agent_id: agent_id,
    project: project
  } do
    script = Path.join(project, "script.exs")

    File.write!(script, """
    File.write!(Path.join(project_root, "from_file.txt"), "via eval_file")
    """)

    assert {:ok, _} = AgentRepl.eval(repl, ~s|Brood.eval_file("#{script}")|)

    [event] = Brood.attribution("from_file.txt")
    assert event.actor_kind == "agent"
    assert event.actor_id == agent_id
  end

  test "background job attributes a written file to the agent id", %{
    agent_id: agent_id,
    project: project
  } do
    target = Path.join(project, "from_job.txt")

    job_id =
      Brood.background("write file", fn ->
        File.write!(target, "from job")
      end)

    assert {:ok, job} = Brood.await_job(job_id, 5_000)
    assert job.status == "completed"

    [event] = Brood.attribution("from_job.txt")
    assert event.actor_kind == "agent"
    assert event.actor_id == agent_id
    refute event.actor_id == inspect(self())
  end

  test "a multi-file eval records the same eval_id on every file", %{repl: repl} do
    assert {:ok, _} =
             AgentRepl.eval(repl, """
             File.write!(Path.join(project_root, "one.txt"), "a")
             File.write!(Path.join(project_root, "two.txt"), "b")
             """)

    [one] = Brood.attribution("one.txt")
    [two] = Brood.attribution("two.txt")
    assert one.eval_id == two.eval_id
    assert is_binary(one.eval_id)
  end

  test "an eval that deletes a file records op delete", %{repl: repl, project: project} do
    File.write!(Path.join(project, "gone.txt"), "existing")
    git!(project, ["add", "gone.txt"])
    git!(project, ["commit", "--quiet", "-m", "add gone"])

    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|File.rm!(Path.join(project_root, "gone.txt"))|)

    [event] = Brood.attribution("gone.txt")
    assert event.op == "delete"
  end

  test "two evals to the same path return both events in order attributed to the agent", %{
    repl: repl,
    agent_id: agent_id
  } do
    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|File.write!(Path.join(project_root, "twice.txt"), "first")|)

    assert {:ok, _} =
             AgentRepl.eval(repl, ~s|File.write!(Path.join(project_root, "twice.txt"), "second")|)

    events = Brood.attribution("twice.txt")
    assert Enum.map(events, & &1.actor_id) == [agent_id, agent_id]
    assert length(events) == 2
    assert hd(events).ts_us <= List.last(events).ts_us
  end

  defp git!(root, args) do
    {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
  end

  defp stop_store(project) do
    case Registry.lookup(Brood.Server.MutationRegistry, project_id(project)) do
      [{pid, _}] -> DynamicSupervisor.terminate_child(Brood.Server.MutationSupervisor, pid)
      [] -> :ok
    end
  end

  defp project_id(project_root) do
    :crypto.hash(:sha256, Paths.normalize_root(project_root))
    |> Base.encode16(case: :lower)
    |> String.slice(0, 12)
  end
end
