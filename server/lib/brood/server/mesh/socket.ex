defmodule Brood.Server.Mesh.Socket do
  @moduledoc false
  @behaviour WebSock

  require Logger

  alias Brood.Server.Mesh.{Config, Protocol, Roster}

  @max_frame_bytes 4 * 1024 * 1024

  def max_frame_bytes, do: @max_frame_bytes

  @impl true
  def init(options) do
    state = %{
      token: Keyword.fetch!(options, :token),
      address: Keyword.get(options, :address, ""),
      node: nil,
      handshake_timer: Process.send_after(self(), :handshake_timeout, 5_000)
    }

    {:ok, state}
  end

  @impl true
  def handle_in({payload, opcode: :text}, state) do
    case Jason.decode(payload) do
      {:ok, frame} when is_map(frame) -> handle_frame(frame, state)
      _ -> close(1007, "invalid JSON", state)
    end
  end

  def handle_in({_payload, opcode: :binary}, state),
    do: close(1003, "text frames required", state)

  @impl true
  def handle_info({:mesh_send, frame}, state) do
    {:push, {:text, Jason.encode!(frame)}, state}
  end

  def handle_info(:handshake_timeout, %{node: nil} = state),
    do: close(1008, "handshake timed out", state)

  def handle_info(:handshake_timeout, state), do: {:ok, state}
  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    cancel_timer(state.handshake_timer)
    drop_link()
    :ok
  end

  # The hello frame carries the shared token so the mesh secret is verified on
  # the socket itself, not only at the HTTP upgrade: a reverse proxy that
  # strips or forwards headers must not be able to decide who joins a mesh.
  defp handle_frame(%{"type" => "hello"} = frame, %{node: nil} = state) do
    with true <- authentic?(frame["token"], state.token) || :unauthorized,
         {:ok, node} <- peer_node(frame["node_name"]) do
      cancel_timer(state.handshake_timer)

      :ok =
        Roster.register_link(self(), %{
          direction: :inbound,
          address: state.address,
          source: "inbound"
        })

      :ok = Roster.link_connected(self(), node)

      {:push, {:text, Jason.encode!(Protocol.welcome())},
       %{state | node: node, handshake_timer: nil}}
    else
      :unauthorized -> close(1008, "mesh authentication failed", state)
      {:error, :invalid_node} -> close(1008, "invalid mesh node name", state)
    end
  end

  defp handle_frame(%{"type" => "hello"}, state),
    do: close(1002, "already handshaken", state)

  defp handle_frame(_frame, %{node: nil} = state),
    do: close(1008, "handshake required", state)

  defp handle_frame(frame, state) do
    case Protocol.handle(frame, %{node: state.node, pid: self()}) do
      {:error, reason} ->
        Logger.debug("mesh: refused frame from #{state.node}: #{inspect(reason)}")
        {:ok, state}

      _ok ->
        {:ok, state}
    end
  end

  defp authentic?(candidate, expected) when is_binary(candidate) and is_binary(expected),
    do: Plug.Crypto.secure_compare(candidate, expected)

  defp authentic?(_candidate, _expected), do: false

  defp peer_node(name) do
    case Config.slugify(name || "") do
      "" -> {:error, :invalid_node}
      slug -> {:ok, slug}
    end
  end

  defp drop_link do
    Roster.drop_link(self())
  catch
    :exit, _reason -> :ok
  end

  defp close(code, reason, state), do: {:stop, :normal, {code, reason}, state}
  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)
end
