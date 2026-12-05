defmodule Brood.Server.GatewayAttributionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Paths
  alias Brood.Server.Gateway.Session

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-gateway-attr-#{System.unique_integer([:positive])}")

    project = Path.join(state_dir, "project")
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "lib/app.ex"), "defmodule Demo do\nend\n")
    System.cmd("git", ["init", "-q", project])

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_root = System.get_env("BROOD_PROJECT_ROOT")
    previous_agent = Process.get(:brood_agent_id)
    System.put_env("BROOD_STATE_DIR", state_dir)
    System.put_env("BROOD_PROJECT_ROOT", project)
    Process.delete(:brood_agent_id)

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

    %{project: project}
  end

  test "a gateway file write is attributed to that connection", %{project: project} do
    {:ok, state} = connect(project)

    assert %{file: %{path: "lib/app.ex"}} =
             write(state, "w1", "lib/app.ex", "defmodule Demo do\n  :ok\nend\n")

    [event] = Brood.attribution("lib/app.ex")
    assert event.actor_kind == "gateway"
    assert event.actor_id == state.connection_id
    assert event.parent_id == nil
    assert event.eval_id == nil
    assert event.op == "write"
    assert event.worktree_root == project
    assert event.lines_added > 0
    assert is_binary(event.patch)
  end

  test "two connections writing the same file produce distinct actor ids", %{project: project} do
    {:ok, first} = connect(project)
    {:ok, second} = connect(project)

    assert %{file: _} = write(first, "a1", "lib/app.ex", "first connection\n")
    assert %{file: _} = write(second, "b1", "lib/app.ex", "second connection\n")

    events = Brood.attribution("lib/app.ex")
    assert Enum.map(events, & &1.actor_id) == [first.connection_id, second.connection_id]
    assert first.connection_id != second.connection_id
    assert Enum.all?(events, &(&1.actor_kind == "gateway"))
  end

  test "two writes from one connection share the same actor id", %{project: project} do
    {:ok, state} = connect(project)

    assert %{file: _} = write(state, "w1", "lib/app.ex", "one\n")
    assert %{file: _} = write(state, "w2", "lib/app.ex", "two\n")

    events = Brood.attribution("lib/app.ex")
    assert length(events) == 2
    assert Enum.map(events, & &1.actor_id) == [state.connection_id, state.connection_id]
  end

  defp connect(project) do
    {:ok, state} = Session.init(authentication: :local, default_scope: project)
    assert_receive :send_ready
    {:ok, state}
  end

  defp write(state, id, path, content) do
    payload =
      Jason.encode!(%{
        type: "request",
        id: id,
        method: "project.file.write",
        params: %{path: path, content: content}
      })

    assert {:ok, ^state} = Session.handle_in({payload, opcode: :text}, state)
    assert_receive {:response, ^id, result}, 1_000
    result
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
