defmodule MeshE2E do
  @moduledoc "Shared helpers for the two-daemon mesh end-to-end scenario."

  def log(message), do: IO.puts("E2E[#{node_name()}] #{message}")

  def node_name, do: Brood.Server.Mesh.node_name()

  def fail(message) do
    IO.puts("E2E RESULT: FAIL - #{message}")
    raise "mesh e2e failed: #{message}"
  end

  def pass, do: IO.puts("E2E RESULT: PASS")

  @doc "Poll until `fun` returns {:ok, value}, else fail the scenario."
  def await(label, fun, timeout \\ 90_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(label, fun, deadline)
  end

  defp poll(label, fun, deadline) do
    case fun.() do
      {:ok, value} ->
        log("ok: #{label}")
        value

      _other ->
        if System.monotonic_time(:millisecond) >= deadline do
          fail("timed out waiting for #{label}")
        else
          Process.sleep(250)
          poll(label, fun, deadline)
        end
    end
  end

  @doc """
  An agent that is live but parked, so a delivered message lands in its steer
  queue instead of starting a provider turn this container has no credential
  for. The mesh path under test ends at delivery; inference is not part of it.
  """
  def parked_agent!(name, description) do
    {:ok, agent} = Brood.Server.Agents.create()

    # Through Agents, not AgentMetadata: identity has to reach the roster
    # broadcast, which is what pushes the renamed agent out over the mesh.
    {:ok, _summary} =
      Brood.Server.Agents.update_metadata(agent.id, %{name: name, description: description})

    _ = Brood.Server.Agents.context(agent.id)
    [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, agent.id)
    :sys.replace_state(pid, &Map.put(&1, :task, :running))
    log("agent #{name} is #{agent.id}")
    {agent.id, pid}
  end

  def steer_queue(pid), do: :sys.get_state(pid).steer_queue

  def received(pid, text), do: Enum.find(steer_queue(pid), &(&1.text == text))

  @doc "Send as `agent_id` with a hop budget, the way an agent REPL would."
  def send_as(agent_id, hops, target, text) do
    Process.put(:brood_agent_id, agent_id)
    Process.put(:brood_hops, hops)
    Brood.send(target, text)
  end

  @doc "Wait until a named node has a live mesh link and report its peers."
  def await_peer(node) do
    await("a live mesh link to #{node}", fn ->
      if Brood.Server.Mesh.Roster.connected?(node), do: {:ok, Brood.Server.Mesh.status()}
    end)
  end
end
