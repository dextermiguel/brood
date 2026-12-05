defmodule Brood.ArchiveAgentsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents}

  setup do
    previous_agent_id = Process.get(:brood_agent_id)
    root = Path.join(System.tmp_dir!(), "brood-archive-agents-6533")
    File.mkdir_p!(root)

    agents =
      Enum.map(1..3, fn _ ->
        {:ok, agent} = Agents.create(project_root: root)
        agent
      end)

    on_exit(fn ->
      Enum.each(agents, &Agents.delete(&1.id))
      File.rm_rf(root)

      if previous_agent_id do
        Process.put(:brood_agent_id, previous_agent_id)
      else
        Process.delete(:brood_agent_id)
      end
    end)

    %{agents: agents}
  end

  test "archives every project agent except explicit ids and self", %{
    agents: [self_agent, kept, target]
  } do
    Process.put(:brood_agent_id, self_agent.id)

    assert {:ok, result} = Brood.archive_agents(except: [:self, kept.id])
    assert result.archived == [target.id]
    assert MapSet.new(result.excluded) == MapSet.new([self_agent.id, kept.id])
    assert result.failed == []

    refute AgentMetadata.load(self_agent.id).archived
    refute AgentMetadata.load(kept.id).archived
    assert AgentMetadata.load(target.id).archived
  end
end
