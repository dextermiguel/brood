# node-beta: hosts the agent node-alpha dispatches to, and replies to whatever
# address the message arrived from. It never learns node-alpha's address from
# configuration here - only from the `[from: ...]` label on the message.
Code.require_file("mesh_e2e.exs", __DIR__)

MeshE2E.log("booted; mesh status: #{inspect(Brood.Server.Mesh.status())}")

{agent_id, pid} = MeshE2E.parked_agent!("beta-worker", "answers cross-node dispatches")

status = MeshE2E.await_peer("node-alpha")
MeshE2E.log("peers: #{inspect(status.peers)}")

driver =
  MeshE2E.await("alpha-driver in node-alpha's roster over the mesh", fn ->
    Brood.agents(node: "node-alpha")
    |> Enum.find(&(&1[:remote] == true and &1[:name] == "alpha-driver"))
    |> case do
      nil -> nil
      agent -> {:ok, agent}
    end
  end)

MeshE2E.log("discovered #{driver.address} (node=#{driver.node}, status=#{driver.status})")

if Enum.any?(Brood.agents(node: "node-alpha"), &(&1[:remote] != true)) do
  MeshE2E.fail("node: leaked this node's own agents")
end

MeshE2E.log("ok: Brood.agents(node:) returned only node-alpha's agents")

item =
  MeshE2E.await("a cross-node dispatch from node-alpha", fn ->
    case MeshE2E.received(pid, "beta, report your status") do
      nil -> nil
      item -> {:ok, item}
    end
  end)

MeshE2E.log("received from #{item.sender} with #{item.hops} hops left")

unless String.starts_with?(item.sender, "node-alpha/") do
  MeshE2E.fail("sender label was #{item.sender}, expected node-alpha/<id>")
end

# The whole point: replying to the label the message carried routes back over
# the mesh with no addressing knowledge of its own.
case MeshE2E.send_as(agent_id, item.hops, item.sender, "beta reporting: all green") do
  :ok -> MeshE2E.log("replied to #{item.sender}")
  other -> MeshE2E.fail("reply failed: #{inspect(other)}")
end

MeshE2E.await("node-alpha to acknowledge the reply", fn ->
  case MeshE2E.received(pid, "alpha got it") do
    nil -> nil
    _item -> {:ok, :acknowledged}
  end
end)

MeshE2E.log("final mesh: #{inspect(Brood.Server.Mesh.status().peers)}")
MeshE2E.pass()
