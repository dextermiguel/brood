defmodule Brood.Server.Gateway.Router do
  @moduledoc false

  use Plug.Router

  alias Brood.Server.Gateway.Session

  plug(:put_security_headers)
  plug(:serve_entrypoint)

  plug(Plug.Static,
    at: "/",
    from: {:brood_server, "priv/static"},
    gzip: false,
    cache_control_for_etags: "public, max-age=31536000, immutable"
  )

  plug(:match)
  plug(:dispatch)

  # Plug.Builder hands a *function* plug the options declared on its own `plug`
  # line - not the router's runtime options - so reading these through a
  # function plug silently produced the defaults on every connection. For the
  # remote listener that meant `authentication: :local`: a session that should
  # have had to present the token was treated as already trusted, and the
  # token digest never reached it at all. The listener's configuration has to
  # be assigned here, where it is actually in scope.
  @impl true
  def call(conn, options) do
    conn
    |> assign(:gateway_authentication, Keyword.get(options, :authentication, :local))
    |> assign(:gateway_token_digest, Keyword.get(options, :token_digest))
    |> super(options)
  end

  get "/health" do
    body =
      Jason.encode!(%{
        status: "ok",
        version: Brood.Server.Update.current_version(),
        protocol_version: 2
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body <> "\n")
  end

  get "/socket" do
    if valid_origin?(conn) do
      session_options = [
        authentication: conn.assigns.gateway_authentication,
        token_digest: conn.assigns.gateway_token_digest,
        default_scope: Brood.Server.Paths.project_root()
      ]

      conn
      |> WebSockAdapter.upgrade(Session, session_options,
        timeout: :infinity,
        max_frame_size: Session.max_message_bytes(),
        compress: true,
        validate_utf8: true
      )
      |> halt()
    else
      send_resp(conn, 403, "forbidden\n")
    end
  end

  get "/*path" do
    serve_index(conn)
  end

  match _ do
    send_resp(conn, 404, "not found\n")
  end

  defp put_security_headers(conn, _options) do
    conn
    |> put_resp_header("content-security-policy", content_security_policy())
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("x-frame-options", "DENY")
  end

  defp serve_entrypoint(%{method: "GET", path_info: path} = conn, _options)
       when path in [[], ["index.html"]] do
    conn |> serve_index() |> halt()
  end

  defp serve_entrypoint(conn, _options), do: conn

  defp valid_origin?(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        true

      [origin] ->
        uri = URI.parse(origin)

        case conn.assigns.gateway_authentication do
          :local -> loopback_host?(uri.host)
          :remote -> same_origin?(uri, conn)
        end

      _ ->
        false
    end
  end

  defp same_origin?(%URI{host: host, port: port, scheme: scheme}, conn)
       when is_binary(host) and scheme in ["http", "https"] do
    default_port = if scheme == "https", do: 443, else: 80
    String.downcase(host) == String.downcase(conn.host) and (port || default_port) == conn.port
  end

  defp same_origin?(_uri, _conn), do: false

  defp loopback_host?("localhost"), do: true
  defp loopback_host?("127.0.0.1"), do: true
  defp loopback_host?("::1"), do: true
  defp loopback_host?(_host), do: false

  defp serve_index(conn) do
    path = Application.app_dir(:brood_server, "priv/static/index.html")

    if File.regular?(path) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_content_type("text/html")
      |> send_file(200, path)
    else
      send_resp(conn, 404, "Brood web UI is not built\n")
    end
  end

  defp content_security_policy do
    "default-src 'self'; connect-src 'self' ws: wss:; img-src 'self' data:; " <>
      "style-src 'self' 'unsafe-inline'; script-src 'self'; base-uri 'none'; " <>
      "frame-ancestors 'none'; form-action 'self'"
  end
end
