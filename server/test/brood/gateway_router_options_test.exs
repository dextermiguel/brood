defmodule Brood.Server.GatewayRouterOptionsTest do
  # The listener's own configuration has to reach every request. A remote
  # gateway that silently believed it was the loopback one would hand out
  # pre-authenticated sessions to anyone who could reach its port.
  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias Brood.Server.Gateway.Router

  @digest :crypto.hash(:sha256, String.duplicate("a", 32))

  defp call(conn, options), do: Router.call(conn, Router.init(options))

  test "the remote listener's authentication mode reaches the request" do
    conn = call(conn(:get, "/health"), authentication: :remote, token_digest: @digest)

    assert conn.assigns.gateway_authentication == :remote
    assert conn.assigns.gateway_token_digest == @digest
  end

  test "the local listener keeps its own mode and carries no digest" do
    conn = call(conn(:get, "/health"), authentication: :local)

    assert conn.assigns.gateway_authentication == :local
    assert is_nil(conn.assigns.gateway_token_digest)
  end

  test "a remote listener refuses a cross-origin socket a local one would accept" do
    # `origin: http://localhost` is a loopback origin: legitimate for the
    # loopback listener, and exactly the origin a remote listener must refuse
    # because it is not its own.
    remote =
      conn(:get, "/socket")
      |> put_req_header("origin", "http://localhost")
      |> call(authentication: :remote, token_digest: @digest)

    assert remote.status == 403

    # The loopback listener accepts that same origin and goes on to the
    # upgrade, which only fails here because a test connection has no real
    # socket to upgrade - past the origin check is the point.
    assert_raise Plug.Conn.WrapperError, fn ->
      conn(:get, "/socket")
      |> put_req_header("origin", "http://localhost")
      |> call(authentication: :local)
    end
  end
end
