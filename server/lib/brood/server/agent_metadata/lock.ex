defmodule Brood.Server.AgentMetadata.Lock do
  @moduledoc """
  Zero-sleep FIFO per-key mutex for `Brood.Server.AgentMetadata` and
  `Brood.Server.ConversationStore` roster mutations.

  Active holder ownership `{key, holder_pid, token}` is persisted in a public
  ETS table created and owned directly by `Brood.Server.Supervisor.init/1`,
  so no killable `:one_for_one` worker can ever wipe active lock ownership.
  Callers generate `token = make_ref()` before acquiring so retries after a
  lock-server restart are idempotent.
  """

  use GenServer

  @name __MODULE__
  @table :brood_agent_metadata_locks
  @retry_attempts 40
  @retry_delay_ms 5

  def table_name, do: @table

  @doc "Ensures the public ETS holder table exists (idempotent)."
  def ensure_table(table \\ @table) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, [:named_table, :set, :public, read_concurrency: true])
        :ok

      _tid ->
        :ok
    end
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    table = Keyword.get(opts, :table, @table)
    GenServer.start_link(__MODULE__, table, name: name)
  end

  @doc """
  Runs `fun` while holding the exclusive FIFO lock for `key`.

  Re-entrant for the same process holding `key` (tracked via the process
  dictionary so nested calls never deadlock or release the outer lock early).
  Callers generate a unique `token` before acquiring so a retry after a
  lock-server restart is idempotent if ownership was already recorded in ETS.
  Returns `{:error, :lock_unavailable}` cleanly if the lock server is
  unreachable instead of raising an uncaught exit.
  """
  def with_lock(key, fun, server \\ @name, opts \\ []) when is_function(fun, 0) do
    held_key = {__MODULE__, :lock_held, server, key}

    if Process.get(held_key) do
      fun.()
    else
      table = Keyword.get(opts, :table, @table)
      token = make_ref()

      case acquire_with_retry(server, key, token, @retry_attempts) do
        :ok ->
          Process.put(held_key, true)

          try do
            fun.()
          after
            Process.delete(held_key)
            delete_holder(table, key, self(), token)
            release_with_retry(server, key, token, @retry_attempts)
          end

        {:error, :lock_unavailable} = error ->
          delete_holder(table, key, self(), token)
          error
      end
    end
  end

  @doc "Returns the number of currently queued waiters for `key` (for deterministic tests)."
  def waiter_count(key, server \\ @name) do
    GenServer.call(server, {:waiter_count, key}, 5_000)
  catch
    :exit, _ -> 0
  end

  defp acquire_with_retry(server, key, token, attempts) when attempts > 0 do
    case GenServer.call(server, {:acquire, key, token}, :infinity) do
      :ok -> :ok
      other -> other
    end
  catch
    :exit, {reason, _}
    when is_atom(server) and reason in [:noproc, :shutdown, :killed, :normal] and attempts > 1 ->
      Process.sleep(@retry_delay_ms)
      acquire_with_retry(server, key, token, attempts - 1)

    :exit, _ ->
      {:error, :lock_unavailable}
  end

  defp acquire_with_retry(_server, _key, _token, _attempts), do: {:error, :lock_unavailable}

  defp release_with_retry(server, key, token, attempts) when attempts > 0 do
    GenServer.call(server, {:release, key, token}, 5_000)
  catch
    :exit, {reason, _}
    when is_atom(server) and reason in [:noproc, :shutdown, :killed, :normal] and attempts > 1 ->
      Process.sleep(@retry_delay_ms)
      release_with_retry(server, key, token, attempts - 1)

    :exit, _ ->
      :ok
  end

  defp release_with_retry(_server, _key, _token, _attempts), do: :ok

  defp insert_holder(table, key, pid, token) do
    if :ets.whereis(table) != :undefined do
      :ets.insert(table, {key, pid, token})
    end

    :ok
  end

  defp delete_holder(table, key, pid, token) do
    if :ets.whereis(table) != :undefined do
      :ets.delete_object(table, {key, pid, token})
    end

    :ok
  end

  @impl true
  def init(table) do
    {locks, monitors} = recover_live_holders(table)
    {:ok, %{table: table, locks: locks, monitors: monitors}}
  end

  defp recover_live_holders(table) do
    if :ets.whereis(table) == :undefined do
      {%{}, %{}}
    else
      Enum.reduce(:ets.tab2list(table), {%{}, %{}}, fn
        {key, holder_pid, token}, {locks, monitors} when is_pid(holder_pid) ->
          if Process.alive?(holder_pid) do
            ref = Process.monitor(holder_pid)

            entry = %{
              holder: holder_pid,
              ref: ref,
              token: token,
              queue: :queue.new()
            }

            {Map.put(locks, key, entry), Map.put(monitors, ref, {:holder, key})}
          else
            :ets.delete_object(table, {key, holder_pid, token})
            {locks, monitors}
          end

        _other, acc ->
          acc
      end)
    end
  end

  @impl true
  def handle_call({:acquire, key, token}, {caller_pid, _tag} = from, state) do
    case Map.fetch(state.locks, key) do
      :error ->
        ref = Process.monitor(caller_pid)
        insert_holder(state.table, key, caller_pid, token)

        entry = %{holder: caller_pid, ref: ref, token: token, queue: :queue.new()}

        state = %{
          state
          | locks: Map.put(state.locks, key, entry),
            monitors: Map.put(state.monitors, ref, {:holder, key})
        }

        {:reply, :ok, state}

      {:ok, %{holder: ^caller_pid, token: ^token}} ->
        # Idempotent retry: ownership was already persisted to ETS before a
        # lock-server crash/restart interrupted the original reply.
        {:reply, :ok, state}

      {:ok, entry} ->
        ref = Process.monitor(caller_pid)
        queue = :queue.in({from, caller_pid, token, ref}, entry.queue)

        state = %{
          state
          | locks: Map.put(state.locks, key, %{entry | queue: queue}),
            monitors: Map.put(state.monitors, ref, {:waiter, key, from})
        }

        {:noreply, state}
    end
  end

  def handle_call({:release, key, token}, {caller_pid, _tag}, state) do
    case Map.fetch(state.locks, key) do
      {:ok, %{holder: ^caller_pid, token: ^token, ref: ref} = entry} ->
        Process.demonitor(ref, [:flush])
        delete_holder(state.table, key, caller_pid, token)
        monitors = Map.delete(state.monitors, ref)
        state = handoff_next(%{state | monitors: monitors}, key, entry.queue)
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:waiter_count, key}, _from, state) do
    count =
      case Map.fetch(state.locks, key) do
        {:ok, %{queue: queue}} -> :queue.len(queue)
        :error -> 0
      end

    {:reply, count, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {{:holder, key}, monitors} ->
        state = %{state | monitors: monitors}

        case Map.fetch(state.locks, key) do
          {:ok, %{ref: ^ref, holder: holder_pid, token: token, queue: queue}} ->
            delete_holder(state.table, key, holder_pid, token)
            {:noreply, handoff_next(state, key, queue)}

          _ ->
            {:noreply, state}
        end

      {{:waiter, key, _from}, monitors} ->
        state = %{state | monitors: monitors}

        case Map.fetch(state.locks, key) do
          {:ok, entry} ->
            queue =
              entry.queue
              |> :queue.to_list()
              |> Enum.reject(fn {_f, _p, _t, wref} -> wref == ref end)
              |> :queue.from_list()

            {:noreply, %{state | locks: Map.put(state.locks, key, %{entry | queue: queue})}}

          :error ->
            {:noreply, state}
        end

      {nil, _monitors} ->
        {:noreply, state}
    end
  end

  defp handoff_next(state, key, queue) do
    case :queue.out(queue) do
      {:empty, _} ->
        %{state | locks: Map.delete(state.locks, key)}

      {{:value, {next_from, next_pid, next_token, next_ref}}, rest} ->
        if Process.alive?(next_pid) do
          insert_holder(state.table, key, next_pid, next_token)
          entry = %{holder: next_pid, ref: next_ref, token: next_token, queue: rest}

          state = %{
            state
            | locks: Map.put(state.locks, key, entry),
              monitors: Map.put(state.monitors, next_ref, {:holder, key})
          }

          GenServer.reply(next_from, :ok)
          state
        else
          Process.demonitor(next_ref, [:flush])
          state = %{state | monitors: Map.delete(state.monitors, next_ref)}
          handoff_next(state, key, rest)
        end
    end
  end
end
