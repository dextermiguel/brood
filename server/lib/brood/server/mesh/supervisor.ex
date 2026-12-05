defmodule Brood.Server.Mesh.Supervisor do
  @moduledoc false

  use Supervisor

  require Logger

  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.{Config, Discovery, Peer, Roster, Router, Socket}

  @listener_id :brood_mesh_listener

  def start_link(options \\ []) do
    Supervisor.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @doc """
  Start the mesh only when it is configured.

  Returns `:ignore` otherwise, which is a clean no-op for a supervision tree:
  an install that never set a mesh token runs exactly the processes it ran
  before this feature existed, and binds no socket.
  """
  @impl true
  def init(options) do
    case Keyword.get(options, :config) || Config.load() do
      :disabled ->
        :ignore

      {:ok, config} ->
        start_children(config, options)

      config when is_map(config) ->
        start_children(config, options)
    end
  end

  defp start_children(config, options) do
    Mesh.put_config(config)

    children = [
      {Roster, []},
      {DynamicSupervisor, strategy: :one_for_one, name: Mesh.PeerSupervisor},
      listener(config),
      {Discovery,
       config: config,
       supervisor: Mesh.PeerSupervisor,
       interval: Keyword.get(options, :discovery_interval, 15_000)}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp listener(config) do
    Supervisor.child_spec(
      {Bandit,
       plug: {Router, token: config.token},
       scheme: :http,
       ip: listen_ip(config.listen_ip),
       port: config.port,
       websocket_options: [
         max_frame_size: Socket.max_frame_bytes(),
         max_fragmented_message_size: Socket.max_frame_bytes(),
         validate_text_frames: true,
         compress: true
       ],
       thousand_island_options: [shutdown_timeout: 5_000],
       startup_log: false},
      id: @listener_id
    )
  end

  @doc """
  The port the mesh listener actually bound.

  Resolved from the live listener rather than from configuration so a
  `port: 0` request - the only way two daemons can share one machine without
  a hand-picked free port - still reports a usable address.
  """
  def bound_port(supervisor \\ __MODULE__) do
    with pid when is_pid(pid) <- listener_pid(supervisor),
         {:ok, {_ip, port}} <- ThousandIsland.listener_info(pid) do
      port
    else
      _ -> nil
    end
  catch
    :exit, _reason -> nil
  end

  defp listener_pid(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {@listener_id, pid, _type, _modules} when is_pid(pid) -> pid
      _child -> nil
    end)
  catch
    :exit, _reason -> nil
  end

  defp listen_ip(value) when is_binary(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, ip} ->
        ip

      _ ->
        Logger.warning("mesh: cannot parse listen address #{inspect(value)}; using loopback")
        {127, 0, 0, 1}
    end
  end

  defp listen_ip(_value), do: {127, 0, 0, 1}

  @doc false
  def peer_spec(options), do: {Peer, options}
end
