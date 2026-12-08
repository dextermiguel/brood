defmodule Brood.Server.Mesh.Discovery do
  @moduledoc false
  use GenServer

  require Logger

  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.{Config, Peer, Roster, Tailscale}

  @name __MODULE__
  @default_interval_ms 15_000

  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, @name))
  end

  @doc "Re-resolve peers now instead of waiting for the next tick."
  def refresh(server \\ @name), do: GenServer.call(server, :refresh, 30_000)

  @doc "The endpoints this daemon is currently dialing."
  def endpoints(server \\ @name), do: GenServer.call(server, :endpoints)

  @impl true
  def init(options) do
    config = Keyword.fetch!(options, :config)

    state = %{
      config: config,
      supervisor: Keyword.get(options, :supervisor, Mesh.PeerSupervisor),
      interval: Keyword.get(options, :interval, @default_interval_ms),
      tick_timer: nil,
      peers: %{}
    }

    {:ok, state, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, state), do: {:noreply, reconcile(state)}

  @impl true
  def handle_call(:refresh, _from, state) do
    state = reconcile(state)
    {:reply, {:ok, Map.keys(state.peers)}, state}
  end

  def handle_call(:endpoints, _from, state), do: {:reply, Map.keys(state.peers), state}

  @impl true
  def handle_info(:tick, state), do: {:noreply, reconcile(state)}
  def handle_info(_message, state), do: {:noreply, state}

  defp reconcile(state) do
    desired = desired_endpoints(state.config)

    state
    |> stop_removed(desired)
    |> start_missing(desired)
    |> schedule_tick()
  end

  defp stop_removed(state, desired) do
    wanted = MapSet.new(desired, & &1.url)

    Enum.reduce(state.peers, state, fn {url, pid}, state ->
      if MapSet.member?(wanted, url) and Process.alive?(pid) do
        state
      else
        if Process.alive?(pid), do: DynamicSupervisor.terminate_child(state.supervisor, pid)
        %{state | peers: Map.delete(state.peers, url)}
      end
    end)
  end

  defp start_missing(state, desired) do
    Enum.reduce(desired, state, fn peer, state ->
      if Map.has_key?(state.peers, peer.url) do
        state
      else
        case start_peer(state, peer) do
          {:ok, pid} ->
            # Register before the socket is up so a configured peer that is
            # asleep is still listed as a known, disconnected endpoint.
            Roster.register_link(pid, %{
              direction: :outbound,
              address: peer.url,
              source: peer.source,
              node: peer.node
            })

            %{state | peers: Map.put(state.peers, peer.url, pid)}

          {:error, reason} ->
            Logger.debug("mesh: cannot dial #{peer.url}: #{inspect(reason)}")
            state
        end
      end
    end)
  end

  defp start_peer(state, peer) do
    DynamicSupervisor.start_child(
      state.supervisor,
      {Peer, url: peer.url, token: state.config.token, source: peer.source, node: peer.node}
    )
  end

  @doc """
  Every endpoint this daemon should hold a link to.

  Explicit `peers` entries win over discovery for the same endpoint, and this
  machine is always excluded: a daemon that dialed its own listener would
  handshake with itself, publish its own agents back as remote ones, and
  appear twice in every roster.
  """
  def desired_endpoints(config) do
    status = if config.discover_tailscale, do: Tailscale.status(), else: nil

    # Normalized again here even though Config.peers/1 already did: this
    # function is the one place that decides what gets dialed, and it is
    # reached directly by tests and by a hand-built config, so it must not
    # depend on someone else having spelled the endpoints correctly.
    configured =
      Enum.map(
        config.peers,
        &%{url: Config.normalize_endpoint(&1, config.port), source: "config", node: ""}
      )

    discovered =
      status
      |> Tailscale.peers()
      |> Enum.reject(&(&1.node == Mesh.node_name()))
      |> Enum.map(
        &%{
          url: Config.normalize_endpoint("#{&1.ipv4}:#{config.port}", config.port),
          source: "tailscale",
          node: &1.node
        }
      )

    self_addresses = self_addresses(status, config)

    (configured ++ discovered)
    |> Enum.reject(&(is_nil(&1.url) or self_endpoint?(&1.url, self_addresses, config.port)))
    |> Enum.uniq_by(& &1.url)
    |> Enum.sort_by(& &1.url)
  end

  defp self_addresses(status, config) do
    [config.listen_ip, Tailscale.self_ipv4(status), "127.0.0.1", "localhost", "::1"]
    |> Enum.reject(&(is_nil(&1) or &1 == "" or &1 == "0.0.0.0"))
    |> Enum.uniq()
  end

  defp self_endpoint?(url, self_addresses, port) do
    uri = URI.parse(url)
    host = uri.host |> to_string() |> String.trim_leading("[") |> String.trim_trailing("]")
    (uri.port || port) == port and host in self_addresses
  end

  defp schedule_tick(state) do
    if state.tick_timer, do: Process.cancel_timer(state.tick_timer)

    timer =
      if state.interval > 0, do: Process.send_after(self(), :tick, state.interval), else: nil

    %{state | tick_timer: timer}
  end
end
