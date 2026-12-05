defmodule Brood.Server.SemanticStatusTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  @tag :tmp_dir
  test "status reflects relevance, not process liveness", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    _ = Agents.context(agent.id)

    # A live process with no work is idle, not "active".
    assert %{status: "idle"} = Enum.find(Agents.list(), &(&1.id == agent.id))

    # Marking the agent no longer relevant shows as inactive even though its
    # conversation process is still alive underneath.
    {:ok, _} = Agents.update_metadata(agent.id, %{archived: true})
    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.status == "inactive"
    refute is_nil(listed.pid)
  end

  @tag :tmp_dir
  test "peers cannot reach an archived agent; only the user reactivates it", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, sender} = Agents.create()
    {:ok, recipient} = Agents.create()
    on_exit(fn -> Agents.delete(sender.id) end)
    on_exit(fn -> Agents.delete(recipient.id) end)

    {:ok, _} = Agents.update_metadata(recipient.id, %{archived: true})
    assert %{status: "inactive"} = Enum.find(Agents.list(), &(&1.id == recipient.id))

    # A peer send bounces and leaves the agent archived.
    assert {:error, "agent is archived"} =
             Agents.send(sender.id, recipient.id, "are you there?", 0)

    assert %{status: "inactive", archived: true} =
             Enum.find(Agents.list(), &(&1.id == recipient.id))

    # A user message (the submit path) brings it back.
    Agents.submit(recipient.id, "picking this back up")
    listed = Enum.find(Agents.list(), &(&1.id == recipient.id))
    assert listed.status in ["idle", "running"]
    refute listed.archived
  end

  @tag :tmp_dir
  test "Brood.archive hides the agent from the routing registry", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    Process.put(:brood_agent_id, agent.id)
    assert Enum.any?(Brood.agents(), &(&1.id == agent.id))

    assert :ok = Brood.archive()

    # Gone from the registry entirely, but still listed for the terminal.
    refute Enum.any?(Brood.agents(), &(&1.id == agent.id))
    assert %{status: "inactive"} = Enum.find(Agents.list(), &(&1.id == agent.id))
  end

  @tag :tmp_dir
  test "Brood.archive/1 archives a superseded peer", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, successor} = Agents.create()
    {:ok, superseded} = Agents.create()
    on_exit(fn -> Agents.delete(successor.id) end)
    on_exit(fn -> Agents.delete(superseded.id) end)

    Process.put(:brood_agent_id, successor.id)
    assert :ok = Brood.archive(superseded.id)

    refute Enum.any?(Brood.agents(), &(&1.id == superseded.id))
    assert Enum.any?(Brood.agents(), &(&1.id == successor.id))
  end
end
