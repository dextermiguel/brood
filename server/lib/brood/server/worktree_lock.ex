defmodule Brood.Server.WorktreeLock do
  @moduledoc """
  Per-project-root serialization of eval capture windows.

  Concurrent agents share one worktree, so a diff computed from global
  before/after snapshots picks up whatever siblings wrote in between. Wrapping
  capture -> eval -> capture in a per-root lock makes each window atomic: every
  agent's diff contains exactly the changes its own eval made.

  Also owns the `:brood_eval_stats` stash: the locked eval worker deposits the
  stats it computed, keyed by agent id, and the provider that issued the
  eval takes them when building the tool.completed event.

  Degrades open: when the lock process is not running, `with_lock/2` simply
  runs the function, preserving the old unserialized behavior rather than
  failing evals.
  """

  use GenServer

  require Logger

  @name __MODULE__
  @stash :brood_eval_stats
  @project_files_cache :brood_project_files_cache

  # The lock is process-global per root and is held across a whole eval, so a
  # wedged eval used to stall every other agent on the same worktree with no
  # symptom beyond "everything hangs". After @watchdog_ms a watchdog logs the
  # current holder and its stacktrace. Acquire retries a bounded number of
  # times with @acquire_timeout per attempt, then degrades open (logs the
  # holder with its stacktrace and runs unlocked) so one stuck holder can
  # never deadlock peer agents indefinitely.
  @watchdog_ms :timer.seconds(3)
  @acquire_timeout :timer.seconds(2)
  @acquire_attempts 3
  @retry_sleep_ms 100

  def watchdog_ms,
    do: Application.get_env(:brood_server, :worktree_lock_watchdog_ms, @watchdog_ms)

  def acquire_timeout,
    do: Application.get_env(:brood_server, :worktree_lock_acquire_timeout, @acquire_timeout)

  def acquire_attempts do
    case Application.get_env(:brood_server, :worktree_lock_acquire_attempts, @acquire_attempts) do
      n when is_integer(n) and n > 0 -> n
      _ -> @acquire_attempts
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, @name))
  end

  @doc "Run `fun` while holding the exclusive lock for `root`."
  def with_lock(root, fun, server \\ @name) when is_function(fun, 0) do
    case GenServer.whereis(server) do
      nil ->
        fun.()

      _pid ->
        case acquire(server, root) do
          :ok ->
            try do
              fun.()
            after
              GenServer.cast(server, {:release, root, self()})
            end

          :degraded ->
            fun.()
        end
    end
  end

  @doc """
  Run `fun` without holding the lock for `root`.

  If the calling process currently holds `root`, its lock is temporarily
  released (handing it to any queued waiters) while `fun` runs, then
  re-acquired with the same reentrancy count before returning. If the calling
  process does not hold `root` (or the lock server is not running), `fun` runs
  directly.

  Used around blocking external/non-worktree waits (such as `BackgroundJobs.await/3`,
  MCP tool calls, `Brood.ask/2`, and out-of-root `Brood.sh/2`) so a locked eval
  cannot deadlock against a background job or starve peer agents on the same
  worktree while waiting.
  """
  def without_lock(root, fun, server \\ @name) when is_function(fun, 0) do
    case GenServer.whereis(server) do
      nil ->
        fun.()

      _pid ->
        case suspend(server, root) do
          :not_held ->
            fun.()

          {:suspended, count} ->
            try do
              fun.()
            after
              if GenServer.whereis(server) do
                _ = acquire(server, root, count)
              end
            end
        end
    end
  end

  @doc "Current holder of `root`, with how long it has held the lock."
  def holder(root, server \\ @name) do
    case GenServer.whereis(server) do
      nil -> nil
      _pid -> GenServer.call(server, {:holder, root})
    end
  end

  defp suspend(server, root) do
    GenServer.call(server, {:suspend, root})
  catch
    :exit, {:noproc, _} -> :not_held
  end

  defp acquire(server, root, count \\ 1) do
    attempts = acquire_attempts()
    watchdog = start_watchdog(server, root, self())

    try do
      do_acquire(server, root, count, attempts, attempts)
    after
      Process.exit(watchdog, :kill)
    end
  end

  defp do_acquire(server, root, count, remaining, total) when remaining > 0 do
    case call_acquire(server, root, count, acquire_timeout()) do
      :ok ->
        :ok

      {:error, :timeout} when remaining > 1 ->
        Process.sleep(@retry_sleep_ms)
        do_acquire(server, root, count, remaining - 1, total)

      {:error, :timeout} ->
        log_degraded(server, root, total)
        :degraded

      {:error, :noproc} ->
        :degraded
    end
  end

  defp call_acquire(server, root, count, timeout) do
    req_id = make_ref()

    try do
      GenServer.call(server, {:acquire, root, count, req_id}, timeout)
    catch
      :exit, {:timeout, _} ->
        # The request may have been granted in the race window; cancel drops
        # it from the queue or releases it so the lock is never left orphaned.
        GenServer.cast(server, {:cancel, root, self(), req_id})
        {:error, :timeout}

      :exit, {:noproc, _} ->
        {:error, :noproc}
    end
  end

  defp log_degraded(server, root, attempts) do
    :telemetry.execute(
      [:brood, :worktree_lock, :degraded],
      %{held_ms: held_ms(server, root, 0), attempts: attempts},
      %{root: root, waiter: inspect(self())}
    )

    Logger.warning(
      "worktree lock for #{inspect(root)} timed out after #{attempts} attempts; " <>
        "#{inspect(self())} is degrading open (running unlocked). #{describe_holder(server, root)}"
    )
  end

  defp start_watchdog(server, root, waiter) do
    delay = watchdog_ms()

    spawn(fn ->
      ref = Process.monitor(waiter)

      receive do
        {:DOWN, ^ref, :process, ^waiter, _reason} ->
          :ok
      after
        delay ->
          # The warning names one incident; the telemetry event makes contention
          # countable, with how long the current holder has already had the lock.
          :telemetry.execute(
            [:brood, :worktree_lock, :contended],
            %{held_ms: held_ms(server, root, delay)},
            %{root: root, waiter: inspect(waiter)}
          )

          Logger.warning(
            "worktree lock for #{inspect(root)} still held after #{delay}ms; " <>
              "#{inspect(waiter)} is waiting. #{describe_holder(server, root)}"
          )
      end
    end)
  end

  defp held_ms(server, root, fallback) do
    case holder(root, server) do
      %{held_ms: held} -> held
      _ -> fallback
    end
  catch
    :exit, _ -> fallback
  end

  defp describe_holder(server, root) do
    case holder(root, server) do
      %{holder: pid, held_ms: held} ->
        stack =
          case Process.info(pid, :current_stacktrace) do
            {:current_stacktrace, trace} -> Exception.format_stacktrace(trace)
            _ -> "(holder is gone)"
          end

        "holder=#{inspect(pid)} held_ms=#{held}\n#{stack}"

      _ ->
        "holder=none"
    end
  catch
    :exit, _ -> "holder=unknown (lock server unresponsive)"
  end

  @doc """
  Releases `root` on behalf of `worker` regardless of its reentrancy count.

  A detached eval has already discarded its bindings and abandoned its
  stats window, so it has no business holding the lock while it runs on:
  keeping it wedged every other agent on the worktree. The worker's eventual
  `release` cast is then a harmless no-op, since `release/3` falls through for
  a process that no longer holds the lock.
  """
  def force_release(root, worker, server \\ @name) when is_pid(worker) do
    case GenServer.whereis(server) do
      nil -> :ok
      _pid -> GenServer.call(server, {:force_release, root, worker})
    end
  catch
    :exit, _ -> :ok
  end

  @doc "Deposit eval stats for the agent that ran the eval."
  def put_stats(agent_id, stats) when is_binary(agent_id) and is_map(stats) do
    :ets.insert(@stash, {agent_id, stats})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def put_stats(_agent_id, _stats), do: :ok

  @doc "Take (and clear) the stats stashed by the last eval for `agent_id`."
  def take_stats(agent_id) when is_binary(agent_id) do
    case :ets.take(@stash, agent_id) do
      [{^agent_id, stats}] -> stats
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def take_stats(_agent_id), do: nil

  @impl true
  def init(:ok) do
    # Secondary instances (tests) share the stash owned by the first.
    if :ets.whereis(@stash) == :undefined do
      :ets.new(@stash, [:named_table, :public, :set, write_concurrency: true])
    end

    if :ets.whereis(@project_files_cache) == :undefined do
      :ets.new(@project_files_cache, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    {:ok, %{locks: %{}}}
  end

  @impl true
  def handle_call({:acquire, root}, from, state) do
    handle_call({:acquire, root, 1, nil}, from, state)
  end

  def handle_call({:acquire, root, count}, from, state) do
    handle_call({:acquire, root, count, nil}, from, state)
  end

  def handle_call({:acquire, root, count, req_id}, {pid, _tag} = from, state) do
    case state.locks[root] do
      nil ->
        {:reply, :ok, grant(state, root, pid, :queue.new(), count, req_id)}

      %{holder: ^pid} = lock ->
        # Reentrant for the same process so a nested eval path cannot deadlock.
        {:reply, :ok, put_lock(state, root, %{lock | count: lock.count + count})}

      lock ->
        {:noreply,
         put_lock(state, root, %{lock | queue: :queue.in({from, pid, count, req_id}, lock.queue)})}
    end
  end

  def handle_call({:suspend, root}, {pid, _tag}, state) do
    case state.locks[root] do
      %{holder: ^pid, count: count} = lock ->
        Process.demonitor(lock.monitor, [:flush])
        {:reply, {:suspended, count}, pass_on(state, root)}

      _ ->
        {:reply, :not_held, state}
    end
  end

  def handle_call({:force_release, root, worker}, _from, state) do
    case state.locks[root] do
      %{holder: ^worker} = lock ->
        Process.demonitor(lock.monitor, [:flush])
        {:reply, :ok, pass_on(state, root)}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:holder, root}, _from, state) do
    reply =
      case state.locks[root] do
        %{holder: pid, since: since} ->
          %{holder: pid, held_ms: System.monotonic_time(:millisecond) - since}

        _ ->
          nil
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:release, root, pid}, state) do
    {:noreply, release(state, root, pid)}
  end

  # A waiter that timed out withdraws: drop it from the queue, or release the
  # lock outright if it was granted in the race window. Without this the lock
  # would be handed to a process that has already moved on and never releases.
  def handle_cast({:cancel, root, pid}, state) do
    cancel_waiter(state, root, pid, :any)
  end

  def handle_cast({:cancel, root, pid, req_id}, state) do
    cancel_waiter(state, root, pid, req_id)
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # A crashed holder never sends release; free every lock it held.
    state =
      Enum.reduce(state.locks, state, fn
        {root, %{holder: ^pid}}, acc -> pass_on(acc, root)
        _, acc -> acc
      end)

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp cancel_waiter(state, root, pid, req_id) do
    case state.locks[root] do
      %{holder: ^pid} = lock when req_id == :any or lock.req_id == req_id ->
        Process.demonitor(lock.monitor, [:flush])
        {:noreply, pass_on(state, root)}

      %{queue: queue} = lock ->
        filtered =
          :queue.filter(
            fn {_from, waiter, _count, entry_req_id} ->
              waiter != pid or (req_id != :any and entry_req_id != req_id)
            end,
            queue
          )

        {:noreply, put_lock(state, root, %{lock | queue: filtered})}

      nil ->
        {:noreply, state}
    end
  end

  defp grant(state, root, pid, queue, count, req_id) do
    monitor = Process.monitor(pid)

    put_lock(state, root, %{
      holder: pid,
      monitor: monitor,
      count: count,
      req_id: req_id,
      queue: queue,
      since: System.monotonic_time(:millisecond)
    })
  end

  defp release(state, root, pid) do
    case state.locks[root] do
      %{holder: ^pid, count: count} = lock when count > 1 ->
        put_lock(state, root, %{lock | count: count - 1})

      %{holder: ^pid} = lock ->
        Process.demonitor(lock.monitor, [:flush])
        pass_on(state, root)

      _ ->
        state
    end
  end

  # Hand the lock to the next waiter, dropping the current holder entry.
  defp pass_on(state, root) do
    lock = state.locks[root]

    case :queue.out(lock.queue) do
      {{:value, {from, pid, count, req_id}}, rest} ->
        state = grant(state, root, pid, rest, count, req_id)
        GenServer.reply(from, :ok)
        state

      {:empty, _} ->
        %{state | locks: Map.delete(state.locks, root)}
    end
  end

  defp put_lock(state, root, lock), do: %{state | locks: Map.put(state.locks, root, lock)}
end
