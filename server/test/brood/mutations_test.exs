defmodule Brood.Server.MutationsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Mutations, Paths}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-mutations-#{System.unique_integer([:positive])}")

    project = Path.join(state_dir, "project")
    File.mkdir_p!(project)

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_root = System.get_env("BROOD_PROJECT_ROOT")
    previous_agent = Process.get(:brood_agent_id)
    System.put_env("BROOD_STATE_DIR", state_dir)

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

    %{state_dir: state_dir, project: project}
  end

  test "attribution returns only the events recorded for that path", %{project: project} do
    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "actor-a",
        path: "lib/a.ex",
        op: "write"
      })

    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "actor-b",
        path: "lib/b.ex",
        op: "write"
      })

    [event_a] = Mutations.attribution(project, "lib/a.ex")
    [event_b] = Mutations.attribution(project, "lib/b.ex")

    assert event_a.actor_id == "actor-a"
    assert event_a.path == "lib/a.ex"
    assert event_b.actor_id == "actor-b"
    assert event_b.path == "lib/b.ex"
  end

  test "attribution returns same-path events in the order they were recorded", %{project: project} do
    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "first",
        path: "lib/shared.ex",
        op: "write",
        ts_us: 1_000
      })

    :ok =
      Mutations.record(project, %{
        actor_kind: "gateway",
        actor_id: "second",
        path: "lib/shared.ex",
        op: "write",
        ts_us: 2_000
      })

    events = Mutations.attribution(project, "lib/shared.ex")
    assert Enum.map(events, & &1.actor_id) == ["first", "second"]
  end

  test "who_touched returns only paths that have events", %{project: project} do
    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "writer",
        path: "lib/one.ex",
        op: "write"
      })

    :ok =
      Mutations.record(project, %{
        actor_kind: "daemon",
        actor_id: "reaper",
        path: "lib/two.ex",
        op: "delete"
      })

    touched = Mutations.who_touched(project, ["lib/one.ex", "lib/two.ex", "lib/three.ex"])

    assert Map.keys(touched) |> Enum.sort() == ["lib/one.ex", "lib/two.ex"]
    assert hd(touched["lib/one.ex"]).actor_id == "writer"
    assert hd(touched["lib/two.ex"]).actor_id == "reaper"
  end

  test "mutations_since excludes events before the cutoff and includes events at or after it", %{
    project: project
  } do
    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "writer",
        path: "lib/old.ex",
        op: "write",
        ts_us: 100
      })

    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "writer",
        path: "lib/at.ex",
        op: "write",
        ts_us: 200
      })

    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "writer",
        path: "lib/new.ex",
        op: "write",
        ts_us: 300
      })

    events = Mutations.mutations_since(project, "writer", 200)
    assert Enum.map(events, & &1.path) == ["lib/at.ex", "lib/new.ex"]
  end

  test "recorded events survive terminating the store and starting it again", %{project: project} do
    :ok =
      Mutations.record(project, %{
        actor_kind: "mcp",
        actor_id: "fs-server",
        path: "lib/durable.ex",
        op: "write"
      })

    pid = Mutations.for_project(project)
    :ok = DynamicSupervisor.terminate_child(Brood.Server.MutationSupervisor, pid)
    refute Process.alive?(pid)

    [event] = Mutations.attribution(project, "lib/durable.ex")
    assert event.actor_id == "fs-server"
    assert event.path == "lib/durable.ex"
  end

  test "concurrent writers persist every event", %{project: project} do
    task_a =
      Task.async(fn ->
        for i <- 1..100 do
          :ok =
            Mutations.record(project, %{
              actor_kind: "agent",
              actor_id: "writer-a",
              path: "lib/a-#{i}.ex",
              op: "write"
            })
        end
      end)

    task_b =
      Task.async(fn ->
        for i <- 1..100 do
          :ok =
            Mutations.record(project, %{
              actor_kind: "agent",
              actor_id: "writer-b",
              path: "lib/b-#{i}.ex",
              op: "write"
            })
        end
      end)

    Task.await(task_a, 10_000)
    Task.await(task_b, 10_000)

    paths = Enum.map(1..100, &"lib/a-#{&1}.ex") ++ Enum.map(1..100, &"lib/b-#{&1}.ex")
    touched = Mutations.who_touched(project, paths)
    assert map_size(touched) == 200

    a = Mutations.mutations_since(project, "writer-a", 0)
    b = Mutations.mutations_since(project, "writer-b", 0)
    assert length(a) == 100
    assert length(b) == 100
  end

  test "Brood.attribution reads the calling agent's project", %{
    state_dir: state_dir,
    project: project
  } do
    other = Path.join(state_dir, "other")
    File.mkdir_p!(other)
    :ok = AgentMetadata.create("mut-agent", %{project_root: project})
    Process.put(:brood_agent_id, "mut-agent")

    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "mut-agent",
        path: "lib/mine.ex",
        op: "write"
      })

    :ok =
      Mutations.record(other, %{
        actor_kind: "agent",
        actor_id: "stranger",
        path: "lib/mine.ex",
        op: "write"
      })

    [event] = Brood.attribution("lib/mine.ex")
    assert event.actor_id == "mut-agent"
  end

  test "Brood.who_touched and Brood.mutations_since use the calling agent's project", %{
    project: project
  } do
    :ok = AgentMetadata.create("mut-bulk", %{project_root: project})
    Process.put(:brood_agent_id, "mut-bulk")

    :ok =
      Mutations.record(project, %{
        actor_kind: "agent",
        actor_id: "mut-bulk",
        path: "lib/touched.ex",
        op: "write",
        ts_us: 50
      })

    touched = Brood.who_touched(["lib/touched.ex", "lib/missing.ex"])
    assert Map.keys(touched) == ["lib/touched.ex"]

    since = Brood.mutations_since("mut-bulk", 50)
    assert Enum.map(since, & &1.path) == ["lib/touched.ex"]
  end

  test "Brood query APIs use Paths.project_root when the caller has no project_root", %{
    project: project
  } do
    System.put_env("BROOD_PROJECT_ROOT", project)
    Process.delete(:brood_agent_id)
    assert Paths.project_root() == Path.expand(project)

    :ok =
      Mutations.record(project, %{
        actor_kind: "daemon",
        actor_id: "boot",
        path: "lib/fallback.ex",
        op: "write"
      })

    [event] = Brood.attribution("lib/fallback.ex")
    assert event.actor_id == "boot"
    assert Map.keys(Brood.who_touched(["lib/fallback.ex"])) == ["lib/fallback.ex"]
    assert Enum.map(Brood.mutations_since("boot", 0), & &1.path) == ["lib/fallback.ex"]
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
