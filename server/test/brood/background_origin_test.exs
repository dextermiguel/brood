defmodule Brood.Server.BackgroundOriginTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}

  setup do
    agent_id = "bg-origin-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{name: "claimed-#{agent_id}"})
    %{agent_id: agent_id}
  end

  test "a job notice is provider-visible user text tagged for a different origin", %{
    agent_id: agent_id
  } do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: agent_id)

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, first_task, [%{text: "first"}]}

    assert {:ok, snapshot} =
             Conversation.enqueue("background", "suite run finished", 8, conversation)

    # The user queue is exclusively things the user (or a peer) is waiting
    # behind the run. A daemon wake-up must not appear there or as inbox.queued.
    assert snapshot.queue_count == 0
    assert snapshot.queued_messages == []
    refute_receive {:conversation_event, %{event: "inbox.queued"}}, 50

    send(first_task, {:finish, "first complete"})

    assert_receive {:inference_started, second_task, messages}, 1_000

    notice = Enum.find(messages, &(&1[:text] && String.starts_with?(&1.text, "[background job]")))
    assert notice, "the follow-up run never saw the job notice"
    assert notice.role == "user"
    assert notice.kind == "background"
    assert notice.text =~ "suite run finished"

    send(second_task, {:finish, "done"})
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    [row] =
      Enum.filter(
        Conversation.snapshot(conversation).messages,
        &(&1[:kind] == "background")
      )

    assert row.role == "user"
    assert String.starts_with?(row.text, "[background job]")
  end

  test "a user message still queues while a job notice stays off that lane", %{agent_id: agent_id} do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: agent_id)

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, first_task, _}

    assert {:ok, _} = Conversation.enqueue("background", "job done", 8, conversation)
    assert {:ok, snapshot} = Conversation.submit("typed while running", conversation)

    assert snapshot.queue_count == 1
    assert Enum.map(snapshot.queued_messages, & &1.text) == ["typed while running"]
    refute Enum.any?(snapshot.queued_messages, &(&1[:kind] == "background"))

    send(first_task, {:finish, "ok"})

    # User inbox drains first; the daemon notice waits for that turn to settle.
    assert_receive {:inference_started, second_task, messages}, 1_000
    assert Enum.any?(messages, &(&1.text == "typed while running"))
    refute Enum.any?(messages, &(&1[:kind] == "background"))

    send(second_task, {:finish, "answered the user"})
    assert_receive {:inference_started, third_task, later}, 1_000
    assert Enum.any?(later, &(&1[:kind] == "background"))
    send(third_task, {:finish, "noted the job"})
  end

  test "a pending job notice restores off the user queue and does not wake on restart" do
    parent = self()
    state_dir = Path.join(System.tmp_dir!(), "brood-bg-#{System.unique_integer([:positive])}")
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

    agent_id = "bg-restore-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{name: "claimed-#{agent_id}"})

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, _task, _}

    assert {:ok, %{queue_count: 0, queued_messages: []}} =
             Conversation.enqueue("background", "late result", 8, conversation)

    :ok = GenServer.stop(conversation)
    flush_inference()

    {:ok, restored} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    snap = Conversation.snapshot(restored)
    assert snap.status == "idle"
    assert snap.queue_count == 0
    assert snap.queued_messages == []
    assert [%{sender: "background", text: "late result"}] = :sys.get_state(restored).daemon_inbox
    refute_receive {:inference_started, _restored_task, _messages}, 300

    send(restored, :resume_inbox)
    assert_receive {:inference_started, _restored_task, messages}, 1_000
    assert Enum.any?(messages, &(&1[:kind] == "background" && &1.text =~ "late result"))
  end

  defp flush_inference do
    receive do
      {:inference_started, _, _} -> flush_inference()
    after
      50 -> :ok
    end
  end
end
