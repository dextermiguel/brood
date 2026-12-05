defmodule Brood.PromptRosterTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, ConversationStore, Prompt}

  test "a created named agent in the same project appears in the runtime roster" do
    root = unique_root()
    {:ok, agent} = Agents.create(project_root: root)
    on_exit(fn -> Agents.delete(agent.id) end)

    name = unique_name("alpha")
    {:ok, _} = Agents.update_metadata(agent.id, %{name: name, description: "Self"})

    names = roster_names(runtime_context(root, agent.id))
    assert name in names
  end

  test "an archived named agent does not appear in the runtime roster" do
    root = unique_root()
    {:ok, live} = Agents.create(project_root: root)
    {:ok, filed} = Agents.create(project_root: root)

    on_exit(fn ->
      Agents.delete(live.id)
      Agents.delete(filed.id)
    end)

    live_name = unique_name("live")
    filed_name = unique_name("filed")
    {:ok, _} = Agents.update_metadata(live.id, %{name: live_name, description: "Live"})

    {:ok, _} =
      Agents.update_metadata(filed.id, %{name: filed_name, description: "Filed", archived: true})

    names = roster_names(runtime_context(root, live.id))
    assert live_name in names
    refute filed_name in names
  end

  test "directories under agents that are not in inventory do not appear in the runtime roster" do
    root = unique_root()
    {:ok, agent} = Agents.create(project_root: root)
    on_exit(fn -> Agents.delete(agent.id) end)

    live_name = unique_name("kept")
    {:ok, _} = Agents.update_metadata(agent.id, %{name: live_name, description: "Kept"})

    orphan_id = "roster-orphan-#{System.unique_integer([:positive])}"
    orphan_name = unique_name("ghost")

    :ok =
      AgentMetadata.create(orphan_id, %{
        name: orphan_name,
        description: "Ghost",
        project_root: root
      })

    path = ConversationStore.path(orphan_id)
    File.mkdir_p!(Path.dirname(path))
    File.touch!(path)

    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(orphan_id))) end)

    assert orphan_id in ConversationStore.agent_ids()

    names = roster_names(runtime_context(root, agent.id))
    assert live_name in names
    refute orphan_name in names
  end

  test "Agents.list still includes archived agents" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    {:ok, _} = Agents.update_metadata(agent.id, %{archived: true})
    id = agent.id
    assert %{id: ^id, archived: true} = Enum.find(Agents.list(), &(&1.id == id))
  end

  test "compose loads named agents from inventory when agents are omitted" do
    root = unique_root()
    {:ok, self_agent} = Agents.create(project_root: root)
    {:ok, peer} = Agents.create(project_root: root)
    {:ok, unnamed} = Agents.create(project_root: root)

    on_exit(fn ->
      Enum.each([self_agent, peer, unnamed], &Agents.delete(&1.id))
    end)

    self_name = unique_name("disk-alpha")
    peer_name = unique_name("disk-zeta")
    {:ok, _} = Agents.update_metadata(self_agent.id, %{name: self_name, description: "Self"})
    {:ok, _} = Agents.update_metadata(peer.id, %{name: peer_name, description: "Peer"})
    {:ok, _} = Agents.close(peer.id)

    names = roster_names(runtime_context(root, self_agent.id))
    assert self_name in names
    refute peer_name in names
    refute unnamed.id in names
  end

  defp runtime_context(root, agent_id) do
    Prompt.runtime_context(
      project_root: root,
      agent_id: agent_id,
      skills: [],
      templates: [],
      mcp: []
    )
  end

  defp roster_names(runtime) do
    case String.split(runtime, "## Named roster\n", parts: 2) do
      [_, rest] ->
        rest
        |> String.split("\n")
        |> Enum.map(&roster_line_name/1)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp roster_line_name("- " <> rest) do
    case String.split(rest, " (", parts: 2) do
      [name, _] -> name
      _ -> nil
    end
  end

  defp roster_line_name(_), do: nil

  defp unique_root do
    root = Path.join(System.tmp_dir!(), "prompt-roster-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp unique_name(prefix) do
    "#{prefix}-#{System.unique_integer([:positive])}"
  end
end
