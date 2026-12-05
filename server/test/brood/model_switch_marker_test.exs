defmodule Brood.Server.ModelSwitchMarkerTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "switching the model appends a durable system marker" do
    {:ok, agent} = Agents.create()
    %{provider: from_provider, model: from_model} = AgentMetadata.load(agent.id)

    assert {:ok, updated} = Agents.update_metadata(agent.id, %{model: "test-model-b"})
    assert updated.model == "test-model-b"

    {:ok, %{messages: messages}} = Agents.snapshot(agent.id)
    marker = Enum.find(messages, &(&1.role == "system" and &1.text =~ "Model changed"))
    assert marker
    assert marker.text =~ "#{from_provider}/#{from_model} -> #{from_provider}/test-model-b"
  end

  @tag :tmp_dir
  test "re-applying the same model adds no marker" do
    {:ok, agent} = Agents.create()
    %{provider: provider, model: model} = AgentMetadata.load(agent.id)

    assert {:ok, _} = Agents.update_metadata(agent.id, %{provider: provider, model: model})

    {:ok, %{messages: messages}} = Agents.snapshot(agent.id)
    refute Enum.any?(messages, &(&1.role == "system" and &1.text =~ "Model changed"))
  end

  @tag :tmp_dir
  test "Brood.set_model rides the same update_metadata path as /model" do
    {:ok, agent} = Agents.create()
    %{provider: provider} = AgentMetadata.load(agent.id)

    assert {:ok, updated} = Brood.set_model(provider, "test-model-api", agent.id)
    assert updated.model == "test-model-api"

    {:ok, %{messages: messages}} = Agents.snapshot(agent.id)

    assert Enum.any?(
             messages,
             &(&1.role == "system" and &1.text =~ "-> #{provider}/test-model-api")
           )
  end
end
