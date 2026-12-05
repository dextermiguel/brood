defmodule Brood.Server.Mesh.Router do
  @moduledoc false

  use Plug.Router

  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.Socket

  @token_header "x-brood-mesh-token"

  plug(:match)
  plug(:dispatch)

  def token_header, do: @token_header

  # Plug.Builder hands a *function* plug the options declared on its own `plug`
  # line, never the router's runtime options, so the shared token has to be
  # assigned from call/2. Reading it through a function plug instead silently
  # yields nil - and an authentication check whose expected secret is nil is
  # not a check at all.
  @impl true
  def call(conn, options) do
    conn
    |> assign(:mesh_token, Keyword.get(options, :token))
    |> super(options)
  end

  get "/mesh/health" do
    # Unauthenticated liveness only. The node name is a tailnet-visible
    # identity, so an anonymous prober learns that something answers here and
    # nothing more; a prober holding the token gets the full identification a
    # container health check or `curl` debug session actually needs.
    body =
      if authentic?(conn) do
        %{status: "ok", node_name: Mesh.node_name(), version: Mesh.Protocol.version()}
      else
        %{status: "ok"}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body) <> "\n")
  end

  get "/mesh" do
    if authentic?(conn) do
      conn
      |> WebSockAdapter.upgrade(
        Socket,
        [token: conn.assigns.mesh_token, address: peer_address(conn)],
        timeout: :infinity,
        max_frame_size: Socket.max_frame_bytes(),
        validate_utf8: true
      )
      |> halt()
    else
      send_resp(conn, 401, "unauthorized\n")
    end
  end

  match _ do
    send_resp(conn, 404, "not found\n")
  end

  defp authentic?(%{assigns: %{mesh_token: expected}} = conn) when is_binary(expected) do
    case get_req_header(conn, @token_header) do
      [candidate] when is_binary(candidate) -> Plug.Crypto.secure_compare(candidate, expected)
      _ -> false
    end
  end

  defp authentic?(_conn), do: false

  defp peer_address(conn) do
    case conn.remote_ip do
      nil -> ""
      ip -> ip |> :inet.ntoa() |> to_string()
    end
  rescue
    _ -> ""
  end
end
