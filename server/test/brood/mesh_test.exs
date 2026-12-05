defmodule Brood.Server.MeshTest do
  # Not async: starts a real mesh listener and drives VM-global mesh identity.
  use ExUnit.Case, async: false

  alias Brood.MeshTestPeer
  alias Brood.Server.{AgentMetadata, Agents}
  alias Brood.Server.Conversation.Inbox
  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.{Protocol, Roster, Router}

  @token "mesh-test-token-0123456789abcdef"
  @remote_node "node-beta"

  setup do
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

    on_exit(fn -> Mesh.reset() end)

    %{port: port}
  end

  defp connect!(port, token \\ @token) do
    {:ok, peer} = MeshTestPeer.start_link(port: port, token: token)
    peer
  end

  defp handshaken!(port) do
    peer = connect!(port)

    assert {:ok, %{"node_name" => "node-alpha"}} =
             MeshTestPeer.handshake(peer, @remote_node, @token)

    peer
  end

  defp remote_summary(id, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "name" => "beta-" <> id,
        "description" => "a remote worker",
        "status" => "idle",
        "project_root" => "/work",
        "archived" => false
      },
      attrs
    )
  end

  defp publish_roster(peer, agents) do
    :ok =
      MeshTestPeer.send_frame(peer, %{
        type: "roster.snapshot",
        node_name: @remote_node,
        agents: agents
      })
  end

  # Roster writes land through a GenServer call from the socket process, so a
  # test observes them by polling the public table rather than sleeping.
  # Generous on purpose: a passing poll returns immediately, so the budget
  # only decides how much machine load a true result may be delayed by.
  defp eventually(fun, timeout \\ 15_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    eventually(fun, deadline, nil)
  end

  defp eventually(fun, deadline, _last) do
    case fun.() do
      {:ok, value} ->
        value

      other ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition never held; last value: #{inspect(other)}")
        else
          Process.sleep(25)
          eventually(fun, deadline, other)
        end
    end
  end

  defp local_agent!(attrs \\ %{}) do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    if map_size(attrs) > 0, do: :ok = AgentMetadata.update(agent.id, attrs)
    # Materialize the conversation so the recipient is live, then park it as
    # busy: an idle recipient would commit the delivery and start inference,
    # which the test suite forbids. Busy delivery still proves routing, the
    # sender label, and the hop budget the message arrived with.
    _ = Agents.context(agent.id)
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &Map.put(&1, :task, :running))
    {agent, pid}
  end

  # A peer that vanishes without a close frame - a closed laptop lid, a
  # dropped tailnet - is the case the mesh has to survive, so the socket is
  # killed outright rather than shut down politely.
  defp vanish!(peer) do
    Process.unlink(peer)
    ref = Process.monitor(peer)
    Process.exit(peer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^peer, _reason}, 2_000
    :ok
  end

  defp steered(pid) do
    case :sys.get_state(pid).steer_queue do
      [item | _rest] -> {:ok, item}
      [] -> :empty
    end
  end

  describe "listener authentication" do
    test "a dialer with no mesh token is refused before any frame", %{port: port} do
      assert {:error, %WebSockex.RequestError{code: 401}} =
               MeshTestPeer.start_link(port: port, token: nil)
    end

    test "a dialer with the wrong mesh token is refused", %{port: port} do
      assert {:error, %WebSockex.RequestError{code: 401}} =
               MeshTestPeer.start_link(port: port, token: "not-the-token")
    end

    test "a token of the right length but wrong bytes is still refused", %{port: port} do
      forged = String.duplicate("x", byte_size(@token))

      assert {:error, %WebSockex.RequestError{code: 401}} =
               MeshTestPeer.start_link(port: port, token: forged)
    end

    test "a hello frame carrying a bad token closes the socket", %{port: port} do
      peer = connect!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{type: "hello", node_name: @remote_node, token: "nope"})

      assert_receive {:mesh_peer_disconnected, _status}, 2_000
      refute_received {:mesh_frame, %{"type" => "welcome"}}
      assert Roster.connected_nodes() == []
    end

    test "a frame before the handshake is refused", %{port: port} do
      peer = connect!(port)
      publish_roster(peer, [remote_summary("sneaky")])

      assert_receive {:mesh_peer_disconnected, _status}, 2_000
      assert Roster.remote_agents() == []
    end

    test "an unnamed peer cannot join, because addresses need a node name", %{port: port} do
      peer = connect!(port)
      :ok = MeshTestPeer.send_frame(peer, %{type: "hello", node_name: "   ", token: @token})

      assert_receive {:mesh_peer_disconnected, _status}, 2_000
      assert Roster.connected_nodes() == []
    end

    test "health answers anonymously but identifies the node only to the token", %{port: port} do
      anonymous = Req.get!("http://127.0.0.1:#{port}/mesh/health", retry: false)
      assert anonymous.status == 200
      assert anonymous.body["status"] == "ok"
      refute Map.has_key?(anonymous.body, "node_name")

      authenticated =
        Req.get!("http://127.0.0.1:#{port}/mesh/health",
          headers: [{Router.token_header(), @token}],
          retry: false
        )

      assert authenticated.body["node_name"] == "node-alpha"
      assert authenticated.body["version"] == Protocol.version()
    end
  end

  describe "roster synchronization" do
    test "a peer's published agents become routable remote entries", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1"), remote_summary("r2")])

      agents =
        eventually(fn ->
          if length(Roster.remote_agents()) == 2, do: {:ok, Roster.remote_agents()}
        end)

      assert Enum.map(agents, & &1.id) == ["r1", "r2"]
      assert Enum.all?(agents, &(&1.node == @remote_node))
      assert Enum.all?(agents, & &1.remote)
      assert Enum.map(agents, & &1.address) == ["node-beta/r1", "node-beta/r2"]
    end

    test "a later snapshot replaces the previous one rather than accumulating", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1"), remote_summary("r2")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 2, do: {:ok, :ready} end)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "roster.updated",
          node_name: @remote_node,
          agents: [remote_summary("r2")]
        })

      agents =
        eventually(fn ->
          if length(Roster.remote_agents()) == 1, do: {:ok, Roster.remote_agents()}
        end)

      assert Enum.map(agents, & &1.id) == ["r2"]
    end

    test "a connecting peer is handed this node's roster without being asked", %{port: port} do
      {agent, _pid} = local_agent!()
      _peer = handshaken!(port)

      assert_receive {:mesh_frame,
                      %{
                        "type" => "roster.snapshot",
                        "node_name" => "node-alpha",
                        "agents" => agents
                      }},
                     3_000

      assert Enum.any?(agents, &(&1["id"] == agent.id))
    end

    test "a local roster change is pushed to every live peer", %{port: port} do
      _peer = handshaken!(port)
      assert_receive {:mesh_frame, %{"type" => "roster.snapshot"}}, 3_000

      {agent, _pid} = local_agent!()

      assert_eventually_frame(fn
        %{"type" => "roster.updated", "agents" => agents} ->
          Enum.any?(agents, &(&1["id"] == agent.id))

        _frame ->
          false
      end)
    end

    test "a roster frame carries only the routing registry, never transcripts", %{port: port} do
      {_agent, _pid} = local_agent!()
      _peer = handshaken!(port)

      assert_receive {:mesh_frame, %{"type" => "roster.snapshot", "agents" => [summary | _]}},
                     3_000

      assert Map.keys(summary) |> Enum.sort() ==
               ["archived", "description", "id", "name", "project_root", "status"]
    end

    test "a disconnecting peer's agents are evicted at once", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      vanish!(peer)

      _ = eventually(fn -> if Roster.remote_agents() == [], do: {:ok, :evicted} end)
      assert Roster.connected_nodes() == []
    end

    test "peer connection and disconnection broadcast mesh.changed to sessions", %{port: port} do
      :ok = Agents.subscribe(self())
      assert_receive {:conversation_event, %{event: "agents.updated"}}, 3_000

      peer = handshaken!(port)

      connected =
        assert_mesh_changed(fn mesh ->
          Enum.any?(mesh.peers, &(&1.node == @remote_node and &1.connected))
        end)

      assert connected.enabled
      assert connected.node_name == "node-alpha"

      vanish!(peer)
      assert_mesh_changed(fn mesh -> mesh.peers == [] end)
    end
  end

  describe "Brood.agents/1 discovery" do
    test "the default roster stays local even with a connected peer", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      refute Enum.any?(Brood.agents(), &(&1[:remote] == true))
      refute Enum.any?(Brood.agents(cross_project: true), &(&1[:remote] == true))
    end

    test "cross_machine: true adds remote agents with their node and address", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      remote = Enum.filter(Brood.agents(cross_machine: true), & &1[:remote])
      assert [%{id: "r1", node: @remote_node, address: "node-beta/r1"}] = remote
    end

    test "node: scopes discovery to one machine and implies cross_machine", %{port: port} do
      {local, _pid} = local_agent!()
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      # Naming a node means only that node: mixing the caller's own roster in
      # would make `node:` useless for addressing.
      assert Enum.map(Brood.agents(node: @remote_node), & &1.id) == ["r1"]
      assert Brood.agents(node: "node-gamma") == []

      assert Enum.any?(Brood.agents(node: "node-alpha"), &(&1.id == local.id))
      refute Enum.any?(Brood.agents(node: "node-alpha"), & &1[:remote])
    end

    test "archived remote agents are hidden unless asked for", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1", %{"archived" => true})])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      refute Enum.any?(Brood.agents(cross_machine: true), &(&1[:id] == "r1"))

      assert Enum.any?(
               Brood.agents(cross_machine: true, include_archived: true),
               &(&1[:id] == "r1")
             )
    end
  end

  describe "inbound cross-node dispatch" do
    test "a remote agent.send reaches a local agent by id", %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{agent.id}",
          text: "ship the mesh",
          hops: 5
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)
      assert item.text == "ship the mesh"
      assert item.sender == "node-beta/r1"
      assert item.hops == 5
    end

    test "a remote agent.send reaches a local agent by its exact name", %{port: port} do
      name = "mesh-target-#{System.unique_integer([:positive])}"
      {_agent, pid} = local_agent!(%{name: name, description: "mesh test target"})
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{name}",
          text: "by name",
          hops: 3
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)
      assert item.text == "by name"
      assert item.sender == "node-beta/r1"
    end

    test "the sender label names the socket's node, not the one the frame claims",
         %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "node-impersonated/r9",
          target: "node-alpha/#{agent.id}",
          text: "who sent this",
          hops: 4
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)
      assert item.sender == "node-beta/r9"
    end

    test "an unknown target delivers nothing and leaves the link up", %{port: port} do
      {_agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/does-not-exist",
          text: "nowhere",
          hops: 5
        })

      # The link must stay usable: a later well-formed frame still lands.
      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      assert steered(pid) == :empty
      refute_received {:mesh_peer_disconnected, _status}
    end

    test "a frame addressed to a third node is refused, so the mesh never transits",
         %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-gamma/#{agent.id}",
          text: "not for us",
          hops: 5
        })

      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)
      assert steered(pid) == :empty
    end

    test "an archived local agent is not reachable over the mesh", %{port: port} do
      name = "mesh-archived-#{System.unique_integer([:positive])}"
      {_agent, pid} = local_agent!(%{name: name, description: "archived target", archived: true})
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{name}",
          text: "wake up",
          hops: 5
        })

      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)
      assert steered(pid) == :empty
    end

    test "an inflated hop budget is clamped to this daemon's own maximum", %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{agent.id}",
          text: "refill my budget",
          hops: 9_999
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)
      assert item.hops == Protocol.max_hops()
    end

    test "an exhausted hop budget arrives exhausted and tells the agent not to forward",
         %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{agent.id}",
          text: "last hop",
          hops: 0
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)
      assert item.hops == 0
      assert Inbox.to_message(item).text =~ "Hop limit reached"
    end

    test "a negative hop count cannot read as budget remaining", %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{agent.id}",
          text: "negative",
          hops: -7
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)
      assert item.hops == 0
    end

    test "an unknown frame type is ignored without dropping the link", %{port: port} do
      peer = handshaken!(port)
      :ok = MeshTestPeer.send_frame(peer, %{type: "from.the.future", payload: %{}})

      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)
      refute_received {:mesh_peer_disconnected, _status}
    end
  end

  describe "outbound cross-node dispatch" do
    test "Brood.send to a node address routes a frame to that peer", %{port: port} do
      {agent, _pid} = local_agent!()
      peer = handshaken!(port)
      _ = eventually(fn -> if Roster.connected?(@remote_node), do: {:ok, :ready} end)
      publish_roster(peer, [remote_summary("r1")])

      Process.put(:brood_agent_id, agent.id)
      Process.put(:brood_hops, 8)

      assert :ok = Brood.send("#{@remote_node}/r1", "work on the mesh")

      assert_eventually_frame(fn
        %{"type" => "agent.send"} = frame ->
          frame["target"] == "node-beta/r1" and frame["text"] == "work on the mesh" and
            frame["from"] == "node-alpha/#{agent.id}" and frame["hops"] == 7

        _frame ->
          false
      end)
    end

    test "a reply to the address a mesh message arrived from routes back", %{port: port} do
      {agent, pid} = local_agent!()
      peer = handshaken!(port)

      :ok =
        MeshTestPeer.send_frame(peer, %{
          type: "agent.send",
          from: "#{@remote_node}/r1",
          target: "node-alpha/#{agent.id}",
          text: "status?",
          hops: 4
        })

      item = eventually(fn -> with {:ok, item} <- steered(pid), do: {:ok, item} end)

      # The recipient replies to exactly the label it was handed, with no
      # knowledge of mesh plumbing: that round trip is the whole feature.
      Process.put(:brood_agent_id, agent.id)
      Process.put(:brood_hops, item.hops)
      assert :ok = Brood.send(item.sender, "green")

      assert_eventually_frame(fn
        %{"type" => "agent.send"} = frame ->
          frame["target"] == "node-beta/r1" and frame["text"] == "green" and
            frame["from"] == "node-alpha/#{agent.id}" and frame["hops"] == 3

        _frame ->
          false
      end)
    end

    test "a cross-node reply cannot refill the hop budget", %{port: port} do
      {agent, _pid} = local_agent!()
      _peer = handshaken!(port)
      _ = eventually(fn -> if Roster.connected?(@remote_node), do: {:ok, :ready} end)

      Process.put(:brood_agent_id, agent.id)
      Process.put(:brood_hops, 0)
      assert :ok = Brood.send("#{@remote_node}/r1", "no budget left")

      assert_eventually_frame(fn
        %{"type" => "agent.send"} = frame -> frame["hops"] == 0
        _frame -> false
      end)
    end

    test "a send to an unconnected node errors rather than silently vanishing", %{port: port} do
      {agent, _pid} = local_agent!()
      _peer = handshaken!(port)

      Process.put(:brood_agent_id, agent.id)
      Process.put(:brood_hops, 8)

      assert {:error, {:unknown_node, "node-gamma"}} = Brood.send("node-gamma/r1", "hello")
    end

    test "an address naming this very node is delivered locally, not over a socket",
         %{port: port} do
      {sender, _sender_pid} = local_agent!()
      {target, target_pid} = local_agent!()
      _peer = handshaken!(port)

      Process.put(:brood_agent_id, sender.id)
      Process.put(:brood_hops, 8)

      assert :ok = Brood.send("node-alpha/#{target.id}", "same machine")

      item = eventually(fn -> with {:ok, item} <- steered(target_pid), do: {:ok, item} end)
      assert item.sender == sender.id
      refute_received {:mesh_frame, %{"type" => "agent.send"}}
    end
  end

  describe "mesh.status" do
    test "reports local identity, peers, and remote agents in one payload", %{port: port} do
      peer = handshaken!(port)
      publish_roster(peer, [remote_summary("r1")])
      _ = eventually(fn -> if length(Roster.remote_agents()) == 1, do: {:ok, :ready} end)

      status = Mesh.status()
      assert status.enabled
      assert status.node_name == "node-alpha"
      assert status.listen == "127.0.0.1:#{port}"
      assert [%{node: @remote_node, connected: true, source: "inbound"}] = status.peers
      assert [%{id: "r1", address: "node-beta/r1", node: @remote_node}] = status.remote_agents
    end

    test "the gateway method returns the same payload the event carries", %{port: port} do
      _peer = handshaken!(port)
      _ = eventually(fn -> if Roster.connected?(@remote_node), do: {:ok, :ready} end)

      dispatched =
        Brood.Server.Dispatch.handle(%{"id" => "m1", "method" => "mesh.status"}, nil)

      assert dispatched.node_name == "node-alpha"
      assert Enum.map(dispatched.peers, & &1.node) == [@remote_node]
      assert dispatched == Mesh.status()
    end
  end

  # Drain mesh frames until one satisfies `match?`, so an unrelated roster
  # push cannot make an assertion flap.
  defp assert_eventually_frame(match?, timeout \\ 4_000) do
    receive do
      {:mesh_frame, frame} ->
        if match?.(frame), do: frame, else: assert_eventually_frame(match?, timeout)
    after
      timeout -> flunk("no mesh frame matched within #{timeout}ms")
    end
  end

  defp assert_mesh_changed(match?, timeout \\ 4_000) do
    receive do
      {:conversation_event, %{event: "mesh.changed", mesh: mesh}} ->
        if match?.(mesh), do: mesh, else: assert_mesh_changed(match?, timeout)

      {:conversation_event, _other} ->
        assert_mesh_changed(match?, timeout)
    after
      timeout -> flunk("no mesh.changed event matched within #{timeout}ms")
    end
  end
end
