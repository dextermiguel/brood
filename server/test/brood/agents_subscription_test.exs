defmodule Brood.Server.AgentsSubscriptionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  test "subscription starts with an authoritative snapshot and spawn broadcasts durable topology" do
    assert :ok = Agents.subscribe(self())

    assert_receive {:conversation_event, %{event: "agents.updated", agents: initial_agents}},
                   1_000

    assert is_list(initial_agents)

    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_id} = Agents.spawn(parent.id, "report without doing external work")
    on_exit(fn -> Agents.delete(child_id) end)

    assert_spawn_topology(child_id, parent.id)
  end

  @tag :tmp_dir
  test "subscribe returns before a blocked roster snapshot is released", %{tmp_dir: tmp} do
    original = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)
    on_exit(fn -> System.put_env("BROOD_STATE_DIR", original) end)

    {:ok, agent} = Agents.create()
    {:ok, snapshot} = Agents.snapshot(agent.id)
    parent = self()

    fake =
      spawn(fn ->
        {:ok, _} = Registry.register(Brood.Server.AgentRegistry, agent.id, nil)
        send(parent, :bound)

        receive do
          {:"$gen_call", from, :snapshot} ->
            send(parent, {:summary_waiting, self()})

            receive do
              :release -> GenServer.reply(from, snapshot)
            end
        end
      end)

    assert_receive :bound, 1_000
    old_pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], fake) end)

    try do
      subscribe = Task.async(fn -> Agents.subscribe(parent) end)
      assert :ok = Task.await(subscribe, 1_000)
      assert_receive {:summary_waiting, ^fake}, 2_000
      send(fake, :release)

      assert_receive {:conversation_event, %{event: "agents.updated"}}, 2_000
    after
      send(fake, :release)

      if Process.alive?(fake) do
        ref = Process.monitor(fake)
        Process.exit(fake, :kill)
        assert_receive {:DOWN, ^ref, :process, ^fake, _}
      end

      :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], old_pid) end)
      Agents.delete(agent.id)
    end
  end

  defp assert_spawn_topology(child_id, parent_id) do
    receive do
      {:conversation_event, %{event: "agents.updated", agents: agents}} ->
        if Enum.any?(agents, fn agent ->
             agent.id == child_id and agent.parent_id == parent_id and agent.subagent
           end) do
          :ok
        else
          assert_spawn_topology(child_id, parent_id)
        end

      _other ->
        assert_spawn_topology(child_id, parent_id)
    after
      1_000 -> flunk("spawn topology snapshot was not broadcast")
    end
  end
end
