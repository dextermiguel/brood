defmodule Brood.Server.ContextSettingsApiTest do
  # Not async: swaps BROOD_STATE_DIR and the process-local whoami.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Dispatch}
  alias Brood.Server.Provider.Router

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    previous_id = Process.get(:brood_agent_id)

    on_exit(fn ->
      Process.put(:brood_agent_id, previous_id)

      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "Brood.set_limit rides the same update_metadata path as /limit" do
    {:ok, agent} = Agents.create()
    Process.put(:brood_agent_id, agent.id)

    assert {:ok, _} = Agents.update_metadata(agent.id, %{provider: "xai", model: "grok-4.6"})

    catalog = Router.context_limit("xai", "grok-4.6")

    assert {:ok, updated} = Brood.set_limit(128_000)
    assert updated.context_limit == 128_000
    assert AgentMetadata.context_limit("xai", "grok-4.6") == 128_000
    assert AgentMetadata.context_limit_override("xai", "grok-4.6") == 128_000
    assert Brood.context().limit == 128_000

    # Same per-model preference the slash command writes: Dispatch agents.update
    # (the /limit wire path) overwrites the key Brood.set_limit just stored.
    {:ok, peer} = Agents.create()
    assert {:ok, _} = Agents.update_metadata(peer.id, %{provider: "xai", model: "grok-4.6"})

    assert %{agent: via_slash} =
             Dispatch.handle(%{
               "id" => "limit-1",
               "method" => "agents.update",
               "params" => %{"agent_id" => peer.id, "context_limit" => 200_000}
             })

    assert via_slash.context_limit == 200_000
    assert AgentMetadata.context_limit("xai", "grok-4.6") == 200_000
    assert Brood.context().limit == 200_000

    assert {:ok, restored} = Brood.set_limit(nil, peer.id)
    assert restored.context_limit == catalog
    assert AgentMetadata.context_limit_override("xai", "grok-4.6") == nil
    assert Brood.context().limit == catalog
  end

  @tag :tmp_dir
  test "Brood.set_limit can target another agent's current model" do
    {:ok, self_agent} = Agents.create()
    Process.put(:brood_agent_id, self_agent.id)
    %{provider: provider, model: model} = AgentMetadata.load(self_agent.id)
    self_catalog = Router.context_limit(provider, model)

    {:ok, peer} = Agents.create()

    assert {:ok, _} =
             Agents.update_metadata(peer.id, %{provider: "anthropic", model: "claude-sonnet-4-5"})

    assert {:ok, updated} = Brood.set_limit(128_000, peer.id)
    assert updated.context_limit == 128_000
    assert AgentMetadata.context_limit("anthropic", "claude-sonnet-4-5") == 128_000
    # The caller's model keeps its catalog window.
    assert Brood.context().limit == self_catalog
    assert AgentMetadata.context_limit_override(provider, model) == nil
  end

  @tag :tmp_dir
  test "Brood.set_limit rejects values the slash command would reject" do
    {:ok, agent} = Agents.create()
    assert {:error, "invalid agent metadata"} = Brood.set_limit(100, agent.id)
    assert {:error, "invalid agent metadata"} = Brood.set_limit(20_000_000, agent.id)
  end

  @tag :tmp_dir
  test "Brood.set_limit/3 writes another model's window without switching anyone" do
    {:ok, agent} = Agents.create()
    Process.put(:brood_agent_id, agent.id)

    assert {:ok, _} = Agents.update_metadata(agent.id, %{provider: "xai", model: "grok-4.6"})

    before = AgentMetadata.load(agent.id)
    catalog_45 = Router.context_limit("xai", "grok-4.5")
    catalog_46 = Router.context_limit("xai", "grok-4.6")

    assert {:ok, written} = Brood.set_limit(128_000, "xai", "grok-4.5")
    assert written.provider == "xai"
    assert written.model == "grok-4.5"
    assert written.context_limit == 128_000
    assert written.catalog_context_limit == catalog_45

    after_write = AgentMetadata.load(agent.id)
    assert after_write.provider == before.provider
    assert after_write.model == before.model
    assert Brood.context().limit == catalog_46
    assert AgentMetadata.context_limit("xai", "grok-4.5") == 128_000
    assert AgentMetadata.context_limit_override("xai", "grok-4.6") == nil

    # Same preference key /limit writes: agents.update on a grok-4.5 conversation
    # overwrites what set_limit/3 just stored.
    {:ok, peer} = Agents.create()

    assert {:ok, _} =
             Agents.update_metadata(peer.id, %{provider: "xai", model: "grok-4.5"})

    assert %{agent: via_slash} =
             Dispatch.handle(%{
               "id" => "limit-model-1",
               "method" => "agents.update",
               "params" => %{"agent_id" => peer.id, "context_limit" => 200_000}
             })

    assert via_slash.context_limit == 200_000
    assert AgentMetadata.context_limit("xai", "grok-4.5") == 200_000
    # The caller's grok-4.6 window is still catalog.
    assert Brood.context().limit == catalog_46

    assert {:ok, restored} = Brood.set_limit(nil, "xai", "grok-4.5")
    assert restored.context_limit == catalog_45
    assert AgentMetadata.context_limit_override("xai", "grok-4.5") == nil
  end

  @tag :tmp_dir
  test "Brood.set_limit/3 refreshes a live conversation already on that model" do
    {:ok, agent} = Agents.create()
    Process.put(:brood_agent_id, agent.id)

    assert {:ok, _} =
             Agents.update_metadata(agent.id, %{provider: "anthropic", model: "claude-sonnet-4-5"})

    assert {:ok, _} = Brood.set_limit(128_000, "anthropic", "claude-sonnet-4-5")
    assert Brood.context().limit == 128_000
    assert AgentMetadata.load(agent.id).model == "claude-sonnet-4-5"
  end

  @tag :tmp_dir
  test "Brood.set_limit/3 rejects values and providers the slash command would reject" do
    assert {:error, "invalid context limit"} = Brood.set_limit(100, "xai", "grok-4.6")
    assert {:error, "invalid context limit"} = Brood.set_limit(20_000_000, "xai", "grok-4.6")
    assert {:error, "invalid provider or model"} = Brood.set_limit(128_000, "not-a-provider", "x")
    assert {:error, "invalid provider or model"} = Brood.set_limit(128_000, "xai", "")
  end

  @tag :tmp_dir
  test "Brood.set_auto_compact rides the same path as the compaction setting" do
    {:ok, agent} = Agents.create()
    Process.put(:brood_agent_id, agent.id)
    {:ok, peer} = Agents.create()

    assert AgentMetadata.compact_ratio() == 0.9

    assert {:ok, _} = Brood.set_auto_compact(0.8)
    assert_in_delta AgentMetadata.compact_ratio(), 0.8, 0.0001
    assert_in_delta Brood.context().compact_ratio, 0.8, 0.0001

    # Percent form, targeted at another agent, still install-wide.
    assert {:ok, _} = Brood.set_auto_compact(70, peer.id)
    assert_in_delta AgentMetadata.compact_ratio(), 0.7, 0.0001
    assert_in_delta Brood.context().compact_ratio, 0.7, 0.0001

    # Dispatch defaults.update writes the same compact_ratio key.
    assert %{defaults: defaults} =
             Dispatch.handle(%{
               "id" => "ac-1",
               "method" => "defaults.update",
               "params" => %{"compact_ratio" => 0.95}
             })

    assert_in_delta defaults.compact_ratio, 0.95, 0.0001
    assert_in_delta Brood.context().compact_ratio, 0.95, 0.0001

    # agents.update (the /limit-shaped path) also lands on that key.
    assert %{agent: _} =
             Dispatch.handle(%{
               "id" => "ac-2",
               "method" => "agents.update",
               "params" => %{"agent_id" => peer.id, "compact_ratio" => 0.6}
             })

    assert_in_delta AgentMetadata.compact_ratio(), 0.6, 0.0001
    assert_in_delta Brood.context().compact_ratio, 0.6, 0.0001

    assert {:ok, _} = Brood.set_auto_compact(nil)
    assert AgentMetadata.compact_ratio() == 0.9
    assert Brood.context().compact_ratio == 0.9
  end

  @tag :tmp_dir
  test "Brood.set_auto_compact rejects values the slash command would reject" do
    {:ok, agent} = Agents.create()
    assert {:error, "invalid agent metadata"} = Brood.set_auto_compact(0.2, agent.id)
    assert {:error, "invalid agent metadata"} = Brood.set_auto_compact(100, agent.id)
  end
end
