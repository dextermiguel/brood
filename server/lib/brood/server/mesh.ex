defmodule Brood.Server.Mesh do
  @moduledoc """
  Cross-machine peering between Brood daemons.

  One daemon per machine, one persistent WebSocket per peer, and a shared
  token. The mesh carries exactly two things: each node's agent routing
  registry, and point-to-point agent messages. It deliberately carries no
  transcripts, no files, and no tool traffic - a peer learns who it can talk
  to and nothing about what they said.
  """

  alias Brood.Server.Mesh.{Config, Protocol, Roster, Supervisor}

  @config_key {__MODULE__, :config}
  @node_key {__MODULE__, :node_name}

  @doc "True when this daemon is running a mesh."
  def enabled?, do: not is_nil(config())

  @doc """
  This daemon's node name, the left half of every `"<node>/<agent>"` address.

  Memoized once resolved: it is derived from the tailnet identity or the host
  name, neither of which changes while the daemon runs, and recomputing it
  would shell out to `tailscale` on every roster frame.
  """
  def node_name do
    case :persistent_term.get(@node_key, nil) do
      name when is_binary(name) ->
        name

      nil ->
        name = Config.node_name()
        :persistent_term.put(@node_key, name)
        name
    end
  end

  @doc false
  def put_config(config) when is_map(config) do
    :persistent_term.put(@node_key, config.node_name)
    :persistent_term.put(@config_key, config)
    :ok
  end

  @doc false
  def reset do
    :persistent_term.erase(@config_key)
    :persistent_term.erase(@node_key)
    :ok
  end

  @doc "The running mesh configuration, or nil when the mesh is not running."
  def config, do: :persistent_term.get(@config_key, nil)

  @doc """
  The whole mesh as one map: local identity, peer links, and remote agents.

  This is the single payload behind `mesh.status`, the `mesh.changed` event,
  `brood mesh status`, and the web roster, so every surface shows the same
  mesh instead of four independently derived views of it.
  """
  def status do
    case config() do
      nil ->
        %{
          enabled: false,
          node_name: node_name(),
          listen: nil,
          peers: [],
          remote_agents: []
        }

      config ->
        %{
          enabled: true,
          node_name: node_name(),
          listen: "#{config.listen_ip}:#{Supervisor.bound_port() || config.port}",
          peers: peer_views(),
          remote_agents: Roster.remote_agents()
        }
    end
  end

  @doc """
  Remote agents this daemon can route to, newest roster state.

  Every entry carries `node`, `remote: true`, and `address`.
  """
  def remote_agents, do: Roster.remote_agents()

  @doc "Remote agents published by one node."
  def remote_agents(node_name) when is_binary(node_name), do: Roster.remote_agents(node_name)

  @doc """
  One row per peer relationship.

  A pair of daemons that discover each other dials in both directions, so the
  steady state is two links per peer. Collapsing the inbound one when the
  outbound link to the same node is live keeps `mesh status` a list of peers
  rather than a list of sockets.
  """
  def peer_views do
    links = Roster.links()
    {outbound, inbound} = Enum.split_with(links, &(&1.direction == :outbound))

    covered =
      outbound
      |> Enum.filter(&(&1.connected and &1.node != ""))
      |> MapSet.new(& &1.node)

    inbound =
      Enum.reject(inbound, &(not &1.connected or MapSet.member?(covered, &1.node)))

    (outbound ++ inbound)
    |> Enum.map(&Map.take(&1, [:node, :address, :connected, :source]))
    |> Enum.sort_by(&{&1.node, &1.address})
  end

  @doc """
  Route one agent message to `node_name`.

  `from` and `target` are full `"<node>/<agent>"` addresses so the receiving
  daemon can answer without consulting anything but the frame, which is what
  makes a reply to `[from: <node>/<id>]` work with no extra plumbing.
  """
  def send_agent_message(node_name, target, text, hops, from)
      when is_binary(node_name) and is_binary(target) and is_binary(text) and is_integer(hops) do
    cond do
      not enabled?() ->
        {:error, :mesh_disabled}

      node_name == node_name() ->
        {:error, :local_node}

      true ->
        case Roster.connection_for(node_name) do
          {:ok, pid} ->
            send(
              pid,
              {:mesh_send,
               %{
                 type: "agent.send",
                 from: from,
                 target: target,
                 text: text,
                 hops: min(max(hops, 0), Protocol.max_hops())
               }}
            )

            :ok

          :error ->
            {:error, {:unknown_node, node_name}}
        end
    end
  end

  @doc "Split a `\"<node>/<agent>\"` address; `:local` for a bare agent id."
  def split_address(value), do: Protocol.split_address(value)
end
