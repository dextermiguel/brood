defmodule Brood.Server.AgentLastActiveTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, ConversationStore}

  @tag :tmp_dir
  test "agent summaries expose last_active_at from the durable transcript", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    created = AgentMetadata.load(agent.id).created_at
    assert is_binary(created)

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.last_active_at == created

    :ok = ConversationStore.append_message(%{role: "user", text: "hello"}, agent.id)
    :ok = ConversationStore.append_message(%{role: "assistant", text: "hi there"}, agent.id)

    activity = ConversationStore.last_activity_at(agent.id)
    assert is_binary(activity)
    assert activity >= created

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.last_active_at == activity
  end

  @tag :tmp_dir
  test "agents.list orders closed summaries from oldest to newest", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, older} = Agents.create()
    {:ok, newer} = Agents.create()
    :ok = AgentMetadata.update(older.id, %{created_at: "2026-01-01T00:00:00Z"})
    :ok = AgentMetadata.update(newer.id, %{created_at: "2026-02-01T00:00:00Z"})
    {:ok, _} = Agents.close(older.id)
    {:ok, _} = Agents.close(newer.id)

    closed =
      Agents.list()
      |> Enum.filter(&(&1.pid == nil and &1.id in [older.id, newer.id]))

    assert Enum.map(closed, & &1.id) == [older.id, newer.id]
  end

  @tag :tmp_dir
  test "tool and metadata churn do not move conversation recency", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    agent_id = "meaningful-activity"
    :ok = ConversationStore.append_message(%{role: "user", text: "start"}, agent_id)
    user_activity = ConversationStore.last_activity_at(agent_id)

    :ok =
      ConversationStore.append_message(
        %{role: "tool", tool: "elixir_repl", call_id: "1", status: "success"},
        agent_id
      )

    :ok = ConversationStore.append_metadata(%{input_tokens: 42}, agent_id)
    assert ConversationStore.last_activity_at(agent_id) == user_activity

    :ok = ConversationStore.append_message(%{role: "assistant", text: "done"}, agent_id)
    assert ConversationStore.last_activity_at(agent_id) != user_activity
  end
end
