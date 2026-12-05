defmodule Brood.Server.LazyAgentTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentWorker, Agents, Soul}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "Agents.create invents an agent without starting processes until work arrives" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    # Agent ID is allocated and metadata exists
    assert is_binary(agent.id)
    assert agent.status == "idle"
    assert File.exists?(Soul.path(agent.id))
    assert File.exists?(AgentMetadata.path(agent.id))

    # No BEAM processes have been started
    assert is_nil(AgentWorker.whereis(agent.id))
    assert is_nil(AgentWorker.conversation_pid(agent.id))
    assert is_nil(AgentWorker.repl_pid(agent.id))

    # Agents.snapshot returns a valid conversation snapshot without booting processes
    assert {:ok, snapshot} = Agents.snapshot(agent.id)
    assert snapshot.agent_id == agent.id
    assert snapshot.status == "idle"
    assert snapshot.messages == []
    assert is_nil(AgentWorker.whereis(agent.id))

    # Agents.snapshot_and_mark_read on empty agent does not boot processes
    assert {:ok, _conv} = Agents.snapshot_and_mark_read(agent.id)
    assert is_nil(AgentWorker.whereis(agent.id))

    # Submitting work wakes AgentWorker and Conversation on demand
    {:ok, _turn} = Agents.submit(agent.id, "Hello lazy agent")
    assert is_pid(AgentWorker.whereis(agent.id))
    assert is_pid(AgentWorker.conversation_pid(agent.id))
  end
end
