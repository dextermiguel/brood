defmodule Brood.Server.AgentRosterSummaryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, ConversationStore}

  @tag :tmp_dir
  test "appending a user message updates dormant roster preview count and activity", %{
    tmp_dir: tmp
  } do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    {:ok, _} = Agents.close(agent.id)

    at = "2026-04-01T12:00:00Z"

    :ok =
      ConversationStore.append_message(%{role: "user", text: "hello roster", at: at}, agent.id)

    assert ConversationStore.summary_info(agent.id) == %{
             message_count: 1,
             preview: "hello roster"
           }

    assert ConversationStore.last_activity_at(agent.id) == at

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.pid == nil
    assert listed.message_count == 1
    assert listed.preview == "hello roster"
    assert listed.last_active_at == at
  end

  @tag :tmp_dir
  test "appending an assistant message updates dormant roster preview count and activity", %{
    tmp_dir: tmp
  } do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    {:ok, _} = Agents.close(agent.id)

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "question", at: "2026-04-01T12:00:00Z"},
        agent.id
      )

    at = "2026-04-01T12:00:05Z"

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "the answer", at: at},
        agent.id
      )

    assert ConversationStore.summary_info(agent.id) == %{
             message_count: 2,
             preview: "the answer"
           }

    assert ConversationStore.last_activity_at(agent.id) == at

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.pid == nil
    assert listed.message_count == 2
    assert listed.preview == "the answer"
    assert listed.last_active_at == at
  end

  @tag :tmp_dir
  test "tool and reasoning appends increment count without changing preview", %{tmp_dir: tmp} do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    {:ok, _} = Agents.close(agent.id)

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "keep this preview", at: "2026-04-02T00:00:00Z"},
        agent.id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "tool", tool: "elixir_repl", call_id: "1", status: "success"},
        agent.id
      )

    :ok =
      ConversationStore.append_message(
        %{role: "reasoning", text: "thinking silently"},
        agent.id
      )

    assert ConversationStore.summary_info(agent.id) == %{
             message_count: 3,
             preview: "keep this preview"
           }

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.pid == nil
    assert listed.message_count == 3
    assert listed.preview == "keep this preview"
  end

  @tag :tmp_dir
  test "dormant list reads preview and count from metadata when the transcript is huge", %{
    tmp_dir: tmp
  } do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    {:ok, _} = Agents.close(agent.id)

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: "metadata preview", at: "2026-04-03T00:00:00Z"},
        agent.id
      )

    path = ConversationStore.path(agent.id)
    junk = String.duplicate(String.duplicate("x", 1024) <> "\n", 4_096)
    File.write!(path, junk, [:append])
    assert File.stat!(path).size > 4_000_000

    {elapsed_us, listed} =
      :timer.tc(fn -> Enum.find(Agents.list(), &(&1.id == agent.id)) end)

    assert listed.pid == nil
    assert listed.message_count == 1
    assert listed.preview == "metadata preview"
    assert elapsed_us < 5_000_000
  end

  @tag :tmp_dir
  test "list shows persisted preview and count after metadata reload", %{tmp_dir: tmp} do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    at = "2026-04-04T08:30:00Z"

    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "survives reload", at: at},
        agent.id
      )

    {:ok, _} = Agents.close(agent.id)

    loaded = AgentMetadata.load(agent.id)
    assert loaded.message_count == 1
    assert loaded.preview == "survives reload"
    assert loaded.last_active_at == at

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.pid == nil
    assert listed.message_count == loaded.message_count
    assert listed.preview == loaded.preview
    assert listed.last_active_at == loaded.last_active_at
  end

  defp isolate_state(tmp) do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)
  end
end
