# node-alpha: drives the scenario. Discovers node-beta over the mesh, dispatches
# to it by name, and waits for the reply to be pushed back into its own agent.
Code.require_file("mesh_e2e.exs", __DIR__)

MeshE2E.log("booted; mesh status: #{inspect(Brood.Server.Mesh.status())}")

{agent_id, pid} = MeshE2E.parked_agent!("alpha-driver", "drives the mesh e2e scenario")

status = MeshE2E.await_peer("node-beta")
MeshE2E.log("peers: #{inspect(status.peers)}")

# 1. Live roster sync: node-beta's agents appear with a routable address.
worker =
  MeshE2E.await("beta-worker in Brood.agents(cross_machine: true)", fn ->
    Brood.agents(cross_machine: true)
    |> Enum.find(&(&1[:remote] == true and &1[:name] == "beta-worker"))
    |> case do
      nil -> nil
      agent -> {:ok, agent}
    end
  end)

MeshE2E.log("discovered #{worker.address} (node=#{worker.node}, status=#{worker.status})")

if worker.address != "node-beta/#{worker.id}" do
  MeshE2E.fail("address was #{worker.address}")
end

# 2. The default roster must stay local even with a live mesh.
if Enum.any?(Brood.agents(), & &1[:remote]) do
  MeshE2E.fail("Brood.agents/0 leaked remote agents")
end

MeshE2E.log("ok: Brood.agents/0 is still local-only")

# 3. Cross-node dispatch, addressed by name rather than id.
case MeshE2E.send_as(agent_id, 8, "node-beta/beta-worker", "beta, report your status") do
  :ok -> MeshE2E.log("dispatched to node-beta/beta-worker")
  other -> MeshE2E.fail("dispatch failed: #{inspect(other)}")
end

# 4. The reply is pushed back into this daemon's own agent.
reply =
  MeshE2E.await("node-beta's reply to arrive here", fn ->
    case MeshE2E.received(pid, "beta reporting: all green") do
      nil -> nil
      item -> {:ok, item}
    end
  end)

MeshE2E.log("reply arrived from #{reply.sender} with #{reply.hops} hops left")

unless String.starts_with?(reply.sender, "node-beta/") do
  MeshE2E.fail("reply sender label was #{reply.sender}")
end

if reply.hops >= 8 do
  MeshE2E.fail("hop budget was not spent across the mesh: #{reply.hops}")
end

# 5. An unreachable node is an error, never a silent drop.
case MeshE2E.send_as(agent_id, 8, "node-nowhere/whoever", "into the void") do
  {:error, {:unknown_node, "node-nowhere"}} -> MeshE2E.log("ok: unknown node is refused")
  other -> MeshE2E.fail("expected unknown_node, got #{inspect(other)}")
end

# 6. Close the loop so node-beta can assert the round trip too.
case MeshE2E.send_as(agent_id, 8, reply.sender, "alpha got it") do
  :ok -> MeshE2E.log("acknowledged #{reply.sender}")
  other -> MeshE2E.fail("acknowledgement failed: #{inspect(other)}")
end

MeshE2E.log("final mesh: #{inspect(Brood.Server.Mesh.status().peers)}")
MeshE2E.pass()
