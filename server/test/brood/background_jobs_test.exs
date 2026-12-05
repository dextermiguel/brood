defmodule Brood.Server.BackgroundJobsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Brood.Server.{AgentMetadata, AgentReaper, Agents, BackgroundJobs}

  @tag :tmp_dir
  test "owned monitored jobs complete, fail, and cancel while summaries stay authoritative", %{
    tmp_dir: tmp
  } do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    owner = self()

    {:ok, completing} =
      BackgroundJobs.start(agent.id, "complete", fn ->
        send(owner, {:worker, self()})

        receive do
          :finish -> :done
        end
      end)

    assert_receive {:worker, worker}, 5_000
    assert summary(agent.id).background_job_count == 1
    send(worker, :finish)

    assert await(fn -> job(agent.id, completing.id).status == "completed" end)
    assert job(agent.id, completing.id).result == ":done"
    assert summary(agent.id).background_job_count == 0

    capture_log(fn ->
      {:ok, failing} = BackgroundJobs.start(agent.id, "fail", fn -> raise "boom" end)
      assert await(fn -> job(agent.id, failing.id).status == "failed" end)
      assert job(agent.id, failing.id).error =~ "boom"
    end)

    {:ok, cancelling} =
      BackgroundJobs.start(agent.id, "cancel", fn -> Process.sleep(:infinity) end)

    assert summary(agent.id).background_job_count == 1
    assert :ok = BackgroundJobs.cancel(agent.id, cancelling.id)
    assert job(agent.id, cancelling.id).status == "cancelled"
    assert summary(agent.id).background_job_count == 0
  end

  @tag :tmp_dir
  test "jobs survive conversation replacement, block close and reaping, and deletion cancels", %{
    tmp_dir: tmp
  } do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    _ = Agents.context(agent.id)
    owner = self()

    {:ok, tracked} =
      BackgroundJobs.start(agent.id, "long job", fn ->
        send(owner, {:worker, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:worker, worker}, 5_000
    old_conversation = :sys.get_state(Agents).agents[agent.id]
    Process.exit(old_conversation, :kill)

    assert await(fn ->
             case Registry.lookup(Brood.Server.AgentRegistry, agent.id) do
               [{pid, _}] -> pid != old_conversation
               [] -> false
             end
           end)

    assert Process.alive?(worker)
    assert summary(agent.id).background_job_count == 1
    assert {:error, "agent has active background jobs"} = Agents.close(agent.id)

    stale = DateTime.utc_now() |> DateTime.add(-16, :minute) |> DateTime.to_iso8601()
    :ok = AgentMetadata.update(agent.id, %{last_received_at: stale})
    assert {:ok, reaped} = AgentReaper.sweep()
    refute agent.id in reaped

    assert :ok = Agents.delete(agent.id)
    refute Process.alive?(worker)
    assert job(agent.id, tracked.id).status == "cancelled"
    assert BackgroundJobs.count(agent.id) == 0
  end

  @tag :tmp_dir
  test "retirement cancels owned jobs and removes the agent", %{tmp_dir: tmp} do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    owner = self()

    {:ok, tracked} =
      BackgroundJobs.start(agent.id, "retire me", fn ->
        send(owner, {:worker, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:worker, worker}, 5_000
    assert :ok = Agents.retire(agent.id)
    assert await(fn -> not Enum.any?(Agents.list(), &(&1.id == agent.id)) end)
    refute Process.alive?(worker)
    assert job(agent.id, tracked.id).status == "cancelled"
  end

  @tag :tmp_dir
  test "the public API scopes list and cancellation to the calling agent", %{tmp_dir: tmp} do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    owner = self()

    id =
      Brood.background("public", fn ->
        send(owner, {:background_owner, Brood.whoami()})
        Process.sleep(:infinity)
      end)

    assert is_binary(id)
    assert_receive {:background_owner, owner_id}
    assert owner_id == agent.id
    assert [%{id: ^id, label: "public", status: "running"}] = Brood.background_jobs()
    assert :ok = Brood.cancel_background(id)
    assert [%{id: ^id, status: "cancelled"}] = Brood.background_jobs()
  end

  @tag :tmp_dir
  test "a registry crash cannot leave its monitored workers alive", %{tmp_dir: tmp} do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    owner = self()

    {:ok, _job} =
      BackgroundJobs.start(agent.id, "restart boundary", fn ->
        send(owner, {:worker, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:worker, worker}, 5_000
    registry = Process.whereis(BackgroundJobs)
    Process.exit(registry, :kill)

    assert await(fn ->
             replacement = Process.whereis(BackgroundJobs)
             is_pid(replacement) and replacement != registry
           end)

    assert await(fn -> not Process.alive?(worker) end)
    assert BackgroundJobs.count(agent.id) == 0
    assert summary(agent.id).background_job_count == 0

    # Agents must stay responsive through the registry restart: create used to
    # time out when summary/count exited the Agents GenServer mid-call.
    assert {:ok, _fresh} = Agents.create(project_root: tmp, work_root: tmp)
  end

  @tag :tmp_dir
  test "terminal observations are bounded in size and count", %{tmp_dir: tmp} do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)

    Enum.each(1..55, fn index ->
      assert {:ok, job} = BackgroundJobs.start(agent.id, "job #{index}", fn -> index end)
      assert {:ok, %{status: "completed"}} = BackgroundJobs.await(agent.id, job.id, 5_000)
    end)

    assert await(fn ->
             jobs = BackgroundJobs.list(agent.id)
             length(jobs) == 50 and Enum.all?(jobs, &(&1.status == "completed"))
           end)

    {:ok, large} =
      BackgroundJobs.start(agent.id, "large result", fn -> String.duplicate("x", 10_000) end)

    assert await(fn -> job(agent.id, large.id).status == "completed" end)

    # The observation stays bounded (head plus a short spill marker) while the
    # full result survives in the spill file instead of being lost.
    result = job(agent.id, large.id).result
    assert String.length(result) <= 4_500
    assert result =~ "output truncated at 4000 chars"
    [_, path] = Regex.run(~r/full output: (.+)\]/, result)
    assert File.read!(path) == String.duplicate("x", 10_000)
    assert length(BackgroundJobs.list(agent.id)) == 50
  end

  @tag :tmp_dir
  test "await synchronously blocks until completion or returns already-completed job", %{
    tmp_dir: tmp
  } do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    owner = self()

    {:ok, running} =
      BackgroundJobs.start(agent.id, "slow job", fn ->
        send(owner, :job_started)
        Process.sleep(100)
        "computed 42"
      end)

    assert_receive :job_started
    assert {:ok, completed} = BackgroundJobs.await(agent.id, running.id, 2000)
    assert completed.status == "completed"
    assert completed.result == "computed 42"

    # Awaiting an already completed job returns immediately
    assert {:ok, again} = BackgroundJobs.await(agent.id, running.id, 500)
    assert again.status == "completed"
    assert again.result == "computed 42"

    # Await times out if job takes longer than timeout
    {:ok, long} =
      BackgroundJobs.start(agent.id, "neverending", fn ->
        Process.sleep(2000)
      end)

    assert {:error, :timeout} = BackgroundJobs.await(agent.id, long.id, 50)
    assert :ok = BackgroundJobs.cancel(agent.id, long.id)
  end

  @tag :tmp_dir
  test "tail_output and append_output track streaming progress and final result", %{
    tmp_dir: tmp
  } do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)

    owner = self()

    {:ok, job} =
      BackgroundJobs.start(agent.id, "stepper", fn id ->
        BackgroundJobs.append_output(id, "line 1\n")
        BackgroundJobs.append_output(id, "line 2\nline 3\n")
        send(owner, {:output_ready, self()})

        receive do
          :finish -> "final line 4"
        end
      end)

    assert_receive {:output_ready, worker}, 5_000
    assert {:ok, tail} = BackgroundJobs.tail_output(agent.id, job.id, 2)
    assert tail == "line 2\nline 3"
    send(worker, :finish)

    assert {:ok, completed} = BackgroundJobs.await(agent.id, job.id, 1000)
    assert completed.status == "completed"
  end

  @tag :tmp_dir
  test "cancel terminates registered OS process group", %{tmp_dir: tmp} do
    use_state_dir(tmp)
    {:ok, agent} = Agents.create(project_root: tmp, work_root: tmp)
    marker = Path.join(tmp, "subproc.pid")

    {:ok, job} =
      BackgroundJobs.start(agent.id, "os job", fn id ->
        sh = System.find_executable("sh")

        port =
          Port.open({:spawn_executable, sh}, [
            :binary,
            :exit_status,
            args: ["-c", "echo $$ > '" <> marker <> "'; sleep 30"]
          ])

        case Port.info(port, :os_pid) do
          {:os_pid, os_pid} ->
            BackgroundJobs.register_os_pid(id, os_pid)

          _ ->
            :ok
        end

        receive do
          {^port, {:exit_status, _}} -> :done
        end
      end)

    assert await(fn -> File.exists?(marker) end)
    os_pid = String.trim(File.read!(marker)) |> String.to_integer()

    # Verify process is running
    assert {_, 0} = System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true)

    # Cancel the background job
    assert :ok = BackgroundJobs.cancel(agent.id, job.id)

    # Verify the OS process group was killed
    assert await(fn ->
             match?({_, 1}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true))
           end)
  end

  @tag :tmp_dir
  test "awaiting a background job inside a REPL eval does not deadlock WorktreeLock or block peers",
       %{tmp_dir: tmp} do
    use_state_dir(tmp)
    {:ok, agent_a} = Agents.create(project_root: tmp, work_root: tmp)
    {:ok, agent_b} = Agents.create(project_root: tmp, work_root: tmp)

    {:ok, repl_a} =
      Brood.Server.AgentRepl.start_link(agent_id: agent_a.id, permission_mode: "allow_all")

    {:ok, repl_b} =
      Brood.Server.AgentRepl.start_link(agent_id: agent_b.id, permission_mode: "allow_all")

    gate = Path.join(tmp, "release_job")

    # Agent A starts a background job and awaits it inside the same locked REPL
    # eval. Without suspending WorktreeLock during await, this deadlocks on
    # BackgroundJobs.run_attributed/2 trying to acquire WorktreeLock, and also
    # blocks peer Agent B on the same worktree.
    await_task =
      Task.async(fn ->
        Brood.Server.AgentRepl.eval(
          repl_a,
          """
          job_id = Brood.background("wait-for-gate", fn ->
            Stream.repeatedly(fn -> Process.sleep(20) end)
            |> Enum.find(fn _ -> File.exists?(#{inspect(gate)}) end)
            :job_finished
          end)
          {:ok, job} = Brood.await_job(job_id, 5_000)
          {job.status, job.result}
          """
        )
      end)

    assert await(fn -> BackgroundJobs.count(agent_a.id) == 1 end)

    # Peer Agent B on the same worktree must not block while Agent A awaits.
    assert {:ok, peer_output} = Brood.Server.AgentRepl.eval(repl_b, ":peer_unblocked")
    assert peer_output =~ ":peer_unblocked"

    # Let the background job finish; its run_attributed after-capture acquires
    # WorktreeLock and completes cleanly while Agent A is awaiting it.
    File.write!(gate, "go")
    assert {:ok, output} = Task.await(await_task, 5_000)
    assert output =~ ~s({"completed", ":job_finished"})
  end

  defp use_state_dir(tmp) do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)
  end

  defp summary(id), do: Enum.find(Agents.list(), &(&1.id == id))

  defp job(agent_id, id), do: Enum.find(BackgroundJobs.list(agent_id), &(&1.id == id))

  defp await(check, attempts \\ 100) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && await(check, attempts - 1)
    end
  end
end
