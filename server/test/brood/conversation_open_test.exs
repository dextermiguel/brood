defmodule Brood.Server.ConversationOpenTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, Conversation, Metrics}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    Metrics.reset()

    on_exit(fn ->
      Metrics.reset()
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "opening a conversation snapshots once while marking it read" do
    assert {:ok, agent} = Agents.create()
    _ = Brood.Server.Agents.context(agent.id)
    conversation = :sys.get_state(Agents).agents[agent.id]
    assert is_pid(conversation)

    # Let asynchronous creation broadcast task settle before tracing open
    Process.sleep(50)

    :erlang.trace(conversation, true, [:receive])
    on_exit(fn -> :erlang.trace(conversation, false, [:receive]) end)

    assert {:ok, snapshot} = Agents.snapshot_and_mark_read(agent.id)
    assert snapshot.agent_id == agent.id
    assert_receive {:trace, ^conversation, :receive, {:"$gen_call", _from, :snapshot}}
    refute_receive {:trace, ^conversation, :receive, {:"$gen_call", _from, :snapshot}}, 50

    report = Metrics.report().conversation
    assert report.opens == 1
    assert report.wakes == 0
    assert report.open_duration_ms.count == 1

    assert Conversation.snapshot(conversation).agent_id == agent.id
  end

  @tag :tmp_dir
  test "messages preserve timestamps through conversation storage and replay" do
    assert {:ok, agent} = Agents.create()
    _ = Brood.Server.Agents.context(agent.id)
    conversation = :sys.get_state(Agents).agents[agent.id]
    assert is_pid(conversation)

    # Submit a message through conversation
    assert {:ok, snapshot} = Conversation.submit("hello world", conversation)
    user_msg = Enum.find(snapshot.messages, &(&1.role == "user"))
    assert is_map(user_msg)
    assert is_binary(user_msg[:at])
    assert String.starts_with?(user_msg.at, "20")

    # Verify reload / replay from disk preserves the timestamp
    {:ok, loaded_messages} = Brood.Server.ConversationStore.load(agent.id)
    replayed_user = Enum.find(loaded_messages, &(&1.role == "user"))
    assert is_map(replayed_user)
    assert replayed_user.at == user_msg.at
  end

  @tag :tmp_dir
  test "replay preserves chronological order and respects conversation reset" do
    agent_id = "test-replay-order"

    for i <- 1..5 do
      Brood.Server.ConversationStore.append_message(
        %{role: "user", text: "message #{i}"},
        agent_id
      )
    end

    {:ok, messages} = Brood.Server.ConversationStore.load(agent_id)
    assert length(messages) == 5

    assert Enum.map(messages, & &1.text) == [
             "message 1",
             "message 2",
             "message 3",
             "message 4",
             "message 5"
           ]

    append_legacy_reset(agent_id)

    Brood.Server.ConversationStore.append_message(
      %{role: "user", text: "after reset 1"},
      agent_id
    )

    Brood.Server.ConversationStore.append_message(
      %{role: "assistant", text: "after reset 2"},
      agent_id
    )

    {:ok, after_reset} = Brood.Server.ConversationStore.load(agent_id)
    assert length(after_reset) == 2
    assert Enum.map(after_reset, & &1.text) == ["after reset 1", "after reset 2"]
  end

  @tag :tmp_dir
  test "journaled_inbox preserves order and respects enqueued, recalled, and processed messages" do
    agent_id = "test-inbox-order"

    item1 = %{"id" => "inbox-1", "sender" => "peer-a", "text" => "first", "hops" => 1}
    item2 = %{"id" => "inbox-2", "sender" => "peer-b", "text" => "second", "hops" => 1}
    item3 = %{"id" => "inbox-3", "sender" => "peer-c", "text" => "third", "hops" => 1}

    Brood.Server.ConversationStore.append_inbox(item1, agent_id)
    Brood.Server.ConversationStore.append_inbox(item2, agent_id)
    Brood.Server.ConversationStore.append_inbox(item3, agent_id)

    inbox = Brood.Server.ConversationStore.journaled_inbox(agent_id)
    assert length(inbox) == 3
    assert Enum.map(inbox, & &1.id) == ["inbox-1", "inbox-2", "inbox-3"]

    # Recall inbox-2
    Brood.Server.ConversationStore.append_inbox_recalled("inbox-2", agent_id)
    inbox_after_recall = Brood.Server.ConversationStore.journaled_inbox(agent_id)
    assert Enum.map(inbox_after_recall, & &1.id) == ["inbox-1", "inbox-3"]

    # Process inbox-1
    Brood.Server.ConversationStore.append_inbox_message(
      %{role: "user", text: "first"},
      "inbox-1",
      agent_id
    )

    inbox_after_process = Brood.Server.ConversationStore.journaled_inbox(agent_id)
    assert Enum.map(inbox_after_process, & &1.id) == ["inbox-3"]
  end

  @tag :tmp_dir
  test "summary_info tracks message count and preview after public appends" do
    agent_id = "test-summary-info-#{System.unique_integer([:positive])}"

    assert %{message_count: 0, preview: "New agent"} =
             Brood.Server.ConversationStore.summary_info(agent_id)

    Brood.Server.ConversationStore.append_message(
      %{role: "user", text: "first question"},
      agent_id
    )

    Brood.Server.ConversationStore.append_message(
      %{role: "assistant", text: "detailed\nmultiline\nanswer"},
      agent_id
    )

    Brood.Server.ConversationStore.append_message(
      %{role: "reasoning", text: "thinking silently..."},
      agent_id
    )

    info = Brood.Server.ConversationStore.summary_info(agent_id)
    assert info.message_count == 3
    assert info.preview == "detailed multiline answer"
  end

  defp append_legacy_reset(agent_id) do
    path = Brood.Server.ConversationStore.path(agent_id)
    File.mkdir_p!(Path.dirname(path))

    event = %{
      event: "conversation.reset",
      pid: inspect(self()),
      at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    File.write!(path, Jason.encode!(event) <> "\n", [:append])
  end
end
