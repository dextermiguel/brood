defmodule Brood.LongRunningWorkTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, BackgroundJobs}

  setup %{tmp_dir: tmp} do
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_agent = Process.get(:brood_agent_id)
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      Process.put(:brood_agent_id, previous_agent)

      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)

    :ok
  end

  @tag :tmp_dir
  test "foreground command honors explicit timeout and runs inline to completion" do
    started = System.monotonic_time(:millisecond)
    {output, status} = Brood.sh("sleep 0.2; echo finished", timeout: 3_000)
    elapsed = System.monotonic_time(:millisecond) - started

    assert status == 0
    assert String.trim(output) == "finished"
    assert elapsed >= 180
  end

  @tag :tmp_dir
  test "foreground command exceeding timeout is killed cleanly with status 124" do
    marker = Path.join(System.tmp_dir!(), "brood-kill-#{System.unique_integer([:positive])}")

    {output, status} =
      Brood.sh("sleep 0.4 && echo done > #{marker}", timeout: 100)

    assert status == 124
    assert output =~ "timed out after 100ms"
    assert output =~ "background: true"

    Process.sleep(500)
    refute File.exists?(marker)
  end

  @tag :tmp_dir
  test "background: true immediately launches a background job without blocking" do
    agent = create_agent!()
    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    started = System.monotonic_time(:millisecond)
    {output, status} = Brood.sh("sleep 0.3; echo finished", background: true)
    elapsed = System.monotonic_time(:millisecond) - started

    assert status == 124
    assert output =~ "Started as background job"
    assert output =~ "immediately"
    assert elapsed < 200

    [_, job_id] = Regex.run(~r/background job ([^\s]+) immediately/, output)
    assert {:ok, job} = Brood.await_job(job_id, 3000)
    assert job.status == "completed"
    assert job.result =~ "finished"
    assert job.result =~ "exit status 0"
  end

  @tag :tmp_dir
  test "Brood.job_output and Brood.stop_job manage background jobs" do
    agent = create_agent!()
    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    {output, 124} = Brood.sh("echo step1; sleep 0.1; echo step2; sleep 2", background: true)
    [_, job_id] = Regex.run(~r/background job ([^\s]+) immediately/, output)

    Process.sleep(150)
    tail = Brood.job_output(job_id, 5)
    assert is_binary(tail)

    assert :ok = Brood.stop_job(job_id)
    assert {:ok, job} = Brood.await_job(job_id, 1000)
    assert job.status == "cancelled"
  end

  # Agents created by a test are torn down with it: the registry is daemon-wide,
  # so a leaked agent (and its still-running jobs) outlives the run.
  defp create_agent! do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    agent
  end

  defp settled_job(agent_id) do
    Enum.find(BackgroundJobs.list(agent_id), &(&1.status != "running"))
  end

  defp await(check, attempts \\ 200) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && await(check, attempts - 1)
    end
  end

  @tag :tmp_dir
  test "a command that finishes inside its budget is untouched by the guidance" do
    {output, status} = Brood.sh("echo fine", timeout: 30_000)

    assert status == 0
    assert String.trim(output) == "fine"
    refute output =~ "Brood.background"
  end

  @tag :tmp_dir
  test "background: true hands the command to a job without waiting out the budget" do
    Application.put_env(:brood_server, :sh_inline_timeout, 400)
    on_exit(fn -> Application.delete_env(:brood_server, :sh_inline_timeout) end)

    agent = create_agent!()
    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    started = System.monotonic_time(:millisecond)
    {output, status} = Brood.sh("sleep 0.6; echo finished", background: true)
    elapsed = System.monotonic_time(:millisecond) - started

    assert status == 124
    assert output =~ "Started as background job"
    assert output =~ "immediately"

    assert elapsed < 250,
           "background: true held the eval for #{elapsed}ms; it waited out the budget"

    assert await(fn -> settled_job(agent.id) end)
    job = settled_job(agent.id)
    assert job.status == "completed"
    assert job.result =~ "finished"
    assert job.result =~ "exit status 0"
  end

  @tag :tmp_dir
  test "Brood.sh inside a background job runs to completion instead of re-promoting" do
    Application.put_env(:brood_server, :sh_inline_timeout, 200)
    on_exit(fn -> Application.delete_env(:brood_server, :sh_inline_timeout) end)

    agent = create_agent!()
    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    job_id =
      Brood.background("suite", fn ->
        Brood.sh("sleep 0.5; echo done")
      end)

    assert is_binary(job_id)

    # Past the old inline budget the original job must still be the only
    # owner. Re-promotion used to spawn a second job and settle the first
    # with a 124 notice.
    assert await(fn ->
             jobs = BackgroundJobs.list(agent.id)
             length(jobs) == 1 and hd(jobs).status == "running"
           end)

    Process.sleep(250)
    jobs = BackgroundJobs.list(agent.id)
    assert Enum.map(jobs, & &1.id) == [job_id]
    assert hd(jobs).status == "running"

    assert await(fn -> settled_job(agent.id) end)
    job = settled_job(agent.id)
    assert job.id == job_id
    assert job.status == "completed"
    assert job.result =~ "done"
    refute job.result =~ "background job"
  end

  @tag :tmp_dir
  test "an explicit timeout inside a background job still hard-kills" do
    agent = create_agent!()
    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    marker = Path.join(System.tmp_dir!(), "brood-job-kill-#{System.unique_integer([:positive])}")

    _job_id =
      Brood.background("kill", fn ->
        Brood.sh("sleep 0.5 && echo done > #{marker}", timeout: 80)
      end)

    assert await(fn -> settled_job(agent.id) end)
    Process.sleep(500)
    refute File.exists?(marker)

    job = settled_job(agent.id)
    assert job.result =~ "124"
  end

  @tag :tmp_dir
  test "an agent can see a peer's in-flight work, scoped to its own project" do
    watcher = create_agent!()
    peer = create_agent!()
    stranger = create_agent!()

    root = "/tmp/shared-project-#{System.unique_integer([:positive])}"

    # project_root is deliberately not a whitelisted update_metadata key - it is
    # assigned when the agent is created - so scope is set through the metadata
    # store directly rather than the registry's guarded update path.
    :ok = AgentMetadata.update(watcher.id, %{project_root: root, name: "watcher"})
    :ok = AgentMetadata.update(peer.id, %{project_root: root, name: "peer"})

    :ok =
      AgentMetadata.update(stranger.id, %{
        project_root: "/tmp/other-project-#{System.unique_integer([:positive])}",
        name: "stranger"
      })

    {:ok, _} = BackgroundJobs.start(peer.id, "peer suite", fn -> Process.sleep(:infinity) end)

    {:ok, _} =
      BackgroundJobs.start(stranger.id, "stranger suite", fn -> Process.sleep(:infinity) end)

    Process.put(:brood_agent_id, watcher.id)

    swarm = Brood.background_jobs(:swarm)
    labels = Enum.map(swarm, & &1.label)

    # The peer's work is visible, which is the point: without it the watcher
    # cannot tell the suite is already running and starts a second one.
    assert "peer suite" in labels
    assert Enum.find(swarm, &(&1.label == "peer suite")).agent_name == "peer"

    # Another codebase's work is not this swarm's business.
    refute "stranger suite" in labels

    # The private view stays private.
    assert Brood.background_jobs(:mine) == []
    assert Brood.background_jobs(:mine) == Brood.background_jobs()
  end

  @tag :tmp_dir
  test "an agent's own jobs appear in the swarm view alongside its peers'" do
    owner = create_agent!()
    root = "/tmp/own-project-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(owner.id, %{project_root: root, name: "owner"})

    {:ok, _} = BackgroundJobs.start(owner.id, "own work", fn -> Process.sleep(:infinity) end)

    Process.put(:brood_agent_id, owner.id)

    swarm = Brood.background_jobs(:swarm)
    assert Enum.map(swarm, & &1.label) == ["own work"]
    assert hd(swarm).agent_name == "owner"
    assert hd(swarm).agent_id == owner.id
  end
end
