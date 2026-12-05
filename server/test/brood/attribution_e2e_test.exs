defmodule Brood.AttributionE2ETest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, Dispatch, Mutations, Paths}
  alias Brood.Server.Gateway.Session

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-attr-e2e-#{System.unique_integer([:positive])}")

    project = Path.join(state_dir, "project")
    File.mkdir_p!(project)
    git!(project, ["init", "--quiet"])
    git!(project, ["config", "user.email", "test@example.com"])
    git!(project, ["config", "user.name", "Attribution E2E"])
    git!(project, ["config", "commit.gpgsign", "false"])
    git!(project, ["commit", "--quiet", "--allow-empty", "-m", "seed"])

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_root = System.get_env("BROOD_PROJECT_ROOT")
    previous_agent = Process.get(:brood_agent_id)
    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("BROOD_PROJECT_ROOT", project)

    :ok = AgentMetadata.create("agent-a", %{project_root: project})
    :ok = AgentMetadata.create("agent-b", %{project_root: project})

    {:ok, repl_a} = AgentRepl.start_link(agent_id: "agent-a", permission_mode: "allow_all")
    {:ok, repl_b} = AgentRepl.start_link(agent_id: "agent-b", permission_mode: "allow_all")

    Mutations.for_project(project)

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

    %{project: project, repl_a: repl_a, repl_b: repl_b}
  end

  test "two agents writing disjoint files attribute each file to its actor", %{
    repl_a: repl_a,
    repl_b: repl_b
  } do
    Process.put(:brood_agent_id, "agent-a")
    write_via_agent(repl_a, "a.txt", "from a")

    Process.put(:brood_agent_id, "agent-b")
    write_via_agent(repl_b, "b.txt", "from b")

    Process.put(:brood_agent_id, "agent-a")
    a_events = Brood.attribution("a.txt")
    b_events = Brood.attribution("b.txt")
    assert a_events != []
    assert b_events != []

    [a] = a_events
    [b] = b_events
    assert a.actor_kind == "agent"
    assert a.actor_id == "agent-a"
    assert b.actor_kind == "agent"
    assert b.actor_id == "agent-b"
    refute Enum.any?(a_events, &(&1.actor_id == "agent-b"))
    refute Enum.any?(b_events, &(&1.actor_id == "agent-a"))
  end

  test "two agents writing the same file return both events in order", %{
    repl_a: repl_a,
    repl_b: repl_b
  } do
    Process.put(:brood_agent_id, "agent-a")
    write_via_agent(repl_a, "shared.txt", "content X")

    Process.put(:brood_agent_id, "agent-b")
    write_via_agent(repl_b, "shared.txt", "content Y")

    Process.put(:brood_agent_id, "agent-a")
    events = Brood.attribution("shared.txt")
    assert events != []
    assert Enum.map(events, & &1.actor_id) == ["agent-a", "agent-b"]
    assert Enum.all?(events, &(&1.actor_kind == "agent"))
  end

  test "agent then gateway writes to the same file attribute both actor kinds", %{
    repl_a: repl_a,
    project: project
  } do
    Process.put(:brood_agent_id, "agent-a")
    write_via_agent(repl_a, "main.ex", "defmodule Main do\nend\n")

    {:ok, state} = Session.init(authentication: :local, default_scope: project)
    assert_receive :send_ready
    assert is_binary(state.connection_id)
    assert String.length(state.connection_id) == 32

    request = %{
      "id" => "gw-write",
      "method" => "project.file.write",
      "params" => %{"path" => "main.ex", "content" => "defmodule Main do\n  :ok\nend\n"}
    }

    assert %{file: %{path: "main.ex"}} =
             Dispatch.handle(request, project, state.connection_id)

    events = Brood.attribution("main.ex")
    assert events != []
    assert length(events) == 2
    [agent_event, gateway_event] = events
    assert agent_event.actor_kind == "agent"
    assert agent_event.actor_id == "agent-a"
    assert gateway_event.actor_kind == "gateway"
    assert gateway_event.actor_id == state.connection_id
  end

  test "who_touched returns only the paths that were written", %{
    repl_a: repl_a,
    repl_b: repl_b
  } do
    Process.put(:brood_agent_id, "agent-a")
    write_via_agent(repl_a, "a", "alpha")

    Process.put(:brood_agent_id, "agent-b")
    write_via_agent(repl_b, "b", "beta")

    Process.put(:brood_agent_id, "agent-a")
    touched = Brood.who_touched(["a", "b", "c"])
    assert touched != %{}
    assert Map.keys(touched) |> Enum.sort() == ["a", "b"]
    refute Map.has_key?(touched, "c")
    assert Enum.map(touched["a"], & &1.actor_id) == ["agent-a"]
    assert Enum.map(touched["b"], & &1.actor_id) == ["agent-b"]
  end

  test "mutations_since returns only writes after the marker", %{repl_a: repl_a} do
    Process.put(:brood_agent_id, "agent-a")
    write_via_agent(repl_a, "before.txt", "prior")
    [prior] = Brood.attribution("before.txt")
    assert prior != nil

    marker = prior.ts_us + 1
    write_via_agent(repl_a, "after-one.txt", "one")
    write_via_agent(repl_a, "after-two.txt", "two")

    events = Brood.mutations_since("agent-a", marker)
    assert events != []
    assert Enum.map(events, & &1.path) == ["after-one.txt", "after-two.txt"]
    assert Enum.all?(events, &(&1.actor_id == "agent-a"))
  end

  defp write_via_agent(repl, filename, content) do
    source = "File.write!(Path.join(project_root, #{inspect(filename)}), #{inspect(content)})"
    assert {:ok, _} = AgentRepl.eval(repl, source)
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
