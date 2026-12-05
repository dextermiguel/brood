defmodule Brood.MeshTestPeer do
  @moduledoc """
  A scripted remote daemon for mesh tests.

  Speaks the real mesh wire protocol over a real WebSocket, but every frame it
  sends is chosen by the test and every frame it receives is forwarded to the
  owning process. That is what lets one BEAM exercise two-node behaviour -
  handshake, roster sync, eviction, cross-node dispatch - without pretending
  the transport works.
  """
  use WebSockex

  alias Brood.Server.Mesh.Router

  @doc """
  Dial a mesh listener. Omit `:token` to send no token header at all.
  """
  def start_link(opts) do
    port = Keyword.fetch!(opts, :port)
    token = Keyword.get(opts, :token)
    owner = Keyword.get(opts, :owner, self())
    path = Keyword.get(opts, :path, "/mesh")

    headers =
      case token do
        nil -> []
        token -> [{Router.token_header(), token}]
      end

    WebSockex.start_link("ws://127.0.0.1:#{port}#{path}", __MODULE__, %{owner: owner},
      extra_headers: headers
    )
  end

  @doc "Send one JSON frame."
  def send_frame(pid, frame) when is_map(frame),
    do: WebSockex.send_frame(pid, {:text, Jason.encode!(frame)})

  @doc "Complete the handshake as `node_name`, waiting for the welcome."
  def handshake(pid, node_name, token) do
    :ok = send_frame(pid, %{type: "hello", node_name: node_name, version: 1, token: token})

    receive do
      {:mesh_frame, %{"type" => "welcome"} = welcome} -> {:ok, welcome}
    after
      5_000 -> {:error, :timeout}
    end
  end

  @impl true
  def handle_frame({:text, payload}, state) do
    case Jason.decode(payload) do
      {:ok, frame} -> send(state.owner, {:mesh_frame, frame})
      _ -> send(state.owner, {:mesh_frame, payload})
    end

    {:ok, state}
  end

  def handle_frame(_frame, state), do: {:ok, state}

  @impl true
  def handle_disconnect(status, state) do
    send(state.owner, {:mesh_peer_disconnected, status})
    {:ok, state}
  end
end
