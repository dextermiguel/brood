defmodule Brood.Server.AgentLifecycleMetadataTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents}

  @tag :tmp_dir
  test "pinned and archived survive metadata reload and appear in update/list summaries", %{
    tmp_dir: tmp
  } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    agent_id = agent.id

    assert %{pinned: false, archived: false} = Enum.find(Agents.list(), &(&1.id == agent_id))

    assert {:ok, updated} =
             Agents.update_metadata(agent_id, %{pinned: true, archived: true})

    assert %{id: ^agent_id, pinned: true, archived: true} = updated
    assert %{pinned: true, archived: true} = AgentMetadata.load(agent.id)

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert %{pinned: true, archived: true} = listed

    assert {:ok, closed} = Agents.close(agent.id)
    assert %{pinned: true, archived: true, status: "inactive"} = closed
  end

  @tag :tmp_dir
  test "a model switch changes only the chosen agent; defaults seed new agents", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, chosen} = Agents.create()
    {:ok, other} = Agents.create()
    other_before = AgentMetadata.load(other.id)
    defaults_before = AgentMetadata.defaults()

    assert {:ok, _} =
             Agents.update_metadata(chosen.id, %{provider: "codex", model: "gpt-5.6-terra"})

    assert %{provider: "codex", model: "gpt-5.6-terra"} = AgentMetadata.load(chosen.id)

    assert %{provider: other_provider, model: other_model} = AgentMetadata.load(other.id)
    assert {other_provider, other_model} == {other_before.provider, other_before.model}

    # Per-agent switches do not rewrite install defaults.
    assert AgentMetadata.defaults().model == defaults_before.model

    {:ok, created_after_switch} = Agents.create()
    assert AgentMetadata.load(created_after_switch.id).model == defaults_before.model

    assert {:ok, _} =
             AgentMetadata.update_defaults(%{provider: "codex", model: "gpt-5.6-terra"})

    {:ok, created_after_defaults} = Agents.create()

    assert %{provider: "codex", model: "gpt-5.6-terra"} =
             AgentMetadata.load(created_after_defaults.id)

    # Non-model settings stay per-agent.
    assert {:ok, _} = Agents.update_metadata(chosen.id, %{permission_mode: "approve"})
    refute AgentMetadata.load(other.id).permission_mode == "approve"
  end

  @tag :tmp_dir
  test "a Claude Code switch stays scoped to the chosen conversation", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, chosen} = Agents.create()
    {:ok, other} = Agents.create()
    other_before = AgentMetadata.load(other.id)

    assert {:ok, _} =
             Agents.update_metadata(chosen.id, %{
               provider: "claude_code",
               model: "claude-sonnet-5"
             })

    assert %{provider: "claude_code", model: "claude-sonnet-5"} =
             AgentMetadata.load(chosen.id)

    assert %{provider: provider, model: model} = AgentMetadata.load(other.id)
    assert {provider, model} == {other_before.provider, other_before.model}
  end

  @tag :tmp_dir
  test "pinned and archived metadata require booleans", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()

    assert {:error, "invalid agent metadata"} =
             Agents.update_metadata(agent.id, %{pinned: "yes"})

    assert {:error, "invalid agent metadata"} =
             Agents.update_metadata(agent.id, %{archived: 1})
  end

  @tag :tmp_dir
  test "Brood.identify validates and atomically persists routing identity", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    previous_id = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous_id) end)

    assert :ok = Brood.identify("  backend  ", "  Owns server routing  ")
    assert %{name: "backend", description: "Owns server routing"} = AgentMetadata.load(agent.id)
    assert %{name: "backend"} = Enum.find(Agents.list(), &(&1.id == agent.id))

    for {name, description} <- [
          {"", "mandate"},
          {"name", "  "},
          {"name", String.duplicate("x", 201)}
        ] do
      assert_raise RuntimeError, "invalid agent identity", fn ->
        Brood.identify(name, description)
      end

      assert %{name: "backend", description: "Owns server routing"} = AgentMetadata.load(agent.id)
    end
  end

  @tag :tmp_dir
  test "Brood.identify enforces unique names without partially changing description", %{
    tmp_dir: tmp
  } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, first} = Agents.create()
    {:ok, second} = Agents.create()
    assert {:ok, _} = Agents.update_metadata(first.id, %{name: "backend", description: "First"})
    assert {:ok, _} = Agents.update_metadata(second.id, %{description: "Original"})

    previous_id = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, second.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous_id) end)

    assert_raise RuntimeError, "agent name already exists", fn ->
      Brood.identify(" BACKEND ", "Replacement")
    end

    assert %{name: "", description: "Original"} = AgentMetadata.load(second.id)
  end

  @tag :tmp_dir
  test "Brood.rename resolves a generic-name collision by freeing the name for no one", %{
    tmp_dir: tmp
  } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, sibling} = Agents.create()
    {:ok, newcomer} = Agents.create()

    assert {:ok, _} =
             Agents.update_metadata(sibling.id, %{name: "implementer", description: "Auth work"})

    previous_id = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, newcomer.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous_id) end)

    # The newcomer's generic choice collides.
    assert_raise RuntimeError, "agent name already exists", fn ->
      Brood.identify("implementer", "Payments work")
    end

    # Collision protocol: rename the sibling to a specific name, take a
    # specific name yourself; the generic name ends up claimed by no one.
    assert :ok = Brood.rename(sibling.id, "  auth-implementer  ")
    assert :ok = Brood.identify("payments-implementer", "Payments work")

    assert %{name: "auth-implementer", description: "Auth work"} = AgentMetadata.load(sibling.id)
    assert %{name: "payments-implementer"} = AgentMetadata.load(newcomer.id)
    refute Enum.any?(Agents.list(), &(&1.name == "implementer"))
  end

  @tag :tmp_dir
  test "Brood.rename enforces uniqueness and validity without partial writes", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, first} = Agents.create()
    {:ok, second} = Agents.create()
    assert {:ok, _} = Agents.update_metadata(first.id, %{name: "backend"})
    assert {:ok, _} = Agents.update_metadata(second.id, %{name: "frontend", description: "UI"})

    assert_raise RuntimeError, "agent name already exists", fn ->
      Brood.rename(second.id, " BACKEND ")
    end

    assert_raise RuntimeError, "invalid agent name", fn -> Brood.rename(second.id, "   ") end
    assert_raise RuntimeError, "invalid agent name", fn -> Brood.rename(second.id, nil) end
    assert_raise RuntimeError, fn -> Brood.rename("missing-agent-id", "anything") end

    assert %{name: "frontend", description: "UI"} = AgentMetadata.load(second.id)
  end

  @tag :tmp_dir
  test "Brood.identify lets an agent keep or reclaim its own name", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    previous_id = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, agent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous_id) end)

    assert :ok = Brood.identify("backend", "Owns server routing")
    assert :ok = Brood.identify("backend", "Owns backend routing and reviews")

    assert %{name: "backend", description: "Owns backend routing and reviews"} =
             AgentMetadata.load(agent.id)

    assert :ok = Brood.identify("backend-api", "Owns backend HTTP surface")
    assert :ok = Brood.identify("backend", "Back to the original lane name")

    assert %{name: "backend", description: "Back to the original lane name"} =
             AgentMetadata.load(agent.id)
  end

  @tag :tmp_dir
  test "telegram channel agents receive unique routing names", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    assert {:ok, first} = Agents.create(channel_owner: "telegram")
    assert {:ok, second} = Agents.create(channel_owner: "telegram")
    assert {:ok, third} = Agents.create(channel_owner: "telegram")

    assert %{name: "telegram", channel_owner: "telegram"} = first
    assert %{name: "telegram-2", channel_owner: "telegram"} = second
    assert %{name: "telegram-3", channel_owner: "telegram"} = third

    assert %{name: "telegram"} = AgentMetadata.load(first.id)
    assert %{name: "telegram-2"} = AgentMetadata.load(second.id)
    assert %{name: "telegram-3"} = AgentMetadata.load(third.id)

    names =
      Agents.list()
      |> Enum.filter(&(&1.id in [first.id, second.id, third.id]))
      |> Enum.map(& &1.name)
      |> Enum.sort()

    assert names == ["telegram", "telegram-2", "telegram-3"]
  end
end
