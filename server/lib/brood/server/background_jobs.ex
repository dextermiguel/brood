defmodule Brood.Server.BackgroundJobs do
  @moduledoc false
  use GenServer

  alias Brood.Server.{Agents, Paths, WorktreeLock, WorktreeStats}

  defmodule ShellResult do
    @moduledoc false
    defstruct [:output, :exit_status]
  end

  @name __MODULE__
  @task_supervisor Brood.Server.BackgroundJobs.TaskSupervisor
  @max_terminal_jobs_per_agent 50
  @max_observation_chars 4_000

  # Batching window for completion notices. Long enough to collapse a burst of
  # jobs settling together into one wake-up, short enough that a lone job's
  # result is not perceptibly delayed.
  @notice_ms 250

  def notice_ms,
    do: Application.get_env(:brood_server, :background_notice_ms, @notice_ms)

  def start_link(_options), do: GenServer.start_link(__MODULE__, %{}, name: @name)

  def start(agent_id, label, fun, options \\ [])

  def start(agent_id, label, fun, options)
      when is_binary(agent_id) and is_binary(label) and
             (is_function(fun, 0) or is_function(fun, 1)) and is_list(options) do
    call({:start, agent_id, label, fun}, {:error, "background jobs unavailable"})
  end

  def start(_agent_id, _label, _fun, _options), do: {:error, "invalid background job"}

  @doc """
  Waits synchronously for a background job to finish.
  Returns `{:ok, job}` or `{:error, reason}`.
  """
  def await(agent_id, job_id, timeout \\ 30_000)
      when is_binary(agent_id) and is_binary(job_id) and
             (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) do
    root = Paths.agent_project_root(agent_id)

    call_result =
      WorktreeLock.without_lock(root, fn ->
        GenServer.call(@name, {:await, agent_id, job_id}, timeout)
      end)

    case call_result do
      {:ok, job} = result ->
        acknowledge(agent_id, job.id)
        result

      error ->
        error
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _reason -> {:error, "background jobs unavailable"}
  end

  @doc """
  Returns recent output lines for a background job.
  """
  def tail_output(agent_id, job_id, lines \\ 50)
      when is_binary(agent_id) and is_binary(job_id) and is_integer(lines) and lines > 0 do
    case call({:tail_output, agent_id, job_id, lines}, {:error, "background jobs unavailable"}) do
      {:ok, output, status} ->
        if status != "running", do: acknowledge(agent_id, job_id)
        {:ok, output}

      error ->
        error
    end
  end

  @doc """
  Appends output data to a running background job buffer.
  """
  def append_output(job_id, data) when is_binary(job_id) and is_binary(data) do
    GenServer.cast(@name, {:append_output, job_id, data})
  end

  @doc """
  Associates an OS pid with a background job for clean process group termination.
  """
  def register_os_pid(job_id, os_pid) when is_binary(job_id) and is_integer(os_pid) do
    GenServer.cast(@name, {:register_os_pid, job_id, os_pid})
  end

  # list/count/cancel are called from Agents while it holds its own GenServer
  # lock (summaries, create, delete). A brief registry restart must never exit
  # those callers — that wedges Agents.create behind a 5s timeout cascade.
  def list(agent_id) when is_binary(agent_id), do: call({:list, agent_id}, [])
  def list(_agent_id), do: []

  def count(agent_id) when is_binary(agent_id), do: call({:count, agent_id}, 0)
  def count(_agent_id), do: 0

  # Every job in the daemon, each carrying its :agent_id. Long work is a swarm
  # fact, not a private one: without this an agent cannot see that a peer is
  # already running the suite, and re-runs it.
  def list_all, do: call(:list_all, [])

  defp acknowledge(agent_id, job_id) do
    :ok = Brood.Server.ConversationStore.acknowledge_background(agent_id, job_id)
    GenServer.cast(@name, {:acknowledge, agent_id, job_id})
    :ok
  end

  def cancel(agent_id, job_id) when is_binary(agent_id) and is_binary(job_id),
    do: call({:cancel, agent_id, job_id}, {:error, "background jobs unavailable"})

  def cancel(_agent_id, _job_id), do: {:error, "invalid background job"}

  def cancel_all(agent_id) when is_binary(agent_id),
    do: call({:cancel_all, agent_id}, :ok)

  def cancel_all(_agent_id), do: :ok

  defp call(request, on_down) do
    GenServer.call(@name, request)
  catch
    :exit, _reason -> on_down
  end

  @impl true
  def init(_) do
    # Agents may survive a subtree restart. Tell it to replace any stale count
    # with the new registry's authoritative zero without making startup depend
    # on Agents being available yet.
    notify_agents()
    {:ok, %{jobs: %{}, refs: %{}, notices: %{}, notice_timers: %{}, waiters: %{}}}
  end

  @impl true
  def handle_call({:start, agent_id, label, fun}, _from, state) do
    label = label |> String.trim() |> String.slice(0, 200)

    if label == "" do
      {:reply, {:error, "background job label is required"}, state}
    else
      id = next_id(state.jobs)
      now = timestamp()

      task =
        Task.Supervisor.async_nolink(@task_supervisor, fn ->
          Process.put(:brood_agent_id, agent_id)
          Process.put(:brood_background_job, true)
          Process.put(:brood_job_id, id)

          run_attributed(agent_id, fn ->
            if is_function(fun, 1), do: fun.(id), else: fun.()
          end)
        end)

      job = %{
        id: id,
        agent_id: agent_id,
        label: label,
        status: "running",
        started_at: now,
        updated_at: now,
        finished_at: nil,
        result: nil,
        error: nil,
        task: task,
        output_buffer: "",
        os_pid: nil
      }

      # Update, never rebuild: a literal here silently drops every state key
      # this handler does not name, which is how the completion-notice
      # accumulator vanished the first time a job was started.
      state = %{
        state
        | jobs: Map.put(state.jobs, id, job),
          refs: Map.put(state.refs, task.ref, id)
      }

      notify_agents()
      {:reply, {:ok, public_job(job)}, state}
    end
  end

  def handle_call({:list, agent_id}, _from, state) do
    jobs =
      state.jobs
      |> Map.values()
      |> Enum.filter(&(&1.agent_id == agent_id))
      |> Enum.sort_by(& &1.started_at)
      |> Enum.map(&public_job/1)

    {:reply, jobs, state}
  end

  def handle_call(:list_all, _from, state) do
    jobs =
      state.jobs
      |> Map.values()
      |> Enum.sort_by(& &1.started_at)
      |> Enum.map(&public_job/1)

    {:reply, jobs, state}
  end

  def handle_call({:count, agent_id}, _from, state) do
    {:reply, active_count(state, agent_id), state}
  end

  def handle_call({:cancel, agent_id, job_id}, _from, state) do
    case state.jobs[job_id] do
      %{agent_id: ^agent_id, status: "running"} = job ->
        state = cancel_job(state, job)
        notify_agents()
        {:reply, :ok, state}

      %{agent_id: ^agent_id} ->
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, "unknown background job"}, state}
    end
  end

  def handle_call({:cancel_all, agent_id}, _from, state) do
    jobs =
      state.jobs
      |> Map.values()
      |> Enum.filter(&(&1.agent_id == agent_id and &1.status == "running"))

    state = Enum.reduce(jobs, state, &cancel_job(&2, &1))
    if jobs != [], do: notify_agents()
    {:reply, :ok, state}
  end

  def handle_call({:await, agent_id, job_id}, from, state) do
    case state.jobs[job_id] do
      nil ->
        {:reply, {:error, "unknown background job"}, state}

      %{agent_id: ^agent_id, status: status} = job when status != "running" ->
        {:reply, {:ok, public_job(job)}, state}

      %{agent_id: ^agent_id, status: "running"} ->
        {pid, _tag} = from
        monitor_ref = Process.monitor(pid)
        waiters = Map.get(state.waiters, job_id, [])
        state = put_in(state.waiters[job_id], [{from, monitor_ref} | waiters])
        {:noreply, state}

      _ ->
        {:reply, {:error, "unauthorized background job"}, state}
    end
  end

  def handle_call({:tail_output, agent_id, job_id, lines}, _from, state) do
    case state.jobs[job_id] do
      nil ->
        {:reply, {:error, "unknown background job"}, state}

      %{agent_id: ^agent_id} = job ->
        text =
          cond do
            is_binary(job[:output_buffer]) and job[:output_buffer] != "" ->
              job[:output_buffer]

            is_binary(job[:result]) and job[:result] != "" ->
              job[:result]

            is_binary(job[:error]) and job[:error] != "" ->
              job[:error]

            true ->
              ""
          end

        tail =
          text
          |> String.trim_trailing("
")
          |> String.split("
")
          |> Enum.take(-lines)
          |> Enum.join("
")

        {:reply, {:ok, tail, job.status}, state}

      _ ->
        {:reply, {:error, "unauthorized background job"}, state}
    end
  end

  @impl true
  def handle_cast({:append_output, job_id, data}, state) do
    case state.jobs[job_id] do
      nil ->
        {:noreply, state}

      job ->
        current = Map.get(job, :output_buffer, "")
        new_buffer = retain_buffer(current, data, 1_000_000)
        job = Map.put(job, :output_buffer, new_buffer)
        {:noreply, %{state | jobs: Map.put(state.jobs, job_id, job)}}
    end
  end

  def handle_cast({:register_os_pid, job_id, os_pid}, state) do
    case state.jobs[job_id] do
      nil ->
        {:noreply, state}

      job ->
        job = Map.put(job, :os_pid, os_pid)
        {:noreply, %{state | jobs: Map.put(state.jobs, job_id, job)}}
    end
  end

  def handle_cast({:acknowledge, agent_id, job_id}, state) do
    notices =
      Map.update(Map.get(state, :notices, %{}), agent_id, [], fn jobs ->
        Enum.reject(jobs, &(&1.id == job_id))
      end)

    {:noreply, Map.put(state, :notices, notices)}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case state.refs[ref] do
      nil ->
        {:noreply, state}

      id ->
        Process.demonitor(ref, [:flush])
        job = state.jobs[id]

        {status, changes} =
          case result do
            %ShellResult{output: output, exit_status: code} ->
              {if(code == 0, do: "completed", else: "failed"),
               %{result: bounded_result(output, job.agent_id), exit_status: code}}

            result ->
              {"completed", %{result: bounded_result(result, job.agent_id)}}
          end

        state = finish(state, job, status, changes)
        notify_agents()
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case state.refs[ref] do
      nil ->
        state = drop_waiter_by_monitor_ref(state, ref)
        {:noreply, state}

      id ->
        job = state.jobs[id]
        state = finish(state, job, "failed", %{error: bounded_result(reason, job.agent_id)})
        notify_agents()
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:flush_notices, agent_id}, state) do
    {jobs, notices} = state |> Map.get(:notices, %{}) |> Map.pop(agent_id, [])

    state =
      state
      |> Map.put(:notices, notices)
      |> Map.put(:notice_timers, state |> Map.get(:notice_timers, %{}) |> Map.delete(agent_id))

    if jobs != [],
      do:
        Agents.notify_background(
          agent_id,
          {:background_completions,
           Enum.map(jobs, &Map.take(&1, [:id, :label, :status, :result, :error]))}
        )

    {:noreply, state}
  end

  defp kill_process_group(os_pid) when is_integer(os_pid) and os_pid > 0 do
    case System.cmd("kill", ["-9", "-#{os_pid}"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      _ -> System.cmd("kill", ["-9", "#{os_pid}"], stderr_to_stdout: true)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp kill_process_group(_), do: :ok

  defp retain_buffer(current, data, max_bytes) do
    combined = (current || "") <> (data || "")

    if byte_size(combined) > max_bytes do
      binary_part(combined, byte_size(combined) - max_bytes, max_bytes)
    else
      combined
    end
  end

  defp drop_waiter_by_monitor_ref(state, ref) do
    waiters =
      Map.new(state.waiters, fn {job_id, list} ->
        {job_id, Enum.reject(list, fn {_from, mref} -> mref == ref end)}
      end)

    %{state | waiters: waiters}
  end

  defp reply_waiters(state, job) do
    {waiters, remaining} = Map.pop(state.waiters, job.id, [])

    Enum.each(waiters, fn {from, monitor_ref} ->
      Process.demonitor(monitor_ref, [:flush])
      GenServer.reply(from, {:ok, public_job(job)})
    end)

    %{state | waiters: remaining}
  end

  defp cancel_job(state, job) do
    kill_process_group(job[:os_pid])

    # shutdown/2 consumes the task reply or DOWN when present. Removing the ref
    # first also makes a late mailbox message harmless in the cancellation race.
    state = %{state | refs: Map.delete(state.refs, job.task.ref)}
    _ = Task.shutdown(job.task, :brutal_kill)
    finish(state, job, "cancelled", %{})
  end

  defp finish(state, job, status, changes) do
    now = timestamp()
    task_ref = if job.task, do: job.task.ref

    job =
      job
      |> Map.merge(changes)
      |> Map.merge(%{status: status, updated_at: now, finished_at: now, task: nil})

    state = %{
      state
      | jobs: Map.put(state.jobs, job.id, job),
        refs: if(task_ref, do: Map.delete(state.refs, task_ref), else: state.refs)
    }

    state = reply_waiters(state, job)

    state
    |> note_completion(job, status)
    |> prune_terminal_jobs(job.agent_id)
  end

  # Polling existed because a finished job told nobody: the owner could only
  # discover the result by asking, and the only way to wait was to sleep inside
  # an eval, which held the worktree lock for the whole sleep. A finished job
  # now reports itself, so waiting is ending the turn.
  #
  # Cancellation is deliberately silent: the agent or the user asked for it, and
  # `cancel_all/1` fires during stop-all-runs, where waking every owner is the
  # opposite of what was asked.
  defp note_completion(state, _job, "cancelled"), do: state

  defp note_completion(state, job, _status) do
    # Map.get, not state.field: a hot reload hands this function a state map
    # built by the previous version of init/1, which has neither key.
    notices = Map.get(state, :notices, %{})
    timers = Map.get(state, :notice_timers, %{})

    state
    |> Map.put(:notices, Map.update(notices, job.agent_id, [job], &(&1 ++ [job])))
    |> Map.put(:notice_timers, arm_notice_timer(timers, job.agent_id))
  end

  # A batch of jobs finishing together is one wake-up, not one per job. The
  # window also collapses the common `Task.async_stream`-style fan-out, where a
  # dozen jobs settle within milliseconds of each other.
  defp arm_notice_timer(timers, agent_id) do
    if Map.has_key?(timers, agent_id) do
      timers
    else
      Map.put(
        timers,
        agent_id,
        Process.send_after(self(), {:flush_notices, agent_id}, notice_ms())
      )
    end
  end

  # A burst is summarized rather than dumped: 56 jobs each carrying up to
  # @max_observation_chars of output is a quarter-megabyte message, and the
  # agent's context is the scarce resource the whole notice exists to protect.
  # Every job is still named; only the detailed outputs are bounded.
  @max_detailed_jobs 8

  # A notice announces that work settled; it is not a delivery channel for the
  # work's output. Bounding the job count alone still pasted whole test runs and
  # build logs into the transcript, because a job's result is an arbitrary
  # string. Each job therefore contributes a short preview and nothing more -
  # the full result stays available through Brood.background_jobs/0.
  @max_notice_output_lines 2
  @max_notice_output_chars 200

  def notice_text(jobs) do
    jobs =
      Enum.map(jobs, fn job ->
        Map.new([:id, :label, :status, :result, :error], fn key ->
          {key, Map.get(job, key, Map.get(job, Atom.to_string(key)))}
        end)
      end)

    header =
      case jobs do
        [_one] -> "A background job finished."
        many -> "#{length(many)} background jobs finished."
      end

    {detailed, listed} = Enum.split(jobs, @max_detailed_jobs)

    body = Enum.map_join(detailed, "\n\n", &detailed_line/1)

    tail =
      case listed do
        [] ->
          ""

        rest ->
          "\n\n" <>
            "#{length(rest)} more, output omitted (read them with Brood.background_jobs/0): " <>
            Enum.map_join(rest, ", ", &"#{&1.label} (#{&1.status})")
      end

    notice = header <> "\n\n" <> body <> tail

    if String.length(notice) > 8_000,
      do:
        String.slice(notice, 0, 7_900) <>
          "\n… (notice truncated; use Brood.background_jobs/0 for results)",
      else: notice
  end

  defp detailed_line(job) do
    outcome = job.result || job.error || ""
    line = "- #{job.label} (#{job.status}, job #{job.id})"

    case preview(outcome) do
      "" -> line
      shown -> line <> "\n" <> shown
    end
  end

  # First lines, hard-capped, with an explicit pointer when anything was cut so
  # the reader knows the notice is a summary rather than the whole result.
  defp preview(outcome) do
    trimmed = String.trim(outcome)

    if trimmed == "" do
      ""
    else
      lines = String.split(trimmed, "\n")
      kept = Enum.take(lines, @max_notice_output_lines)
      shown = Enum.join(kept, "\n")
      clipped = String.slice(shown, 0, @max_notice_output_chars)

      if clipped == trimmed do
        clipped
      else
        clipped <> "… (output truncated; read it with Brood.background_jobs/0)"
      end
    end
  end

  defp prune_terminal_jobs(state, agent_id) do
    stale_ids =
      state.jobs
      |> Map.values()
      |> Enum.filter(&(&1.agent_id == agent_id and &1.status != "running"))
      |> Enum.sort_by(& &1.finished_at, :desc)
      |> Enum.drop(@max_terminal_jobs_per_agent)
      |> Enum.map(& &1.id)

    %{state | jobs: Map.drop(state.jobs, stale_ids)}
  end

  # Job outcomes must never be silently lost to the observation cap: a
  # backgrounded test run's output is exactly what the owner comes back for.
  # Binary results spill raw text; other terms spill their rendered form.
  defp bounded_result(term, agent_id) do
    rendered =
      if is_binary(term),
        do: term,
        else: inspect(term, pretty: true, limit: 10_000, printable_limit: 1_000_000, width: 100)

    Brood.Server.Spill.bound(rendered, agent_id, "job", @max_observation_chars)
  end

  defp active_count(state, agent_id) do
    Enum.count(state.jobs, fn {_id, job} ->
      job.agent_id == agent_id and job.status == "running"
    end)
  end

  defp public_job(job), do: Map.drop(job, [:task, :output_buffer])

  # Snapshot around the job without holding the worktree lock for its
  # duration: jobs exist so they do not starve peers (and detached evals
  # wait here after force-releasing). The after-capture and the record share
  # one lock so they observe the same tree.
  defp run_attributed(agent_id, fun) do
    root = Paths.agent_project_root(agent_id)
    eval_id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    before = WorktreeLock.with_lock(root, fn -> WorktreeStats.capture(root) end)

    try do
      fun.()
    after
      WorktreeLock.with_lock(root, fn ->
        stats = WorktreeStats.changes(before, WorktreeStats.capture(root))
        WorktreeStats.attribute_changes(root, stats, eval_id)
      end)
    end
  end

  defp notify_agents, do: GenServer.cast(Agents, :background_jobs_changed)

  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp next_id(jobs) do
    Stream.repeatedly(fn ->
      :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    end)
    |> Enum.find(&(not Map.has_key?(jobs, &1)))
  end
end
