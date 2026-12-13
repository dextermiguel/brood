defmodule Brood.Server.AgentReplTest do
  use ExUnit.Case, async: true

  alias Brood.Server.AgentRepl

  defmodule MacroFixture do
    defmacro doubled(value), do: quote(do: unquote(value) * 2)
  end

  test "failed evaluations expose an editable retained script" do
    {:ok, repl} = AgentRepl.start_link([])
    source = "broken ="

    assert {:error, reason} = AgentRepl.eval(repl, source)
    [path] = Regex.run(~r/Failed REPL script saved to: (.+)$/, reason, capture: :all_but_first)
    assert File.read!(path) == source

    File.write!(path, "answer = 42")
    assert File.read!(path) == "answer = 42"
  end

  test "seeds every REPL with the absolute project root" do
    {:ok, repl} = AgentRepl.start_link([])
    expected = Path.expand("..", File.cwd!())

    assert {:ok, inspected} = AgentRepl.eval(repl, "project_root")
    assert inspected == inspect(expected)
    assert "project_root" in AgentRepl.binding_names(repl)
  end

  test "aliases, imports, and requires survive across evaluations" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, _} = AgentRepl.eval(repl, "alias String, as: SavedString")
    assert {:ok, ~S|"KEPT"|} = AgentRepl.eval(repl, ~S|SavedString.upcase("kept")|)

    assert {:ok, _} = AgentRepl.eval(repl, "import Enum, only: [map: 2]")
    assert {:ok, "[2, 4, 6]"} = AgentRepl.eval(repl, "map([1, 2, 3], &(&1 * 2))")

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               "alias Brood.Server.AgentReplTest.MacroFixture, as: SavedMacro; require SavedMacro"
             )

    assert {:ok, "8"} = AgentRepl.eval(repl, "SavedMacro.doubled(4)")
  end

  test "consecutive evaluations run against the live session and keep their bindings" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, "41"} = AgentRepl.eval(repl, "base = 41")
    assert {:ok, "42"} = AgentRepl.eval(repl, "next_value = base + 1")
    assert {:ok, "42"} = AgentRepl.eval(repl, "next_value")
  end

  test "agent_id/1 returns the id the REPL was started with" do
    {:ok, unnamed} = AgentRepl.start_link([])
    assert AgentRepl.agent_id(unnamed) == nil

    {:ok, named} = AgentRepl.start_link(agent_id: "repl-owner")
    assert AgentRepl.agent_id(named) == "repl-owner"
  end

  test "evaluations have no implicit deadline" do
    {:ok, repl} = AgentRepl.start_link([])

    task = Task.async(fn -> AgentRepl.eval(repl, "Process.sleep(250); :finished") end)

    assert {:ok, ":finished"} = Task.await(task, 1_000)
  end

  test "a hung eval is killed at the timeout and the REPL survives with bindings" do
    {:ok, repl} = AgentRepl.start_link(eval_timeout: 200)

    assert {:ok, "5"} = AgentRepl.eval(repl, "x = 5")

    assert {:error, reason} = AgentRepl.eval(repl, "Process.sleep(:infinity)")
    assert reason =~ "timed out"

    # The REPL is still responsive and the binding survived the kill.
    assert {:ok, "5"} = AgentRepl.eval(repl, "x")
  end

  test "output printed mid-eval streams through on_output before the eval finishes" do
    {:ok, repl} = AgentRepl.start_link([])
    parent = self()

    {:ok, _} =
      AgentRepl.eval(
        repl,
        ~s{IO.puts("early"); Process.sleep(600); IO.puts("late"); :done},
        fn chunk -> send(parent, {:output, chunk}) end
      )

    assert_received {:output, first}
    assert first =~ "early"
  end

  test "a timed-out eval reports the output captured before the kill" do
    {:ok, repl} = AgentRepl.start_link(eval_timeout: 400)

    assert {:error, reason} =
             AgentRepl.eval(repl, ~s{IO.puts("started work"); Process.sleep(:infinity)})

    assert reason =~ "timed out"
    assert reason =~ "started work"
  end

  test "an eval that exits reports an error instead of crashing the REPL" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, reason} = AgentRepl.eval(repl, "exit(:boom)")
    assert reason =~ ":boom"
    assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")
  end

  test "set_permission_mode from inside a running eval cannot deadlock" do
    {:ok, repl} =
      AgentRepl.start_link(
        permission_mode: "allow_all",
        request: fn _ -> {:error, :timeout} end
      )

    # The eval reaches back into its own (busy) REPL, as Brood.identify does
    # through Agents -> Conversation.reload_settings. A synchronous call here
    # deadlocks until timeout; the validated cast returns immediately.
    code =
      "Brood.Server.AgentRepl.set_permission_mode(" <>
        ":erlang.list_to_pid(~c\"#{:erlang.pid_to_list(repl)}\"), \"approve\")"

    assert {:ok, ":ok"} = AgentRepl.eval(repl, code)

    # The cast applied once the eval settled: the next review-worthy eval is denied.
    assert {:error, reason} = AgentRepl.eval(repl, ~S|File.write!("/tmp/x", "x")|)
    assert reason =~ "unavailable"

    # Invalid modes are rejected eagerly, before any cast is enqueued.
    assert {:error, :invalid_permission_mode} =
             AgentRepl.set_permission_mode(repl, "bogus")
  end

  describe "detached evals" do
    test "a timed-out eval with an agent id detaches into a background job" do
      agent_id = "repl-detach-#{System.unique_integer([:positive])}"

      {:ok, repl} =
        AgentRepl.start_link(
          agent_id: agent_id,
          eval_timeout: 200,
          permission_mode: "allow_all"
        )

      assert {:ok, "1"} = AgentRepl.eval(repl, "kept = 1")

      assert {:ok, notice} =
               AgentRepl.eval(
                 repl,
                 ~s{IO.puts("early"); Process.sleep(600); dropped = 2; :late_value}
               )

      assert notice =~ "detached to background job"

      [job] = Brood.Server.BackgroundJobs.list(agent_id)
      assert job.label =~ "detached eval"

      job = await_terminal_job(agent_id, job.id)
      assert job.status == "completed"
      assert job.result =~ "early"
      assert job.result =~ ":late_value"
      assert job.result =~ "discarded"

      # The REPL stayed usable, kept prior bindings, and dropped detached ones.
      assert {:ok, "1"} = AgentRepl.eval(repl, "kept")
      assert {:error, _} = AgentRepl.eval(repl, "dropped")
    end

    test "cancelling a detached eval job kills the still-running worker" do
      agent_id = "repl-detach-#{System.unique_integer([:positive])}"

      {:ok, repl} =
        AgentRepl.start_link(
          agent_id: agent_id,
          eval_timeout: 200,
          permission_mode: "allow_all"
        )

      assert {:ok, notice} = AgentRepl.eval(repl, "Process.sleep(:infinity)")
      assert notice =~ "detached to background job"

      [job] = Brood.Server.BackgroundJobs.list(agent_id)
      assert :ok = Brood.Server.BackgroundJobs.cancel(agent_id, job.id)

      job = await_terminal_job(agent_id, job.id)
      assert job.status == "cancelled"

      # The REPL keeps evaluating after the detached worker is gone.
      assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")
    end

    test "a failing detached eval records the error on the job" do
      agent_id = "repl-detach-#{System.unique_integer([:positive])}"

      {:ok, repl} =
        AgentRepl.start_link(
          agent_id: agent_id,
          eval_timeout: 200,
          permission_mode: "allow_all"
        )

      assert {:ok, notice} =
               AgentRepl.eval(repl, ~s{Process.sleep(600); raise "detached boom"})

      assert notice =~ "detached to background job"

      [job] = Brood.Server.BackgroundJobs.list(agent_id)
      job = await_terminal_job(agent_id, job.id)
      assert job.status == "completed"
      assert job.result =~ "detached eval failed"
      assert job.result =~ "detached boom"
    end
  end

  defp await_terminal_job(agent_id, job_id, attempts \\ 50) do
    [job] =
      Brood.Server.BackgroundJobs.list(agent_id)
      |> Enum.filter(&(&1.id == job_id))

    if job.status != "running" or attempts == 0 do
      job
    else
      Process.sleep(100)
      await_terminal_job(agent_id, job_id, attempts - 1)
    end
  end

  test "attachment fetches degrade to no attachments when the REPL is unreachable" do
    # A REPL busy past the call timeout and a dead REPL exit the same way. An
    # optional, almost-always-empty attachment read must never turn that exit
    # into a crash that fails a tool call whose eval already succeeded (and, on
    # claude_code, kills the linked run).
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}, 1_000

    assert AgentRepl.peek_attachments(dead) == []
    assert AgentRepl.take_attachments(dead) == []
  end

  test "pre-binds state_dir and templates_path in the REPL" do
    agent_id = "repl-state-dir-#{System.unique_integer([:positive])}"
    :ok = Brood.Server.AgentMetadata.create(agent_id)

    on_exit(fn ->
      File.rm_rf(Brood.Server.AgentMetadata.path(agent_id) |> Path.dirname())
    end)

    {:ok, repl} = AgentRepl.start_link(agent_id: agent_id)
    assert {:ok, output} = AgentRepl.eval(repl, "{state_dir, agent_id, templates_path}")
    assert output =~ Brood.Server.Paths.state_dir()
    assert output =~ agent_id
    assert output =~ Brood.Server.Template.root()
  end

  test "dying caller kills the in-flight eval worker and unblocks the next eval with bindings intact" do
    {:ok, repl} = AgentRepl.start_link([])
    assert {:ok, "42"} = AgentRepl.eval(repl, "kept = 42")

    test_pid = self()
    pid_literal = inspect(:erlang.pid_to_list(test_pid))

    code = """
    send(:erlang.list_to_pid(#{pid_literal}), {:worker_pid, self()})
    abandoned = 999
    Process.sleep(:infinity)
    """

    caller =
      spawn(fn ->
        AgentRepl.eval(repl, code)
      end)

    assert_receive {:worker_pid, worker_pid}, 2_000
    worker_mon = Process.monitor(worker_pid)

    Process.exit(caller, :kill)

    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, 1_000

    # Next call succeeds immediately with prior bindings intact and abandoned binding discarded.
    assert {:ok, "42"} = AgentRepl.eval(repl, "kept")
    assert {:error, _} = AgentRepl.eval(repl, "abandoned")
  end

  test "a queued caller that dies before its turn is skipped without running" do
    {:ok, repl} = AgentRepl.start_link([])
    test_pid = self()
    pid_literal = inspect(:erlang.pid_to_list(test_pid))

    first_code = """
    send(:erlang.list_to_pid(#{pid_literal}), {:first_started, self()})
    receive do: (:release -> :first_done)
    """

    first_task = Task.async(fn -> AgentRepl.eval(repl, first_code) end)
    assert_receive {:first_started, first_worker}, 2_000

    dead_caller =
      spawn(fn ->
        AgentRepl.eval(
          repl,
          "send(:erlang.list_to_pid(#{pid_literal}), :dead_caller_ran); :oops"
        )
      end)

    dead_mon = Process.monitor(dead_caller)
    wait_until(fn -> elem(Process.info(repl, :message_queue_len), 1) >= 1 end)

    Process.exit(dead_caller, :kill)
    assert_receive {:DOWN, ^dead_mon, :process, ^dead_caller, :killed}, 1_000

    send(first_worker, :release)
    assert {:ok, ":first_done"} = Task.await(first_task, 2_000)

    assert {:ok, ":next_ok"} = AgentRepl.eval(repl, ":next_ok")
    refute_receive :dead_caller_ran, 100
  end

  defp wait_until(pred, attempts \\ 100) do
    if pred.() do
      :ok
    else
      assert attempts > 0, "condition was not met in time"
      Process.sleep(5)
      wait_until(pred, attempts - 1)
    end
  end
end
