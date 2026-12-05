defmodule Brood.Server.StopAllRunsTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, BackgroundJobs}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "stopping everything cancels running agents and their background jobs" do
    {:ok, running} = Agents.create()
    {:ok, idle} = Agents.create()
    _ = Agents.context(running.id)
    _ = Agents.context(idle.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(running.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(idle.id)

    running_pid = :sys.get_state(Agents).agents[running.id]
    idle_pid = :sys.get_state(Agents).agents[idle.id]

    # Synthetic in-flight run: status derives from state.task only, and the
    # task must be owned by the conversation for the real cancel path to
    # shut it down.
    :sys.replace_state(running_pid, fn conv -> %{conv | task: sleeping_task()} end)
    assert {:ok, %{status: "running"}} = Agents.snapshot(running.id)

    owner = self()

    {:ok, _job} =
      BackgroundJobs.start(idle.id, "long job", fn ->
        send(owner, {:worker, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:worker, worker}, 2_000

    # stopped_runs/stopped_jobs are daemon-wide totals over a registry this
    # test shares, and a background job that settles now wakes its owner - so a
    # peer's agent can start (and finish) a run at any moment during this one.
    # An exact total is therefore unstable in both directions. What this test
    # actually asserts is its own effects, checked precisely below: the
    # synthetic run is cancelled, its worker is killed, both agents survive, and
    # the job count for its agent reaches zero.
    assert {:ok, result} = Agents.stop_all_runs()
    assert result.stopped_runs >= 1
    assert result.stopped_jobs >= 1

    assert {:ok, %{status: "idle"}} = Agents.snapshot(running.id)
    assert Process.alive?(running_pid)
    assert Process.alive?(idle_pid)
    refute Process.alive?(worker)
    assert BackgroundJobs.count(idle.id) == 0

    # The returned summaries already carry the post-stop statuses and counts.
    summaries = Map.new(result.agents, &{&1.id, &1})
    assert summaries[running.id].status == "idle"
    assert summaries[idle.id].background_job_count == 0
  end

  @tag :tmp_dir
  test "stopping everything with nothing in flight reports zero work and keeps agents alive" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)

    # This agent contributed no work to the stop, and survived it. The
    # daemon-wide totals are not asserted: a peer agent woken by one of its own
    # background jobs may legitimately be running at this moment.
    assert {:ok, result} = Agents.stop_all_runs()
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)

    summaries = Map.new(result.agents, &{&1.id, &1})
    assert summaries[agent.id].status == "idle"
    assert summaries[agent.id].background_job_count == 0
  end

  @tag :tmp_dir
  test "subscribers learn about the stop without polling" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
    pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(pid, fn conv -> %{conv | task: sleeping_task()} end)

    :ok = Agents.subscribe(self())
    # subscribe/1 replies with the current roster; drain it before the stop.
    assert_receive {:conversation_event, %{event: "agents.updated"}}

    # See above: the totals are daemon-wide. This test is about the broadcast,
    # which is asserted on this agent's own row below.
    assert {:ok, %{stopped_runs: stopped}} = Agents.stop_all_runs()
    assert stopped >= 1

    assert_receive {:conversation_event, %{event: "agents.updated", agents: agents}}
    assert Enum.find(agents, &(&1.id == agent.id)).status == "idle"
  end

  @tag :tmp_dir
  test "stop-all snapshots do not block capacity" do
    {:ok, agent} = Agents.create()
    {:ok, snapshot} = Agents.snapshot(agent.id)
    parent = self()

    fake =
      spawn(fn ->
        serve_stop = fn serve_stop, released? ->
          receive do
            {:"$gen_call", from, :cancel} ->
              GenServer.reply(from, {:ok, snapshot})
              serve_stop.(serve_stop, released?)

            {:"$gen_call", from, :snapshot} when released? ->
              GenServer.reply(from, snapshot)
              serve_stop.(serve_stop, true)

            {:"$gen_call", from, :snapshot} ->
              send(parent, {:snapshot_waiting, self()})

              receive do
                :release -> GenServer.reply(from, snapshot)
              end

              serve_stop.(serve_stop, true)
          after
            2_000 -> :ok
          end
        end

        serve_stop.(serve_stop, false)
      end)

    old_pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], fake) end)

    try do
      request = Task.async(fn -> Agents.stop_all_runs() end)
      assert_receive {:snapshot_waiting, ^fake}, 2_000
      capacity = Task.async(fn -> Agents.capacity() end)
      assert %{limit: _, live: _} = Task.await(capacity, 1_000)
      send(fake, :release)
      assert {:ok, result} = Task.await(request, 5_000)
      assert is_list(result.agents)
    after
      send(fake, :release)
      :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], old_pid) end)
      Agents.delete(agent.id)
    end
  end

  # Runs inside the conversation process via :sys.replace_state, so the
  # conversation owns the task exactly as a real inference run would.
  defp sleeping_task, do: Task.async(fn -> Process.sleep(:infinity) end)
end
