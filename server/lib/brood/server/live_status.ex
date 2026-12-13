defmodule Brood.Server.LiveStatus do
  @moduledoc """
  Lock-free registry of each live conversation's run status.

  Conversations publish `"idle"`, `"running"`, or `"compacting"` (plus their
  current `parent_id`) here after every callback. Readers (the prompt roster,
  a parent whose standing goal waits on its children) consult ETS instead of
  calling into another Conversation GenServer, which would deadlock when the
  reader is itself a conversation mid-turn.

  Rows are keyed by agent id and stamped with the owning pid. A lookup only
  trusts a row whose pid matches and is still alive, so a row left behind by
  a crashed or shut-down process never reports a stale status; such rows are
  pruned lazily on read.

  The table is owned by this supervised process (started first by the
  application). `ensure_table/0` is a fallback for standalone use.
  """

  use GenServer

  @table :brood_live_status
  @active ["running", "compacting"]

  def active_statuses, do: @active

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    create_table()
    request_republish()
    {:ok, nil}
  end

  # After a restart of this owner the table is new and empty while
  # conversations live on. Ask each to republish its row (an async cast,
  # handled by a no-op whose after-callback publish refills the table), so
  # readers stop seeing running agents as idle within one mailbox hop.
  defp request_republish do
    Brood.Server.AgentRegistry
    |> Registry.select([{{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [:"$2"]}])
    |> Enum.each(&GenServer.cast(&1, :republish_live_status))
  rescue
    # The registry is not up yet (first boot): no conversations to refill.
    ArgumentError -> :ok
  end

  defp create_table do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    true
  rescue
    # Already exists (e.g. created by the fallback owner).
    ArgumentError -> false
  end

  @doc "Fallback: create the table under a long-lived owner when none exists."
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          owner? = create_table()
          send(parent, {:live_status_ready, self()})
          if owner?, do: Process.sleep(:infinity)
        end)

      receive do
        {:live_status_ready, ^pid} -> Process.demonitor(ref, [:flush])
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        5_000 -> Process.demonitor(ref, [:flush])
      end
    end

    :ok
  end

  @doc """
  Publish `status` (and the current `parent_id`) for `agent_id`, owned by
  `pid`. Returns the previously recorded status (from any pid), or nil.
  """
  def put(agent_id, status, parent_id \\ nil, pid \\ self()) when is_binary(agent_id) do
    ensure_table()
    row = {agent_id, pid, status, parent_id}

    case :ets.lookup(@table, agent_id) do
      [^row] ->
        status

      [{^agent_id, _pid, prior, _parent}] ->
        :ets.insert(@table, row)
        prior

      [] ->
        :ets.insert(@table, row)
        nil
    end
  catch
    :error, :badarg -> nil
  end

  @doc "Remove the row for `agent_id` only if it is owned by `pid`."
  def delete(agent_id, pid \\ self()) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.match_delete(@table, {agent_id, pid, :_, :_})

    :ok
  catch
    :error, :badarg -> :ok
  end

  @doc "Drop `agent_id`'s row only if its owning process is gone."
  def forget(agent_id) do
    case lookup(agent_id) do
      {pid, _status, _parent} -> unless Process.alive?(pid), do: delete(agent_id, pid)
      _ -> :ok
    end

    :ok
  end

  @doc "The trusted live status of `agent_id` running as `pid`, or nil."
  def status(agent_id, pid) when is_pid(pid) do
    case lookup(agent_id) do
      {^pid, status, _parent} ->
        if Process.alive?(pid), do: status, else: prune(agent_id, pid)

      _ ->
        nil
    end
  end

  def status(_agent_id, _pid), do: nil

  defp lookup(agent_id) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, agent_id) do
        [{^agent_id, pid, status, parent}] -> {pid, status, parent}
        _ -> nil
      end
    end
  catch
    :error, :badarg -> nil
  end

  defp prune(agent_id, pid) do
    delete(agent_id, pid)
    nil
  end

  @doc "Live child conversations of `parent_id` that are running or compacting."
  def active_children(parent_id) when is_binary(parent_id) do
    if :ets.whereis(@table) == :undefined do
      []
    else
      @table
      |> :ets.match({:"$1", :"$2", :"$3", parent_id})
      |> Enum.flat_map(fn [id, pid, status] ->
        cond do
          id == parent_id or status not in @active ->
            []

          Process.alive?(pid) ->
            [{id, pid}]

          true ->
            prune(id, pid)
            []
        end
      end)
    end
  catch
    :error, :badarg -> []
  end

  def active_children(_), do: []
end
