defmodule Brood.Server.Mesh.Peer do
  @moduledoc false
  use WebSockex

  require Logger

  alias Brood.Server.Mesh.{Config, Protocol, Roster, Router, Socket}

  @initial_backoff_ms 500
  @max_backoff_ms 16_000

  @doc """
  Dial one peer daemon and keep the link up.

  `async: true` so a peer that is asleep, unreachable, or not yet listening
  never blocks mesh startup: the first connection attempt happens in this
  process and every later failure routes through `handle_disconnect/2`, which
  is what makes a laptop surviving a sleep/wake cycle an ordinary reconnect
  rather than an operator action.
  """
  def start_link(options) do
    url = Keyword.fetch!(options, :url)
    token = Keyword.fetch!(options, :token)

    state = %{
      url: url,
      token: token,
      source: Keyword.get(options, :source, "config"),
      node_hint: Keyword.get(options, :node, ""),
      node: nil,
      attempts: 0
    }

    WebSockex.start_link(url, __MODULE__, state,
      async: true,
      handle_initial_conn_failure: true,
      extra_headers: [{Router.token_header(), token}],
      socket_recv_timeout: 60_000
    )
  end

  # :temporary on purpose. A live peer handles its own outages through
  # handle_disconnect's backoff, so the only way this process exits is a real
  # fault - and Discovery, not the supervisor, owns which endpoints are
  # dialed. Letting the supervisor restart it too would mint a pid Discovery
  # does not know, and its next tick would dial the same endpoint a second
  # time: two links, two rosters, one peer.
  def child_spec(options) do
    %{
      id: Keyword.fetch!(options, :url),
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc "The endpoint this peer dials, for supervisor bookkeeping."
  def url(options), do: Keyword.fetch!(options, :url)

  @impl true
  def handle_connect(_connection, state) do
    send(self(), :send_hello)
    {:ok, %{state | attempts: 0}}
  end

  @impl true
  def handle_frame({:text, payload}, state) do
    case Jason.decode(payload) do
      {:ok, frame} when is_map(frame) -> handle_decoded(frame, state)
      _ -> {:ok, state}
    end
  end

  def handle_frame(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(:send_hello, state) do
    {:reply, {:text, Jason.encode!(Protocol.hello(state.token))}, state}
  end

  def handle_info({:mesh_send, frame}, state) do
    {:reply, {:text, Jason.encode!(frame)}, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def handle_disconnect(_status, state) do
    # A dead link's agents are unreachable, so they leave the roster now
    # rather than at the next discovery tick: a stale remote agent in the
    # routing registry is a dispatch that silently goes nowhere.
    reset_link(state)
    delay = backoff(state.attempts)
    Logger.debug("mesh: #{state.url} disconnected, reconnecting in #{delay}ms")
    Process.sleep(delay)
    {:reconnect, %{state | node: nil, attempts: state.attempts + 1}}
  end

  @impl true
  def terminate(_reason, state) do
    reset_link(state, false)
    :ok
  end

  defp handle_decoded(%{"type" => "welcome"} = frame, state) do
    case Config.slugify(frame["node_name"] || "") do
      "" ->
        {:close, {1008, "invalid mesh node name"}, state}

      node ->
        register(state, node)
        :ok = Roster.link_connected(self(), node)
        {:ok, %{state | node: node}}
    end
  end

  defp handle_decoded(_frame, %{node: nil} = state), do: {:ok, state}

  defp handle_decoded(frame, state) do
    case Protocol.handle(frame, %{node: state.node, pid: self()}) do
      {:error, reason} ->
        Logger.debug("mesh: refused frame from #{state.node}: #{inspect(reason)}")
        {:ok, state}

      _ok ->
        {:ok, state}
    end
  end

  defp register(state, node) do
    Roster.register_link(self(), %{
      direction: :outbound,
      address: state.url,
      source: state.source,
      node: node
    })
  catch
    :exit, _reason -> :ok
  end

  # Drop the link (evicting the peer's agents) and, when this process is
  # staying alive to reconnect, re-register it as dialing so `mesh status`
  # still lists a configured peer that is currently down.
  defp reset_link(state, readvertise? \\ true) do
    Roster.drop_link(self())

    if readvertise? do
      Roster.register_link(self(), %{
        direction: :outbound,
        address: state.url,
        source: state.source,
        node: state.node || state.node_hint
      })
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  defp backoff(attempts) do
    jitter = :rand.uniform(@initial_backoff_ms)
    min(@initial_backoff_ms * Integer.pow(2, min(attempts, 5)), @max_backoff_ms) + jitter
  end

  @doc false
  def max_frame_bytes, do: Socket.max_frame_bytes()
end
