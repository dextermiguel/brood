defmodule Brood.Server.GatewayTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Gateway.{Router, Runtime, Session}

  setup do
    unless Process.whereis(Runtime) do
      start_supervised!({Runtime, endpoint: "ws://127.0.0.1:3031/socket"})
    end

    :ok
  end

  test "local WebSocket session emits ready and dispatches requests" do
    assert {:ok, state} = Session.init(authentication: :local)
    assert_receive :send_ready
    assert {:push, {:text, ready_json}, state} = Session.handle_info(:send_ready, state)

    assert %{"type" => "event", "event" => "ready", "protocol_version" => 2} =
             Jason.decode!(ready_json)

    request = Jason.encode!(%{type: "request", id: "version", method: "server.version"})
    assert {:ok, state} = Session.handle_in({request, opcode: :text}, state)
    assert_receive {:response, "version", result}

    assert {:push, {:text, response_json}, _state} =
             Session.handle_info({:response, "version", result}, state)

    assert %{
             "type" => "response",
             "id" => "version",
             "result" => %{"version" => version}
           } = Jason.decode!(response_json)

    assert is_binary(version)
  end

  test "remote session requires the configured token before ready" do
    token = String.duplicate("a", 32)
    digest = :crypto.hash(:sha256, token)
    assert {:ok, state} = Session.init(authentication: :remote, token_digest: digest)
    assert_receive :send_authentication_required

    assert {:push, {:text, challenge_json}, state} =
             Session.handle_info(:send_authentication_required, state)

    assert %{"type" => "event", "event" => "authentication.required", "method" => "token"} =
             Jason.decode!(challenge_json)

    refute_receive :send_ready

    bad = Jason.encode!(%{type: "authenticate", token: "wrong"})

    assert {:stop, :normal, {1008, "authentication failed"}, ^state} =
             Session.handle_in({bad, opcode: :text}, state)

    good = Jason.encode!(%{type: "authenticate", token: token})
    assert {:ok, authenticated} = Session.handle_in({good, opcode: :text}, state)
    assert authenticated.authenticated?
    assert_receive :send_ready
  end

  test "scope filters roster events inside the WebSocket session" do
    assert {:ok, state} = Session.init(authentication: :local)

    scope =
      Jason.encode!(%{
        type: "request",
        id: "scope",
        method: "session.scope",
        params: %{root: "/work/one"}
      })

    assert {:reply, :ok, {:text, _response}, scoped} =
             Session.handle_in({scope, opcode: :text}, state)

    event = %{
      event: "agents.updated",
      agents: [
        %{id: "one", project_root: "/work/one"},
        %{id: "two", project_root: "/work/two"}
      ]
    }

    assert {:push, {:text, json}, _state} =
             Session.handle_info({:conversation_event, event}, scoped)

    assert %{"agents" => [%{"id" => "one"}]} = Jason.decode!(json)
  end

  @tag :tmp_dir
  test "Elixir gateway client authenticates and calls the real WebSocket handler", %{tmp_dir: tmp} do
    token = String.duplicate("b", 32)
    token_file = Path.join(tmp, "token")
    File.write!(token_file, token)

    bandit =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {Router, authentication: :remote, token_digest: :crypto.hash(:sha256, token)},
           ip: :loopback,
           port: 0,
           startup_log: false},
          id: :gateway_test_bandit
        )
      )

    assert {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    endpoint = "ws://127.0.0.1:#{port}/socket"

    assert {:ok, %{"version" => version}} =
             Brood.Server.GatewayClient.call(endpoint, token_file, "server.version")

    assert is_binary(version)
  end

  test "terminal_restart and terminal_installed events respect local visibility and skip initiator" do
    assert {:ok, initiator} = Session.init(authentication: :local)
    assert {:ok, peer} = Session.init(authentication: :local)
    token = String.duplicate("c", 32)

    assert {:ok, remote} =
             Session.init(authentication: :remote, token_digest: :crypto.hash(:sha256, token))

    restart_event = %{
      event: "terminal_restart",
      target: "/tmp/brood-dev/terminal-dev",
      source_connection_id: initiator.connection_id
    }

    # Initiating connection skips its own terminal_restart broadcast so it can finish restarting the daemon.
    assert {:ok, _} = Session.handle_info({:conversation_event, restart_event}, initiator)

    # Peer local session receives terminal_restart with source_connection_id stripped.
    assert {:push, {:text, peer_json}, _} =
             Session.handle_info({:conversation_event, restart_event}, peer)

    decoded_peer = Jason.decode!(peer_json)
    assert decoded_peer["type"] == "event"
    assert decoded_peer["event"] == "terminal_restart"
    assert decoded_peer["target"] == "/tmp/brood-dev/terminal-dev"
    refute Map.has_key?(decoded_peer, "source_connection_id")

    # Remote sessions never receive terminal_restart or terminal_installed.
    assert {:ok, _} = Session.handle_info({:conversation_event, restart_event}, remote)

    installed_event = %{
      event: "terminal_installed",
      terminal_installed: %{
        terminal_version: "v2.0.0",
        terminal_paths: ["/usr/local/bin/brood"],
        auto_restart: true
      }
    }

    assert {:ok, _} = Session.handle_info({:conversation_event, installed_event}, remote)

    assert {:push, {:text, installed_json}, _} =
             Session.handle_info({:conversation_event, installed_event}, peer)

    assert %{
             "event" => "terminal_installed",
             "terminal_installed" => %{"auto_restart" => true, "terminal_version" => "v2.0.0"}
           } = Jason.decode!(installed_json)
  end

  @tag :tmp_dir
  test "remote session rejects raw update frames and omits terminal_installed from ready", %{
    tmp_dir: tmp
  } do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")
    end)

    File.write!(
      Brood.Server.Update.installed_record_path(tmp),
      Jason.encode!(%{
        terminal_version: "v2.0.0",
        terminal_paths: ["/usr/local/bin/brood"],
        auto_restart: true,
        installed_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })
    )

    token = String.duplicate("d", 32)
    digest = :crypto.hash(:sha256, token)
    assert {:ok, remote} = Session.init(authentication: :remote, token_digest: digest)
    auth = Jason.encode!(%{type: "authenticate", token: token})
    assert {:ok, remote} = Session.handle_in({auth, opcode: :text}, remote)

    assert {:push, {:text, remote_ready_json}, remote} = Session.handle_info(:send_ready, remote)
    remote_ready = Jason.decode!(remote_ready_json)
    assert remote_ready["event"] == "ready"
    refute Map.has_key?(remote_ready, "terminal_installed")

    # Local sessions still receive terminal_installed in ready.
    assert {:ok, local} = Session.init(authentication: :local)
    assert {:push, {:text, local_ready_json}, _local} = Session.handle_info(:send_ready, local)
    local_ready = Jason.decode!(local_ready_json)
    assert local_ready["terminal_installed"]["terminal_version"] == "v2.0.0"

    # Remote raw update frame returns an error frame and never spawns Update.run.
    update_frame = Jason.encode!(%{type: "update", channel: "latest", restart_terminals: true})

    assert {:push, {:text, err_json}, _remote} =
             Session.handle_in({update_frame, opcode: :text}, remote)

    assert %{"type" => "error", "error" => "local connection required"} = Jason.decode!(err_json)
    refute_receive {:update_event, _}, 50
  end

  test "router serves JSON health check" do
    conn =
      Plug.Test.conn(:get, "/health")
      |> Router.call(Router.init(authentication: :local))

    assert conn.status == 200

    assert Plug.Conn.get_resp_header(conn, "content-type")
           |> Enum.any?(&String.starts_with?(&1, "application/json"))

    assert %{
             "status" => "ok",
             "protocol_version" => 2,
             "version" => version
           } = Jason.decode!(conn.resp_body)

    assert is_binary(version)
  end

  test "router returns 404 for root and unknown paths" do
    for path <- ["/", "/index.html", "/agents/example"] do
      conn =
        Plug.Test.conn(:get, path)
        |> Router.call(Router.init(authentication: :local))

      assert conn.status == 404
      assert conn.resp_body == "not found\n"
    end
  end

  test "router rejects a cross-origin WebSocket upgrade" do
    conn =
      Plug.Test.conn(:get, "/socket")
      |> Plug.Conn.put_req_header("origin", "https://attacker.example")
      |> Router.call(Router.init(authentication: :local))

    assert conn.status == 403
  end

  @tag :tmp_dir
  test "Runtime writes runtime.json on start and removes it on terminate", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    runtime_file = Path.join(tmp, "runtime.json")
    refute File.exists?(runtime_file)

    _pid =
      start_supervised!(
        Supervisor.child_spec(
          {Runtime, name: :lifecycle_runtime, endpoint: "ws://127.0.0.1:3999/socket"},
          id: :lifecycle_runtime
        )
      )

    assert File.exists?(runtime_file)

    runtime = runtime_file |> File.read!() |> Jason.decode!()
    assert runtime["endpoint"] == "ws://127.0.0.1:3999/socket"
    refute Map.has_key?(runtime, "web_url")

    stop_supervised(:lifecycle_runtime)
    refute File.exists?(runtime_file)
  end
end
