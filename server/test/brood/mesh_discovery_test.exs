defmodule Brood.Server.MeshDiscoveryTest do
  # Not async: drives the injected tailnet probe and mesh identity, both global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Brood.MeshTestPeer
  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.{Discovery, Roster}

  @token "mesh-discovery-token-0123456789"

  setup do
    previous_probe = Application.get_env(:brood_server, :tailscale_status)
    Mesh.reset()

    on_exit(fn ->
      if previous_probe,
        do: Application.put_env(:brood_server, :tailscale_status, previous_probe),
        else: Application.delete_env(:brood_server, :tailscale_status)

      Mesh.reset()
    end)

    :ok
  end

  defp tailnet(payload),
    do: Application.put_env(:brood_server, :tailscale_status, fn -> {:ok, payload} end)

  defp config(overrides \\ %{}) do
    Map.merge(
      %{
        token: @token,
        node_name: "node-alpha",
        port: 3032,
        listen_ip: "100.64.0.1",
        peers: [],
        discover_tailscale: true
      },
      overrides
    )
  end

  defp tailnet_with_peers(peers) do
    tailnet(%{
      "Self" => %{"DNSName" => "node-alpha.ts.net.", "TailscaleIPs" => ["100.64.0.1"]},
      "Peer" => peers
    })
  end

  describe "endpoint resolution" do
    test "dials every online tailnet peer on the mesh port" do
      tailnet_with_peers(%{
        "a" => %{
          "DNSName" => "node-beta.ts.net.",
          "Online" => true,
          "TailscaleIPs" => ["100.64.0.2"]
        },
        "b" => %{
          "DNSName" => "node-gamma.ts.net.",
          "Online" => true,
          "TailscaleIPs" => ["100.64.0.3"]
        }
      })

      Mesh.put_config(config())

      assert Discovery.desired_endpoints(config()) == [
               %{url: "ws://100.64.0.2:3032/mesh", source: "tailscale", node: "node-beta"},
               %{url: "ws://100.64.0.3:3032/mesh", source: "tailscale", node: "node-gamma"}
             ]
    end

    test "skips offline peers, which have no listener to reach" do
      tailnet_with_peers(%{
        "a" => %{
          "DNSName" => "asleep.ts.net.",
          "Online" => false,
          "TailscaleIPs" => ["100.64.0.9"]
        }
      })

      Mesh.put_config(config())
      assert Discovery.desired_endpoints(config()) == []
    end

    test "never dials itself, by node name or by its own addresses" do
      tailnet_with_peers(%{
        "self" => %{
          "DNSName" => "node-alpha.ts.net.",
          "Online" => true,
          "TailscaleIPs" => ["100.64.0.1"]
        }
      })

      Mesh.put_config(config())

      loopback = config(%{peers: ["127.0.0.1:3032", "localhost:3032", "100.64.0.1:3032"]})
      assert Discovery.desired_endpoints(loopback) == []
    end

    test "a configured peer on a different port is not confused with this node" do
      tailnet(%{"Self" => %{"TailscaleIPs" => ["100.64.0.1"]}})
      Mesh.put_config(config())

      resolved = Discovery.desired_endpoints(config(%{peers: ["127.0.0.1:4100"]}))
      assert resolved == [%{url: "ws://127.0.0.1:4100/mesh", source: "config", node: ""}]
    end

    test "discovery can be turned off, leaving only explicit peers" do
      tailnet_with_peers(%{
        "a" => %{
          "DNSName" => "node-beta.ts.net.",
          "Online" => true,
          "TailscaleIPs" => ["100.64.0.2"]
        }
      })

      Mesh.put_config(config())

      resolved =
        Discovery.desired_endpoints(
          config(%{discover_tailscale: false, peers: ["ws://node-delta:3032/mesh"]})
        )

      assert resolved == [%{url: "ws://node-delta:3032/mesh", source: "config", node: ""}]
    end

    test "a tailnet peer already named in peers is dialed once, not twice" do
      tailnet_with_peers(%{
        "a" => %{
          "DNSName" => "node-beta.ts.net.",
          "Online" => true,
          "TailscaleIPs" => ["100.64.0.2"]
        }
      })

      Mesh.put_config(config())
      resolved = Discovery.desired_endpoints(config(%{peers: ["100.64.0.2:3032"]}))

      assert Enum.map(resolved, & &1.url) == ["ws://100.64.0.2:3032/mesh"]
      assert Enum.map(resolved, & &1.source) == ["config"]
    end

    test "a tailnet that is down yields no peers instead of raising" do
      Application.put_env(:brood_server, :tailscale_status, fn -> :error end)
      Mesh.put_config(config())
      assert Discovery.desired_endpoints(config()) == []
    end
  end

  describe "dialing" do
    # One BEAM holds one mesh identity, so these cases prove the dialing
    # mechanics - real handshake, link registration, backoff survival - while
    # the two-node identity split is proven by the Docker end-to-end test.
    defp listener! do
      config = %{
        token: @token,
        node_name: "node-alpha",
        port: 0,
        listen_ip: "127.0.0.1",
        peers: [],
        discover_tailscale: false
      }

      start_supervised!({Mesh.Supervisor, config: config, discovery_interval: 0})
      port = Mesh.Supervisor.bound_port()
      assert is_integer(port) and port > 0
      port
    end

    test "a dialed peer handshakes and registers a live outbound link" do
      port = listener!()
      url = "ws://127.0.0.1:#{port}/mesh"

      {:ok, peer} = Mesh.Peer.start_link(url: url, token: @token, source: "config")
      on_exit(fn -> if Process.alive?(peer), do: Process.exit(peer, :shutdown) end)

      link =
        eventually(fn ->
          case Enum.find(Roster.links(), &(&1.pid == peer and &1.connected)) do
            nil -> nil
            link -> {:ok, link}
          end
        end)

      assert link.direction == :outbound
      assert link.address == url
      assert link.source == "config"
      assert Roster.connected?(link.node)
    end

    test "a dialed peer receives the listener's roster over the real socket" do
      {:ok, agent} = Brood.Server.Agents.create()
      on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

      port = listener!()

      {:ok, observer} = MeshTestPeer.start_link(port: port, token: @token)
      on_exit(fn -> Process.unlink(observer) end)
      assert {:ok, _welcome} = MeshTestPeer.handshake(observer, "node-observer", @token)

      assert_receive {:mesh_frame, %{"type" => "roster.snapshot", "agents" => agents}}, 3_000
      assert Enum.any?(agents, &(&1["id"] == agent.id))
    end

    test "a peer refused by the token keeps retrying rather than dying" do
      port = listener!()

      {:ok, peer} =
        Mesh.Peer.start_link(url: "ws://127.0.0.1:#{port}/mesh", token: "wrong", source: "config")

      on_exit(fn ->
        Process.unlink(peer)
        if Process.alive?(peer), do: Process.exit(peer, :kill)
      end)

      Process.sleep(400)
      assert Process.alive?(peer)
      refute Enum.any?(Roster.links(), &(&1.pid == peer and &1.connected))
    end

    test "a peer that vanishes is evicted and re-advertised as dialing" do
      port = listener!()
      url = "ws://127.0.0.1:#{port}/mesh"

      {:ok, peer} = Mesh.Peer.start_link(url: url, token: @token, source: "config")
      on_exit(fn -> if Process.alive?(peer), do: Process.exit(peer, :shutdown) end)

      link =
        eventually(fn ->
          case Enum.find(Roster.links(), &(&1.pid == peer and &1.connected)) do
            nil -> nil
            link -> {:ok, link}
          end
        end)

      :ok = Roster.put_remote_agents(link.node, [%{"id" => "r1", "name" => "beta-r1"}])
      assert Roster.remote_agents(link.node) != []

      # Tearing down only the listener - not the whole mesh - is what a
      # sleeping peer looks like from this side: the local roster process has
      # to survive and report the loss, not vanish with it.
      :ok = Supervisor.terminate_child(Mesh.Supervisor, :brood_mesh_listener)

      assert eventually(fn ->
               if Roster.remote_agents(link.node) == [], do: {:ok, :evicted}
             end)

      dialing =
        eventually(fn ->
          case Enum.find(Roster.links(), &(&1.pid == peer)) do
            %{connected: false} = link -> {:ok, link}
            _other -> nil
          end
        end)

      assert dialing.address == url
    end

    test "a peer dialed before its daemon exists connects when the daemon appears" do
      # The real sequence on two machines: whichever daemon starts first dials
      # a host that is not listening yet. If that first failure were terminal,
      # a laptop waking up would never rejoin the mesh until something else
      # restarted the link.
      port = free_port!()
      url = "ws://127.0.0.1:#{port}/mesh"

      {:ok, peer} = Mesh.Peer.start_link(url: url, token: @token, source: "config")

      on_exit(fn ->
        Process.unlink(peer)
        if Process.alive?(peer), do: Process.exit(peer, :kill)
      end)

      Process.sleep(200)
      refute Enum.any?(Roster.links(), &(&1.pid == peer and &1.connected))

      start_supervised!(
        {Mesh.Supervisor,
         config: %{
           token: @token,
           node_name: "node-alpha",
           port: port,
           listen_ip: "127.0.0.1",
           peers: [],
           discover_tailscale: false
         },
         discovery_interval: 0}
      )

      assert eventually(fn ->
               if Enum.any?(Roster.links(), &(&1.pid == peer and &1.connected)),
                 do: {:ok, :connected}
             end)
    end

    test "discovery re-dials a peer that died, without duplicating the link" do
      # A standalone mesh listener on its own port stands in for the remote
      # daemon: discovery correctly refuses to dial this node's own listener,
      # so the endpoint under test has to be a different one.
      remote =
        start_supervised!(
          {Bandit,
           plug: {Mesh.Router, token: @token},
           scheme: :http,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false},
          id: :remote_listener
        )

      {:ok, {_ip, remote_port}} = ThousandIsland.listener_info(remote)
      url = "ws://127.0.0.1:#{remote_port}/mesh"

      start_supervised!(
        {Mesh.Supervisor,
         config: %{
           token: @token,
           node_name: "node-alpha",
           port: free_port!(),
           listen_ip: "127.0.0.1",
           peers: [url],
           discover_tailscale: false
         },
         discovery_interval: 50}
      )

      first = await_single_outbound()
      assert first.address == url

      Process.exit(first.pid, :kill)

      second =
        eventually(fn ->
          case connected_outbound() do
            [link] when link.pid != first.pid -> {:ok, link}
            _other -> nil
          end
        end)

      assert second.address == url

      # Exactly one outbound link for one endpoint, however many times it has
      # been re-dialed: the peer is :temporary under its supervisor so only
      # discovery ever dials, and it dials each endpoint once.
      assert Roster.links()
             |> Enum.filter(&(&1.direction == :outbound))
             |> Enum.map(& &1.address) == [url]
    end

    test "a rejected dialer never reaches the listener's roster" do
      port = listener!()

      assert {:error, %WebSockex.RequestError{code: 401}} =
               MeshTestPeer.start_link(port: port, token: "wrong")

      assert Roster.connected_nodes() == []
      assert Roster.remote_agents() == []
    end
  end

  # A port that was just bound and released: the only way to hand a dialer an
  # address nothing is listening on yet and then start listening there.
  @tag timeout: 90_000
  test "a peer keeps dialing across a long outage and connects when the daemon returns" do
    # The sleep/wake case: the peer this daemon dials is gone for far longer
    # than several backoff steps. Giving up silently would leave a woken
    # laptop out of the mesh until something restarted the link by hand.
    port = free_port!()
    url = "ws://127.0.0.1:#{port}/mesh"

    {:ok, peer} = Mesh.Peer.start_link(url: url, token: @token, source: "config")

    on_exit(fn ->
      Process.unlink(peer)
      if Process.alive?(peer), do: Process.exit(peer, :kill)
    end)

    Process.sleep(8_000)
    assert Process.alive?(peer), "the peer gave up during the outage"
    refute Enum.any?(Roster.links(), &(&1.pid == peer and &1.connected))

    start_supervised!(
      {Mesh.Supervisor,
       config: %{
         token: @token,
         node_name: "node-alpha",
         port: port,
         listen_ip: "127.0.0.1",
         peers: [],
         discover_tailscale: false
       },
       discovery_interval: 0}
    )

    assert eventually(
             fn ->
               if Enum.any?(Roster.links(), &(&1.pid == peer and &1.connected)),
                 do: {:ok, :reconnected}
             end,
             40_000
           )
  end

  describe "reconnect backoff and log suppression" do
    test "exponentially backs off past 2^5, caps at max_backoff_ms, suppresses per-tick disconnect logs, and resets on reconnect" do
      # Bind a real TCP socket that accepts and immediately closes connections so we
      # can record the exact monotonic timestamps of every real Mesh.Peer dial attempt.
      {:ok, listen_sock} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listen_sock)
      parent = self()

      acceptor =
        spawn_link(fn ->
          accept_and_reject(listen_sock, parent)
        end)

      on_exit(fn ->
        if Process.alive?(acceptor), do: Process.exit(acceptor, :kill)
        :gen_tcp.close(listen_sock)
      end)

      url = "ws://127.0.0.1:#{port}/mesh"

      # With initial=5ms and max=320ms:
      # attempt 0: 5..10ms, 1: 10..15ms, 2: 20..25ms, 3: 40..45ms,
      # 4: 80..85ms, 5: 160..165ms, 6: 320..325ms (exceeds 2^5=32x initial!), 7: 320..325ms.
      {peer, outage_log} =
        capture_log([level: :debug], fn ->
          {:ok, peer} =
            Mesh.Peer.start_link(
              url: url,
              token: @token,
              source: "tailscale",
              node: "unreachable-phone",
              initial_backoff_ms: 5,
              max_backoff_ms: 320
            )

          send(parent, {:peer_pid, peer})

          # Collect 9 real dial timestamps (attempts 0..8 -> 8 backoff intervals).
          timestamps =
            for _ <- 1..9 do
              assert_receive {:dial_attempt, ts}, 3_000
              ts
            end

          send(parent, {:timestamps, timestamps})
        end)
        |> then(fn log ->
          assert_receive {:peer_pid, peer}, 1_000
          {peer, log}
        end)

      on_exit(fn ->
        Process.unlink(peer)
        if Process.alive?(peer), do: Process.exit(peer, :kill)
      end)

      assert_receive {:timestamps, timestamps}, 1_000

      intervals =
        timestamps
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [a, b] -> b - a end)

      # Early retries stay fast, later retries ramp well beyond 2^5 * initial (160ms),
      # and plateau near max_backoff_ms (320ms) instead of capping at 160ms.
      assert Enum.at(intervals, 0) < 100
      assert Enum.at(intervals, 5) >= 140
      assert Enum.at(intervals, 6) >= 280
      assert Enum.at(intervals, 7) >= 280

      # Only the initial disconnect and one max-backoff suppression notice are logged,
      # NOT one log line per failed reconnect attempt.
      disconnect_lines =
        outage_log
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, "#{url} disconnected, reconnecting in"))

      suppressed_lines =
        outage_log
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, "#{url} still unreachable after"))

      assert length(disconnect_lines) == 1
      assert length(suppressed_lines) == 1

      # Now replace the rejecting socket with a real Mesh listener on the same port:
      # the peer must reconnect, log recovery cleanly, and reset backoff/suppression.
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
      :ok = :gen_tcp.close(listen_sock)

      reconnect_log =
        capture_log([level: :debug], fn ->
          start_supervised!(
            {Mesh.Supervisor,
             config: %{
               token: @token,
               node_name: "node-alpha",
               port: port,
               listen_ip: "127.0.0.1",
               peers: [],
               discover_tailscale: false
             },
             discovery_interval: 0}
          )

          assert eventually(fn ->
                   if Enum.any?(Roster.links(), &(&1.pid == peer and &1.connected)),
                     do: {:ok, :reconnected}
                 end)
        end)

      assert reconnect_log =~ "#{url} reconnected after"

      # A subsequent disconnect after recovery logs once again (suppression state reset).
      second_disconnect_log =
        capture_log([level: :debug], fn ->
          :ok = Supervisor.terminate_child(Mesh.Supervisor, :brood_mesh_listener)

          assert eventually(fn ->
                   case Enum.find(Roster.links(), &(&1.pid == peer)) do
                     %{connected: false} -> {:ok, :disconnected}
                     _ -> nil
                   end
                 end)
        end)

      assert second_disconnect_log =~ "#{url} disconnected, reconnecting in"
    end

    test "discovery preserves backed-off peer processes across ticks and manual refreshes" do
      listen_port = free_port!()
      dead_port = free_port!()
      url = "ws://127.0.0.1:#{dead_port}/mesh"

      tailnet_with_peers(%{
        "phone" => %{
          "DNSName" => "phone.ts.net.",
          "Online" => true,
          "TailscaleIPs" => ["127.0.0.2"]
        }
      })

      start_supervised!(
        {Mesh.Supervisor,
         config: %{
           token: @token,
           node_name: "node-alpha",
           port: listen_port,
           listen_ip: "127.0.0.1",
           peers: [url],
           discover_tailscale: true
         },
         discovery_interval: 40}
      )

      initial_peers =
        eventually(fn ->
          links = Enum.filter(Roster.links(), &(&1.direction == :outbound))

          if length(links) == 2 do
            {:ok, Map.new(links, &{&1.address, &1.pid})}
          end
        end)

      # Let several discovery ticks fire and also invoke manual refreshes:
      # neither may tear down and respawn the backed-off Peer processes.
      Process.sleep(220)
      assert {:ok, _} = Discovery.refresh()
      assert {:ok, _} = Discovery.refresh()
      Process.sleep(100)

      after_peers =
        Roster.links()
        |> Enum.filter(&(&1.direction == :outbound))
        |> Map.new(&{&1.address, &1.pid})

      assert after_peers == initial_peers
      assert Enum.all?(Map.values(after_peers), &Process.alive?/1)
    end
  end

  defp accept_and_reject(listen_sock, parent) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, sock} ->
        send(parent, {:dial_attempt, System.monotonic_time(:millisecond)})
        :gen_tcp.close(sock)
        accept_and_reject(listen_sock, parent)

      {:error, :closed} ->
        :ok
    end
  end

  defp connected_outbound,
    do: Enum.filter(Roster.links(), &(&1.direction == :outbound and &1.connected))

  defp await_single_outbound do
    eventually(fn ->
      case connected_outbound() do
        [link] -> {:ok, link}
        _other -> nil
      end
    end)
  end

  defp free_port! do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  # Generous on purpose: a passing poll returns immediately, so the budget
  # only decides how much machine load a true result may be delayed by.
  defp eventually(fun, timeout \\ 15_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      {:ok, value} ->
        value

      other ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition never held; last value: #{inspect(other)}")
        else
          Process.sleep(25)
          poll(fun, deadline)
        end
    end
  end
end
