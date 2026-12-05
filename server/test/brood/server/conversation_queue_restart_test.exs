defmodule Brood.Server.ConversationQueueRestartTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Conversation

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-queue-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    %{agent_id: "queue-agent"}
  end

  test "a recalled queued message does not resurrect or redeliver on restart", %{
    agent_id: agent_id
  } do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conv} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    :ok = Conversation.subscribe(self(), conv)

    assert {:ok, _} = Conversation.submit("turn1", conv)
    assert_receive {:inference_started, task, _}

    # Queue a message behind the run, then recall it (the up-arrow edit path).
    assert {:ok, %{queue_count: 1}} = Conversation.submit("recall me", conv)
    assert {:ok, %{text: "recall me", queue_count: 0}} = Conversation.unqueue(conv)

    # Settle the run: with the inbox empty after recall, nothing should deliver.
    send(task, {:finish, "done"})
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
    refute_receive {:inference_started, _t, _m}, 200

    # Restart: the recalled message must not come back from the journal.
    :ok = GenServer.stop(conv)

    {:ok, restored} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    snap = Conversation.snapshot(restored)

    assert snap.queue_count == 0,
           "recalled message resurrected in the inbox: #{inspect(snap.queued_messages)}"

    refute_receive {:inference_started, _t, _m}, 300
  end

  test "a recovered inbox is restored but a process start does not infer", %{
    agent_id: agent_id
  } do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conv} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    # Model a process dying while its provider task is active: the queued
    # peer messages are journaled, not only live in this process.
    :sys.replace_state(conv, &Map.put(&1, :task, :running))
    assert {:ok, %{queue_count: 1}} = Conversation.enqueue("peer-a", "first", 7, conv)
    assert {:ok, %{queue_count: 2}} = Conversation.enqueue("peer-b", "second", 7, conv)
    :ok = GenServer.stop(conv)

    {:ok, restored} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    snap = Conversation.snapshot(restored)
    assert snap.status == "idle"
    assert snap.queue_count == 2

    assert Enum.map(snap.queued_messages, & &1.text) == [
             "[from: peer-a]\n\nfirst",
             "[from: peer-b]\n\nsecond"
           ]

    refute_receive {:inference_started, _t, _m}, 300

    # Drain remains available when something live asks for it. A restart
    # itself must not be that something.
    send(restored, :resume_inbox)
    assert_receive {:inference_started, task, messages}, 1_000
    assert List.last(messages).text == "[from: peer-a]\n\nfirst"
    send(task, {:finish, "acked first"})
    assert_receive {:inference_started, task2, later}, 1_000
    assert Enum.any?(later, &(&1.text == "[from: peer-b]\n\nsecond"))
    send(task2, {:finish, "acked second"})
  end
end
