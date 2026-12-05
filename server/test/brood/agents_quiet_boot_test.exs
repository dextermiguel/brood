defmodule Brood.Server.AgentsQuietBootTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, ConversationStore, Soul}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
      restart_agents()
    end)

    :ok
  end

  @tag :tmp_dir
  test "boot inventories dormant agents without writing soul or markers until one wakes" do
    ids = ["dormant1", "dormant2", "dormant3"]
    Enum.each(ids, &plant_dormant/1)

    restart_agents()

    inventory = :sys.get_state(Agents).agents
    assert Map.keys(inventory) -- ids == []
    assert ids -- Map.keys(inventory) == []
    assert Enum.all?(Map.values(inventory), &is_nil/1)

    Enum.each(ids, fn id ->
      refute File.exists?(Soul.path(id))
      refute stored_has_project_root?(id)
    end)

    [woken | still] = ids
    assert {:ok, _turn} = Agents.submit(woken, "wake one dormant agent")
    assert is_pid(:sys.get_state(Agents).agents[woken])
    assert File.exists?(Soul.path(woken))
    assert stored_has_project_root?(woken)

    Enum.each(still, fn id ->
      refute File.exists?(Soul.path(id))
      refute stored_has_project_root?(id)
      assert is_nil(:sys.get_state(Agents).agents[id])
    end)

    on_exit(fn -> Agents.delete(woken) end)
  end

  @tag :tmp_dir
  test "empty inventory boots a single new agent" do
    restart_agents()

    agents = :sys.get_state(Agents).agents
    assert map_size(agents) == 1
    [{id, pid}] = Map.to_list(agents)
    assert is_binary(id)
    assert is_nil(pid)
  end

  defp plant_dormant(id) do
    :ok =
      AgentMetadata.save(id, %{
        id: id,
        name: "",
        permission_mode: "allow_all"
      })

    :ok = ConversationStore.append_message(%{role: "user", text: "planted #{id}"}, id)
  end

  defp stored_has_project_root?(id) do
    {:ok, contents} = File.read(AgentMetadata.path(id))
    {:ok, stored} = Jason.decode(contents)
    is_binary(stored["project_root"]) and stored["project_root"] != ""
  end

  defp restart_agents do
    _ = Supervisor.terminate_child(Brood.Server.Supervisor, Agents)
    {:ok, _} = Supervisor.restart_child(Brood.Server.Supervisor, Agents)
  end
end
