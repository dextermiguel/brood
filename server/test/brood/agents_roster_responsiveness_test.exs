defmodule Brood.Server.AgentsRosterResponsivenessTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  @tag :tmp_dir
  test "slow roster summaries do not block capacity or creation", %{tmp_dir: tmp} do
    original = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)
    on_exit(fn -> System.put_env("BROOD_STATE_DIR", original) end)

    {:ok, agent} = Agents.create()
    {:ok, snapshot} = Agents.snapshot(agent.id)
    parent = self()

    fake =
      spawn(fn ->
        receive do
          {:"$gen_call", from, :snapshot} ->
            send(parent, {:summary_waiting, self()})

            receive do
              :release -> GenServer.reply(from, snapshot)
            end
        end
      end)

    old_pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], fake) end)

    try do
      request =
        Task.async(fn ->
          Agents.list()
        end)

      assert_receive {:summary_waiting, ^fake}, 2_000
      capacity = Task.async(fn -> Agents.capacity() end)
      assert %{limit: _, live: _} = Task.await(capacity, 1_000)
      creation = Task.async(fn -> Agents.create() end)
      assert {:ok, created} = Task.await(creation, 1_000)
      Agents.delete(created.id)
      send(fake, :release)

      assert Enum.any?(Task.await(request), &(&1.id == agent.id))
    after
      send(fake, :release)
      :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], old_pid) end)
      Agents.delete(agent.id)
    end
  end
end
