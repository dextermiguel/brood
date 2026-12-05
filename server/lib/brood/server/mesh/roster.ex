defmodule Brood.Server.Mesh.Roster do
  @moduledoc false
  use GenServer

  alias Brood.Server.Agents

  @name __MODULE__
  @agents_table :brood_mesh_remote_agents
  @links_table :brood_mesh_links
  @agents_retry_ms 200
  @push_debounce_ms 150
  @changed_debounce_ms 100

  # The fields a remote daemon publishes about one of its agents. Deliberately
  # a closed list: a roster frame crosses a machine boundary, so it carries the
  # routing registry and nothing else - no transcripts, no previews, no paths
  # beyond the project root a peer needs to tell two checkouts apart.
  @summary_keys [:id, :name, :description, :status, :project_root, :archived]

  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, @name))
  end

  @doc "Register a mesh link before any frame flows over it."
  def register_link(pid, attrs) when is_pid(pid) and is_map(attrs),
    do: GenServer.call(@name, {:register_link, pid, attrs})

  @doc "Mark a link live once its peer named itself in the handshake."
  def link_connected(pid, node_name) when is_pid(pid) and is_binary(node_name),
    do: GenServer.call(@name, {:link_connected, pid, node_name})

  @doc "Replace everything known about one node's agents."
  def put_remote_agents(node_name, agents) when is_binary(node_name) and is_list(agents),
    do: GenServer.call(@name, {:put_remote_agents, node_name, agents})

  @doc "Forget a link and evict the agents it was publishing."
  def drop_link(pid) when is_pid(pid), do: GenServer.call(@name, {:drop_link, pid})

  @doc "Every known mesh link, connected or still dialing."
  def links do
    case table(@links_table) do
      nil -> []
      table -> table |> :ets.tab2list() |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(&link_order/1)
    end
  end

  @doc """
  Remote agent summaries known from connected peers.

  Each carries `node`, `remote: true`, and `address: "<node>/<id>"` - the exact
  string `Brood.send/2` takes - so a caller never has to assemble a route by
  hand from two fields.
  """
  def remote_agents do
    case table(@agents_table) do
      nil ->
        []

      agents_table ->
        agents_table
        |> :ets.tab2list()
        |> Enum.map(&elem(&1, 1))
        |> Enum.sort_by(&{&1.node, &1.name || "", &1.id})
    end
  end

  @doc "Remote agents published by one node."
  def remote_agents(node_name) when is_binary(node_name),
    do: Enum.filter(remote_agents(), &(&1.node == node_name))

  @doc "Node names with at least one live link."
  def connected_nodes do
    links()
    |> Enum.filter(& &1.connected)
    |> Enum.map(& &1.node)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  A live link that reaches `node_name`, or `:error`.

  Picks deterministically (lowest pid) when a node is reachable both ways:
  two daemons that discover each other each dial the other, so a duplicate
  pair of links is the normal steady state, not a fault.
  """
  def connection_for(node_name) when is_binary(node_name) do
    links()
    |> Enum.filter(&(&1.connected and &1.node == node_name))
    |> Enum.sort_by(& &1.pid)
    |> case do
      [%{pid: pid} | _rest] -> {:ok, pid}
      [] -> :error
    end
  end

  @doc "True when this node already has a live link to `node_name`."
  def connected?(node_name) when is_binary(node_name),
    do: match?({:ok, _pid}, connection_for(node_name))

  @doc "The local agent roster in the shape peers publish to each other."
  def local_summaries(agents \\ nil) do
    (agents || Agents.list())
    |> Enum.map(&Map.take(&1, @summary_keys))
    |> Enum.filter(&is_binary(&1[:id]))
  end

  @doc "Decode one peer-supplied agent summary, or nil when it is unusable."
  def decode_summary(summary, node_name) when is_map(summary) do
    case string_value(summary, "id") do
      nil ->
        nil

      id ->
        %{
          id: id,
          name: string_value(summary, "name"),
          description: string_value(summary, "description") || "",
          status: string_value(summary, "status") || "inactive",
          project_root: string_value(summary, "project_root"),
          archived: Map.get(summary, "archived") == true,
          node: node_name,
          remote: true,
          address: node_name <> "/" <> id
        }
    end
  end

  def decode_summary(_summary, _node_name), do: nil

  @doc "Push the local roster to every live link right now."
  def publish_local_roster, do: GenServer.cast(@name, :publish_local_roster)

  @impl true
  def init(_options) do
    agents_table =
      :ets.new(@agents_table, [:named_table, :set, :protected, read_concurrency: true])

    links_table = :ets.new(@links_table, [:named_table, :set, :protected, read_concurrency: true])

    state = %{
      agents_table: agents_table,
      links_table: links_table,
      monitors: %{},
      push_timer: nil,
      changed_timer: nil
    }

    {:ok, subscribe_agents(state)}
  end

  @impl true
  def handle_call({:register_link, pid, attrs}, _from, state) do
    link = %{
      pid: pid,
      node: Map.get(attrs, :node) || "",
      address: Map.get(attrs, :address) || "",
      direction: Map.get(attrs, :direction, :outbound),
      source: Map.get(attrs, :source, "config"),
      connected: false
    }

    :ets.insert(state.links_table, {pid, link})
    state = %{state | monitors: Map.put_new(state.monitors, pid, Process.monitor(pid))}
    {:reply, :ok, schedule_changed(state)}
  end

  def handle_call({:link_connected, pid, node_name}, _from, state) do
    case :ets.lookup(state.links_table, pid) do
      [{^pid, link}] ->
        :ets.insert(state.links_table, {pid, %{link | node: node_name, connected: true}})
        # A newly live link has to learn this node's roster without waiting for
        # the next local mutation, which may never come on an idle daemon.
        push_local_roster_to(pid)
        {:reply, :ok, schedule_changed(state)}

      [] ->
        {:reply, {:error, :unknown_link}, state}
    end
  end

  def handle_call({:put_remote_agents, node_name, agents}, _from, state) do
    evict_node(state, node_name)

    Enum.each(agents, fn summary ->
      case decode_summary(summary, node_name) do
        nil -> :ok
        decoded -> :ets.insert(state.agents_table, {{node_name, decoded.id}, decoded})
      end
    end)

    {:reply, :ok, schedule_changed(state)}
  end

  def handle_call({:drop_link, pid}, _from, state) do
    {:reply, :ok, forget_link(state, pid)}
  end

  @impl true
  def handle_cast(:publish_local_roster, state) do
    broadcast_local_roster()
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _monitor, :process, pid, _reason}, state) do
    if Map.has_key?(state.monitors, pid) do
      {:noreply, forget_link(state, pid)}
    else
      {:noreply, subscribe_agents(%{state | agents_monitor: nil})}
    end
  end

  # The local roster changed: every peer's view of this node is now stale.
  # Debounced because a single spawn produces a burst of roster events and a
  # mesh must not turn each one into a frame per peer.
  def handle_info({:conversation_event, %{event: "agents.updated"}}, state) do
    {:noreply, schedule_push(state)}
  end

  def handle_info({:conversation_event, _event}, state), do: {:noreply, state}

  def handle_info(:push_local_roster, state) do
    broadcast_local_roster()
    {:noreply, %{state | push_timer: nil}}
  end

  def handle_info(:broadcast_changed, state) do
    Agents.broadcast_event(%{event: "mesh.changed", mesh: Brood.Server.Mesh.status()})
    {:noreply, %{state | changed_timer: nil}}
  end

  def handle_info(:resubscribe_agents, state), do: {:noreply, subscribe_agents(state)}

  def handle_info(_message, state), do: {:noreply, state}

  defp forget_link(state, pid) do
    case :ets.lookup(state.links_table, pid) do
      [{^pid, link}] ->
        :ets.delete(state.links_table, pid)

        # A node's agents are only trustworthy while its connection is live:
        # a laptop that closed its lid must vanish from the roster at once
        # rather than advertising agents nobody can reach. Entries survive
        # only while another link still reaches the same node.
        if link.node != "" and not reachable?(state, link.node) do
          evict_node(state, link.node)
        end

      [] ->
        :ok
    end

    case Map.pop(state.monitors, pid) do
      {nil, monitors} ->
        schedule_changed(%{state | monitors: monitors})

      {monitor, monitors} ->
        Process.demonitor(monitor, [:flush])
        schedule_changed(%{state | monitors: monitors})
    end
  end

  defp reachable?(state, node_name) do
    state.links_table
    |> :ets.tab2list()
    |> Enum.any?(fn {_pid, link} -> link.connected and link.node == node_name end)
  end

  defp evict_node(state, node_name) do
    :ets.match_delete(state.agents_table, {{node_name, :_}, :_})
  end

  defp broadcast_local_roster do
    frame = %{type: "roster.updated", node_name: Brood.Server.Mesh.node_name()}
    summaries = local_summaries()

    links()
    |> Enum.filter(& &1.connected)
    |> Enum.each(&send(&1.pid, {:mesh_send, Map.put(frame, :agents, summaries)}))
  end

  defp push_local_roster_to(pid) do
    send(
      pid,
      {:mesh_send,
       %{
         type: "roster.snapshot",
         node_name: Brood.Server.Mesh.node_name(),
         agents: local_summaries()
       }}
    )
  end

  defp schedule_push(%{push_timer: timer} = state) when is_reference(timer), do: state

  defp schedule_push(state),
    do: %{state | push_timer: Process.send_after(self(), :push_local_roster, @push_debounce_ms)}

  defp schedule_changed(%{changed_timer: timer} = state) when is_reference(timer), do: state

  defp schedule_changed(state) do
    timer = Process.send_after(self(), :broadcast_changed, @changed_debounce_ms)
    %{state | changed_timer: timer}
  end

  defp subscribe_agents(state) do
    case Process.whereis(Agents) do
      pid when is_pid(pid) ->
        monitor = Process.monitor(pid)

        try do
          :ok = Agents.subscribe(self(), :observer)
          Map.put(state, :agents_monitor, monitor)
        catch
          :exit, _reason ->
            Process.demonitor(monitor, [:flush])
            retry_subscribe(state)
        end

      nil ->
        retry_subscribe(state)
    end
  end

  defp retry_subscribe(state) do
    Process.send_after(self(), :resubscribe_agents, @agents_retry_ms)
    Map.put(state, :agents_monitor, nil)
  end

  defp link_order(link), do: {link.node, link.address, inspect(link.pid)}

  defp table(name) do
    case :ets.whereis(name) do
      :undefined -> nil
      table -> table
    end
  end

  defp string_value(map, key) do
    case Map.get(map, key) || Map.get(map, String.to_existing_atom(key)) do
      value when is_binary(value) -> if String.trim(value) == "", do: nil, else: value
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
