defmodule Brood.Server.RestartResumeTest do
  # Not async: swaps BROOD_STATE_DIR and restarts the supervised Agents process.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, ConversationStore, Paths}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    restart_agents()

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
      restart_agents()
    end)

    :ok
  end

  @tag :tmp_dir
  test "prepare_restart writes running agent IDs and deletes stale file when none running", %{
    tmp_dir: tmp
  } do
    {:ok, running} = Agents.create()
    {:ok, idle} = Agents.create()
    _ = Agents.context(running.id)
    _ = Agents.context(idle.id)

    running_pid = :sys.get_state(Agents).agents[running.id]
    task = sleeping_task()

    on_exit(fn ->
      if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)
    end)

    :sys.replace_state(running_pid, fn conv -> %{conv | task: task} end)
    assert {:ok, %{status: "running"}} = Agents.snapshot(running.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(idle.id)

    assert {:ok, ids} = Agents.prepare_restart()
    assert running.id in ids
    refute idle.id in ids

    resume_path = Path.join(tmp, "restart-resume.json")
    assert File.exists?(resume_path)
    {:ok, decoded} = resume_path |> File.read!() |> Jason.decode()
    assert running.id in decoded["ids"]
    refute idle.id in decoded["ids"]
    assert {:ok, _, _} = DateTime.from_iso8601(decoded["written_at"])

    # Clear the synthetic running task so no agents are running, then verify stale file removal.
    :sys.replace_state(running_pid, fn conv -> %{conv | task: nil} end)
    assert {:ok, []} = Agents.prepare_restart()
    refute File.exists?(resume_path)
  end

  @tag :tmp_dir
  test "fresh restart-resume.json is consumed on boot and resumes only listed agents", %{
    tmp_dir: tmp
  } do
    plant_dormant("resume1")
    plant_dormant("quiet1")

    resume_path = Path.join(tmp, "restart-resume.json")

    File.write!(
      resume_path,
      Jason.encode!(%{
        ids: ["resume1", "nonexistent-agent"],
        written_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })
    )

    restart_agents()

    refute File.exists?(resume_path)

    # Synchronize with Agents GenServer so handle_info({:resume_after_restart, ...}) has run.
    inventory = :sys.get_state(Agents).agents
    assert is_pid(inventory["resume1"])
    assert is_nil(inventory["quiet1"])

    {:ok, messages} = ConversationStore.load("resume1")

    assert Enum.any?(messages, fn msg ->
             msg[:role] == "user" and
               String.contains?(msg[:text] || "", "deliberately restarted")
           end)

    {:ok, quiet_messages} = ConversationStore.load("quiet1")
    assert Enum.map(quiet_messages, & &1[:text]) == ["planted quiet1"]
  end

  @tag :tmp_dir
  test "expired restart-resume.json is deleted and does not wake any agents", %{tmp_dir: tmp} do
    plant_dormant("expired1")

    resume_path = Path.join(tmp, "restart-resume.json")
    stale_time = DateTime.utc_now() |> DateTime.add(-300, :second) |> DateTime.to_iso8601()

    File.write!(
      resume_path,
      Jason.encode!(%{ids: ["expired1"], written_at: stale_time})
    )

    restart_agents()

    refute File.exists?(resume_path)
    assert is_nil(:sys.get_state(Agents).agents["expired1"])
  end

  @tag :tmp_dir
  test "missing restart-resume.json leaves boot quiet" do
    plant_dormant("dormant1")
    refute File.exists?(Path.join(Paths.state_dir(), "restart-resume.json"))

    restart_agents()

    assert is_nil(:sys.get_state(Agents).agents["dormant1"])
  end

  @tag :tmp_dir
  test "prepare_restart records healthy running agents even if another conversation is stalled",
       %{
         tmp_dir: tmp
       } do
    {:ok, running} = Agents.create()
    {:ok, stalled} = Agents.create()
    _ = Agents.context(running.id)
    _ = Agents.context(stalled.id)

    running_pid = :sys.get_state(Agents).agents[running.id]
    stalled_pid = :sys.get_state(Agents).agents[stalled.id]
    task = sleeping_task()

    on_exit(fn ->
      if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)
      if Process.alive?(stalled_pid), do: :sys.resume(stalled_pid)
    end)

    :sys.replace_state(running_pid, fn conv -> %{conv | task: task} end)
    :sys.suspend(stalled_pid)

    assert {:ok, ids} = Agents.prepare_restart()
    assert running.id in ids
    refute stalled.id in ids

    {:ok, decoded} = Path.join(tmp, "restart-resume.json") |> File.read!() |> Jason.decode()
    assert running.id in decoded["ids"]
  end

  defp plant_dormant(id) do
    :ok =
      AgentMetadata.save(id, %{
        id: id,
        name: "",
        permission_mode: "allow_all"
      })

    :ok = ConversationStore.append_message(%{role: "user", text: "planted #{id}"}, id)
  end

  defp restart_agents do
    _ = Supervisor.terminate_child(Brood.Server.Supervisor, Agents)
    {:ok, _} = Supervisor.restart_child(Brood.Server.Supervisor, Agents)
  end

  defp sleeping_task do
    Task.async(fn -> Process.sleep(:infinity) end)
  end
end
