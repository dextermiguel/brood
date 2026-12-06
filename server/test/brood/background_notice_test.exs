defmodule Brood.Server.BackgroundNoticeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Brood.Server.{
    AgentMetadata,
    AgentRepl,
    Agents,
    BackgroundJobs,
    Conversation,
    ConversationStore
  }

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "a finished job reports itself to its owner instead of waiting to be polled" do
    agent = create_agent!()

    {:ok, job} = BackgroundJobs.start(agent.id, "suite run", fn -> "42 passed" end)
    assert await(fn -> settled?(agent.id, job.id) end)

    assert await(fn -> background_rows(agent.id) != [] end),
           "the owner was never told the job finished"

    [row] = background_rows(agent.id)

    # The label and the job's own output both ride along: the owner comes back
    # for the result, not merely for the fact that something ended.
    assert row.text =~ "suite run"
    assert row.text =~ "42 passed"
    assert row.text =~ "completed"
  end

  @tag :tmp_dir
  test "the notice is provider-visible, not a system row the model never sees" do
    agent = create_agent!()
    {:ok, job} = BackgroundJobs.start(agent.id, "visible", fn -> "payload" end)
    assert await(fn -> settled?(agent.id, job.id) end)
    assert await(fn -> background_rows(agent.id) != [] end)

    [row] = background_rows(agent.id)

    # A "system" role is filtered out of the replayed context, so a notice that
    # used one would wake the agent with a message it cannot read.
    assert row.role == "user"
    # kind is origin for the terminal. Role stays user for the provider; kind
    # is how the TUI knows not to paint a ❯ You bubble.
    assert row.kind == "background"
    # ...but it must still be unmistakably machine-generated, never mistaken for
    # something the user typed.
    assert String.starts_with?(row.text, "[background job]")
  end

  @tag :tmp_dir
  test "a failed job reports its error, and a cancelled one stays silent" do
    agent = create_agent!()

    {:ok, cancelled} =
      BackgroundJobs.start(agent.id, "abandoned", fn -> Process.sleep(:infinity) end)

    :ok = BackgroundJobs.cancel(agent.id, cancelled.id)

    # Cancellation was asked for, so waking the owner about it is noise - and
    # cancel_all/1 runs during stop-all-runs, where it would wake everyone.
    Process.sleep(BackgroundJobs.notice_ms() * 4)
    assert background_rows(agent.id) == []

    {{:ok, _failing}, _captured_log} =
      with_log(fn ->
        {:ok, job} = BackgroundJobs.start(agent.id, "broken", fn -> raise "kaboom" end)
        assert await(fn -> settled?(agent.id, job.id) end)
        {:ok, job}
      end)

    assert await(fn -> background_rows(agent.id) != [] end)

    [row] = background_rows(agent.id)
    assert row.text =~ "broken"
    assert row.text =~ "kaboom"
    refute row.text =~ "abandoned"
  end

  @tag :tmp_dir
  test "a job's notice carries a bounded preview, not its entire output" do
    agent = create_agent!()

    # A realistic long result: a test run or build log. The notice exists to say
    # work settled, so pasting the whole thing into the transcript spends the
    # scarce resource it is supposed to protect.
    log = Enum.map_join(1..400, "\n", fn index -> "line #{index} of build output" end)

    {:ok, job} = BackgroundJobs.start(agent.id, "long log", fn -> log end)
    assert await(fn -> settled?(agent.id, job.id) end)
    assert await(fn -> background_rows(agent.id) != [] end)

    [row] = background_rows(agent.id)

    assert row.text =~ "long log"
    # The head of the output is still there, so the notice remains informative.
    assert row.text =~ "line 1 of build output"
    # ...but the tail is not, and the reader is told where the rest lives.
    refute row.text =~ "line 400 of build output"
    assert row.text =~ "output truncated"

    assert String.length(row.text) < 1_000,
           "a single job's notice grew to #{String.length(row.text)} characters"
  end

  @tag :tmp_dir
  test "jobs settling together produce one wake-up, not one per job" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})

    jobs =
      for index <- 1..6 do
        {:ok, job} = BackgroundJobs.start(agent.id, "fanout #{index}", fn -> "ok #{index}" end)
        job
      end

    assert await(fn -> Enum.all?(jobs, &settled?(agent.id, &1.id)) end)
    assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == length(jobs) end)
    :sys.replace_state(pid, &%{&1 | compact_task: nil})
    send(pid, :resume_inbox)
    assert await(fn -> background_rows(agent.id) != [] end)

    Process.sleep(BackgroundJobs.notice_ms() * 4)
    rows = background_rows(agent.id)

    assert length(rows) == 1, "a burst of jobs woke the agent #{length(rows)} times"

    # Batching must not lose any job's outcome.
    [row] = rows
    for index <- 1..6, do: assert(row.text =~ "fanout #{index}")
  end

  @tag :tmp_dir
  test "an archived agent is never resurrected by its own job finishing" do
    agent = create_agent!()

    {:ok, job} =
      BackgroundJobs.start(agent.id, "outlives archival", fn ->
        Process.sleep(150)
        "late"
      end)

    {:ok, _} = Agents.update_metadata(agent.id, %{archived: true})

    assert await(fn -> settled?(agent.id, job.id) end)
    Process.sleep(BackgroundJobs.notice_ms() * 4)

    assert background_rows(agent.id) == []
    assert AgentMetadata.load(agent.id).archived
  end

  @tag :tmp_dir
  test "a notice for an agent whose state is gone never takes the registry down", %{tmp_dir: tmp} do
    agent = create_agent!()
    registry = Process.whereis(Agents)

    {:ok, job} =
      BackgroundJobs.start(agent.id, "outlives its agent", fn ->
        Process.sleep(120)
        "orphan result"
      end)

    # The job outlives the agent's own state, which is what happens when a job
    # finishes after its owner is deleted. Delivery must fail closed: Agents is
    # a single process the entire swarm calls into.
    File.rm_rf!(Path.join([tmp, "agents", agent.id]))

    assert await(fn -> settled?(agent.id, job.id) end)
    Process.sleep(BackgroundJobs.notice_ms() * 4)

    assert Process.alive?(registry)
    assert Process.whereis(Agents) == registry
    assert is_list(Agents.list())
  end

  @tag :tmp_dir
  test "a burst summarizes instead of dumping every job's output into context" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})

    jobs =
      for index <- 1..20 do
        {:ok, job} =
          BackgroundJobs.start(agent.id, "bulk #{index}", fn ->
            String.duplicate("x", 3_000)
          end)

        job
      end

    assert await(fn -> Enum.all?(jobs, &settled?(agent.id, &1.id)) end)
    assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == length(jobs) end)
    :sys.replace_state(pid, &%{&1 | compact_task: nil})
    send(pid, :resume_inbox)
    assert await(fn -> background_rows(agent.id) != [] end)
    Process.sleep(BackgroundJobs.notice_ms() * 4)

    [row] = background_rows(agent.id)

    # Every job is still accounted for by name...
    for index <- 1..20, do: assert(row.text =~ "bulk #{index}")
    # ...but 20 x 3KB of output is not pasted into the agent's context.
    assert byte_size(row.text) < 20 * 3_000
    assert row.text =~ "output omitted"
  end

  # A notice wakes its owner, which starts a real inference run. Left alone that
  # run outlives the test and shows up as a live agent in the shared registry,
  # so every agent these tests create is torn down with them.
  @tag :tmp_dir
  test "staggered completions batch after a busy turn and replay exactly once" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})

    for i <- 1..3 do
      job = completion("batch-#{i}")
      assert :ok = Agents.notify_background(agent.id, {:background_completions, [job]})
      assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == i end)
    end

    {:ok, replay} = ConversationStore.load_with_context(agent.id)
    assert Enum.all?(replay.inbox, &is_map(&1.completion))
    # Restart-normalized completion maps contain string keys.
    :sys.replace_state(pid, &%{&1 | compact_task: nil, daemon_inbox: replay.inbox})
    send(pid, :resume_inbox)
    assert await(fn -> length(background_rows(agent.id)) == 1 end)
    [row] = background_rows(agent.id)
    for i <- 1..3, do: assert(row.text =~ "batch-#{i}")
    assert ConversationStore.journaled_inbox(agent.id) == []
    assert {:ok, %{inbox: []}} = ConversationStore.load_with_context(agent.id)
  end

  @tag :tmp_dir
  test "await consumes an already queued notice without an empty wake" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})
    {:ok, job} = BackgroundJobs.start(agent.id, "awaited", fn -> "retained" end)
    assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == 1 end)
    assert {:ok, %{result: "retained"}} = BackgroundJobs.await(agent.id, job.id)
    assert ConversationStore.journaled_inbox(agent.id) == []
    assert {:ok, %{inbox: []}} = ConversationStore.load_with_context(agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: nil})
    send(pid, :resume_inbox)
    state = :sys.get_state(pid)
    assert state.task == nil
    assert state.messages == []
    assert state.daemon_inbox == []
    assert {:ok, "retained"} = BackgroundJobs.tail_output(agent.id, job.id)
  end

  @tag :tmp_dir
  test "timeout and running output reads do not consume completion" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})
    parent = self()

    {:ok, job} =
      BackgroundJobs.start(agent.id, "waiting", fn ->
        send(parent, {:worker, self()})

        receive do
          :finish -> "done"
        end
      end)

    assert_receive {:worker, worker}, 2_000

    assert {:error, :timeout} =
             BackgroundJobs.await(agent.id, job.id, 1)

    assert {:ok, _} = BackgroundJobs.tail_output(agent.id, job.id)
    send(worker, :finish)
    assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == 1 end)
    :sys.replace_state(pid, &%{&1 | compact_task: nil})
    send(pid, :resume_inbox)
    assert await(fn -> length(background_rows(agent.id)) == 1 end)
    assert hd(background_rows(agent.id)).text =~ job.id
    assert {:ok, "done"} = BackgroundJobs.tail_output(agent.id, job.id)
    assert MapSet.member?(ConversationStore.background_acknowledgements(agent.id), job.id)
  end

  @tag :tmp_dir
  test "user queue outranks structured completion batch" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})
    :ok = Agents.notify_background(agent.id, {:background_completions, [completion("priority")]})
    assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == 1 end)
    {:ok, _} = Conversation.enqueue("user", "user first", 0, pid)
    steer = %{id: "priority-steer", sender: "user", text: "steer next", hops: 0}
    :sys.replace_state(pid, &%{&1 | compact_task: nil, steer_queue: [steer]})
    send(pid, :resume_inbox)
    assert await(fn -> length(background_rows(agent.id)) == 1 end)
    {:ok, rows} = ConversationStore.load(agent.id)
    texts = Enum.filter(rows, &(&1[:role] == "user")) |> Enum.map(& &1.text)
    assert ["steer next", "user first", notice] = texts
    assert notice =~ "priority"
  end

  @tag :tmp_dir
  test "large completion lists remain globally bounded" do
    jobs = for i <- 1..1000, do: %{completion("#{i}") | label: String.duplicate("label", 100)}
    assert String.length(BackgroundJobs.notice_text(jobs)) <= 8_000
  end

  @tag :tmp_dir
  test "shell nonzero exit is failed while retaining output" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})
    {:ok, repl} = AgentRepl.start_link(agent_id: agent.id, permission_mode: "allow_all")

    assert {:ok, _} =
             AgentRepl.eval(repl, ~s{Brood.sh("printf failed-output; exit 7", background: true)})

    [job] = BackgroundJobs.list(agent.id)

    assert {:ok, %{status: "failed", exit_status: 7, result: output}} =
             BackgroundJobs.await(agent.id, job.id, 5_000)

    assert output =~ "failed-output"
    assert output =~ "exit status 7"
    assert {:ok, "failed-output"} = BackgroundJobs.tail_output(agent.id, job.id)
    GenServer.stop(repl)
  end

  @tag :tmp_dir
  test "settled output read suppresses queued notice and timeout shell is failed" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})
    {:ok, repl} = AgentRepl.start_link(agent_id: agent.id, permission_mode: "allow_all")

    assert {:ok, _} =
             AgentRepl.eval(
               repl,
               ~s{Brood.sh("printf before-timeout; sleep 5", background: true, timeout: 100)}
             )

    [job] = BackgroundJobs.list(agent.id)
    assert await(fn -> length(ConversationStore.journaled_inbox(agent.id)) == 1 end)

    assert %{status: "failed", exit_status: 124} =
             Enum.find(BackgroundJobs.list(agent.id), &(&1.id == job.id))

    assert {:ok, output} = BackgroundJobs.tail_output(agent.id, job.id)
    assert output =~ "before-timeout"
    assert Enum.find(BackgroundJobs.list(agent.id), &(&1.id == job.id)).result =~ "timed out"
    assert ConversationStore.journaled_inbox(agent.id) == []
    :sys.replace_state(pid, &%{&1 | compact_task: nil})
    send(pid, :resume_inbox)
    assert :sys.get_state(pid).task == nil
    assert background_rows(agent.id) == []
    GenServer.stop(repl)
  end

  @tag :tmp_dir
  test "successful await before flush consumes completion but late duplicate delivery stays suppressed" do
    agent = create_agent!()
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &%{&1 | compact_task: make_ref()})
    parent = self()

    {:ok, job} =
      BackgroundJobs.start(agent.id, "await first", fn ->
        send(parent, {:worker, self()})

        receive do
          :finish -> "kept"
        end
      end)

    assert_receive {:worker, worker}, 5_000
    waiter = Task.async(fn -> BackgroundJobs.await(agent.id, job.id, 5_000) end)
    send(worker, :finish)
    assert {:ok, %{result: "kept"}} = Task.await(waiter)
    # Model a flush cast already in flight when await acknowledges the result.
    :ok =
      Agents.notify_background(
        agent.id,
        {:background_completions, [%{completion(job.id) | result: "kept"}]}
      )

    Agents.snapshot(agent.id)
    assert ConversationStore.journaled_inbox(agent.id) == []
    :sys.replace_state(pid, &%{&1 | compact_task: nil})
    send(pid, :resume_inbox)
    assert :sys.get_state(pid).task == nil
    assert background_rows(agent.id) == []
  end

  defp completion(id), do: %{id: id, label: id, status: "completed", result: "done", error: nil}

  defp create_agent! do
    root = Path.join(System.fetch_env!("BROOD_STATE_DIR"), "worktree")
    File.mkdir_p!(root)
    {:ok, agent} = Agents.create(project_root: root, work_root: root)
    on_exit(fn -> Agents.delete(agent.id) end)
    :ok = Agents.notify_background(agent.id, {:background_completions, []})
    Agents.snapshot(agent.id)
    agent
  end

  defp settled?(agent_id, job_id) do
    case Enum.find(BackgroundJobs.list(agent_id), &(&1.id == job_id)) do
      %{status: status} -> status != "running"
      _ -> false
    end
  end

  # Read the durable transcript rather than the live process: the point of the
  # change is that the notice reaches the conversation, however the owner was
  # running at the time.
  defp background_rows(agent_id) do
    {:ok, messages} = ConversationStore.load(agent_id)
    Enum.filter(messages, &(&1[:text] && String.contains?(&1.text, "[background job]")))
  end

  defp await(check, attempts \\ 150) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(20) && await(check, attempts - 1)
    end
  end
end
