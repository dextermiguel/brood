defmodule Brood.Server.ReasoningTranscriptTest do
  # Not async: the durable test swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}

  # Claiming a name keeps the dispatch-time unclaimed-identity notice
  # (Brood.Server.Identity, covered by its own suite) out of these assertions
  # about replayed transcript content.
  defp claim(agent_id) do
    :ok = AgentMetadata.update(agent_id, %{name: "claimed-#{agent_id}"})
    agent_id
  end

  test "streamed reasoning joins the snapshot ahead of the work it explains" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    send(conversation, {:tool_event, 0, %{event: "reasoning.part"}})

    send(
      conversation,
      {:tool_event, 0, %{event: "reasoning.delta", text: "**Tracing** the tree"}}
    )

    send(
      conversation,
      {:tool_event, 0,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: "call-1",
         code: "1 + 1",
         status: "success",
         output: "2"
       }}
    )

    assert [%{role: "reasoning", text: "**Tracing** the tree"}, %{role: "tool"}] =
             Conversation.snapshot(conversation).messages
  end

  test "mid-turn message.completed settles as an assistant row after its reasoning" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    send(conversation, {:tool_event, 0, %{event: "reasoning.delta", text: "planning the tool"}})
    send(conversation, {:tool_event, 0, %{event: "message.completed", text: "Let me compute."}})

    assert [
             %{role: "reasoning", text: "planning the tool"},
             %{role: "assistant", text: "Let me compute."}
           ] = Conversation.snapshot(conversation).messages
  end

  # Providers on Provider.Loop both stream deltas and report the round's prose
  # as message.completed. A tool call arriving mid-stream flushes the draft
  # first, so the explicit event is re-reporting text the boundary already
  # committed: storing it again duplicated the row, and because both writers
  # broadcast, live surfaces (Telegram) sent the reply twice.
  test "prose already settled at a tool boundary is not stored twice" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    send(conversation, {:assistant_delta, 0, "Let me compute."})

    # Tool arguments stream in several fragments before Provider.Loop reports
    # the round text. Empty follow-up flushes must retain the settled marker.
    send(conversation, {:tool_event, 0, %{event: "tool.call.delta", call_id: "call-1"}})
    send(conversation, {:tool_event, 0, %{event: "tool.call.delta", call_id: "call-1"}})
    send(conversation, {:tool_event, 0, %{event: "message.completed", text: "Let me compute."}})

    assert [%{role: "assistant", text: "Let me compute."}] =
             Conversation.snapshot(conversation).messages

    assert_receive {:conversation_event, %{event: "message.completed", text: "Let me compute."}}
    refute_receive {:conversation_event, %{event: "message.completed"}}, 100
  end

  test "whitespace-only message.completed is dropped, not stored as a blank assistant row" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    send(conversation, {:tool_event, 0, %{event: "message.completed", text: "\n\n"}})

    assert Conversation.snapshot(conversation).messages == []
    refute_receive {:conversation_event, %{event: "message.completed"}}, 100
  end

  test "whitespace-only prose flushed at a tool boundary is dropped, not stored" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    # Whitespace streams as assistant deltas, then a tool call flushes the
    # draft buffer. The flush guard must drop it rather than store a blank row
    # or broadcast settled prose to live surfaces (Telegram).
    send(conversation, {:assistant_delta, 0, "\n"})
    send(conversation, {:assistant_delta, 0, "\n"})
    send(conversation, {:tool_event, 0, %{event: "tool.call.delta", call_id: "call-1"}})

    assert Conversation.snapshot(conversation).messages == []
    refute_receive {:conversation_event, %{event: "assistant.delta"}}, 100
    refute_receive {:conversation_event, %{event: "message.completed"}}, 100
    assert :sys.get_state(conversation).draft == ""
  end

  test "whitespace-only final output completes without an assistant payload" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "\n\n"} end, store: false)

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("run", conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed", message: nil}},
                   1_000

    refute Enum.any?(Conversation.snapshot(conversation).messages, &(&1.role == "assistant"))
  end

  test "a second distinct message.completed still settles its own row" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    send(conversation, {:assistant_delta, 0, "First."})
    send(conversation, {:tool_event, 0, %{event: "tool.call.delta", call_id: "call-1"}})
    send(conversation, {:tool_event, 0, %{event: "message.completed", text: "First."}})
    send(conversation, {:tool_event, 0, %{event: "message.completed", text: "Second."}})

    assert [
             %{role: "assistant", text: "First."},
             %{role: "assistant", text: "Second."}
           ] = Conversation.snapshot(conversation).messages
  end

  @tag :tmp_dir
  test "mid-turn assistant prose survives a restart", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: "agent-mid-turn",
        inference: fn _ -> {:ok, "done"} end
      )

    send(conversation, {:tool_event, 0, %{event: "message.completed", text: "Let me compute."}})
    assert {:ok, _} = Conversation.submit("calculate", conversation)
    assert_receive_assistant(conversation)
    :ok = GenServer.stop(conversation)

    {:ok, stored} = ConversationStore.load("agent-mid-turn")
    assert Enum.any?(stored, &match?(%{role: "assistant", text: "Let me compute."}, &1))
  end

  @tag :tmp_dir
  test "peer deliveries survive a conversation restart in the steering lane", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    agent_id = claim("agent-queued-restart")

    {:ok, first} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: fn _ -> {:ok, "unused"} end
      )

    # Model a process dying while its provider task is active: peer messages
    # must be journaled rather than living only in this process's steer queue.
    :sys.replace_state(first, &Map.put(&1, :task, :running))
    assert {:ok, :accepted} = Conversation.deliver("peer-a", "first", 7, first)
    assert {:ok, :accepted} = Conversation.deliver("peer-b", "second", 7, first)
    # The stop call is ordered behind both casts and therefore proves they were journaled.
    :ok = GenServer.stop(first)

    parent = self()

    {:ok, restarted} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: fn messages ->
          send(parent, {:recovered_inbox, self(), messages})

          receive do
            :finish -> {:ok, "done"}
          end
        end
      )

    snap = Conversation.snapshot(restarted)
    assert snap.status == "idle"
    assert snap.queue_count == 0
    assert :sys.get_state(restarted).inbox == []
    assert Enum.map(:sys.get_state(restarted).steer_queue, & &1.text) == ["first", "second"]
    refute_receive {:recovered_inbox, _task, _messages}, 300

    send(restarted, :resume_inbox)

    # Recovery honors one-message-per-turn: the first journaled message is its
    # own turn, and its settle delivers the second in FIFO order.
    assert_receive {:recovered_inbox, first_task, first_messages}, 1_000
    assert Enum.map(first_messages, & &1.text) == ["[from: peer-a]\n\nfirst"]
    assert :sys.get_state(restarted).steer_queue |> Enum.map(& &1.text) == ["second"]

    send(first_task, :finish)
    assert_receive {:recovered_inbox, _second_task, messages}, 1_000

    assert Enum.map(messages, & &1.text) == [
             "[from: peer-a]\n\nfirst",
             "done",
             "[from: peer-b]\n\nsecond"
           ]

    state = :sys.get_state(restarted)
    assert state.inbox == []
    assert state.steer_queue == []
    assert ConversationStore.load(agent_id) |> elem(1) == messages
    send(state.task.pid, :finish)
  end

  test "reasoning rows are never replayed to the provider" do
    parent = self()

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: fn messages ->
          send(parent, {:replayed, messages})
          {:ok, "done"}
        end,
        store: false
      )

    send(conversation, {:tool_event, 0, %{event: "reasoning.delta", text: "hidden thinking"}})
    assert {:ok, _} = Conversation.submit("continue", conversation)

    assert_receive {:replayed, replayed}
    refute Enum.any?(replayed, &(&1[:role] == "reasoning"))
    refute inspect(replayed) =~ "hidden thinking"
    assert Enum.any?(Conversation.snapshot(conversation).messages, &(&1[:role] == "reasoning"))
  end

  @tag :tmp_dir
  test "durable poisoned rows remain auditable but never replay to a provider", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    agent_id = claim("agent-poisoned-history")
    :ok = ConversationStore.append_message(%{role: "user", text: "safe history"}, agent_id)

    # A failed provider run and an unknown legacy record remain in the durable
    # audit log, but neither is valid provider history.
    :ok =
      ConversationStore.append_message(
        %{role: "system", text: "The assistant run failed before completing: HTTP 400"},
        agent_id
      )

    path = ConversationStore.path(agent_id)

    File.write!(
      path,
      Jason.encode!(%{event: "message", role: "poisoned", text: "do not send"}) <> "\\n",
      [:append]
    )

    parent = self()

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: fn messages ->
          send(parent, {:replayed, messages})
          {:ok, "recovered"}
        end
      )

    assert {:ok, _} = Conversation.submit("continue", conversation)
    assert_receive {:replayed, replayed}
    assert Enum.map(replayed, & &1.role) == ["user", "user"]
    refute inspect(replayed) =~ "HTTP 400"
    refute inspect(replayed) =~ "do not send"

    assert Enum.any?(Conversation.snapshot(conversation).messages, &(&1.role == "system"))
    assert File.read!(path) =~ "do not send"
  end

  @tag :tmp_dir
  test "reasoning survives a restart so agent switches replay it", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: "agent-reasoning",
        inference: fn _ -> {:ok, "done"} end
      )

    send(conversation, {:tool_event, 0, %{event: "reasoning.delta", text: "why the bug happens"}})
    assert {:ok, _} = Conversation.submit("explain", conversation)

    assert_receive_assistant(conversation)
    :ok = GenServer.stop(conversation)

    {:ok, stored} = ConversationStore.load("agent-reasoning")

    assert [
             %{role: "reasoning", text: "why the bug happens"},
             %{role: "user", text: "explain"},
             %{role: "assistant", text: "done"}
           ] = stored

    {:ok, reopened} =
      Conversation.start_link(
        name: nil,
        agent_id: "agent-reasoning",
        inference: fn _ -> {:ok, "done"} end
      )

    assert Enum.any?(
             Conversation.snapshot(reopened).messages,
             &(&1[:role] == "reasoning" and &1[:text] == "why the bug happens")
           )

    :ok = GenServer.stop(reopened)
  end

  defp assert_receive_assistant(conversation, attempts \\ 40) do
    messages = Conversation.snapshot(conversation).messages

    cond do
      Enum.any?(messages, &(&1[:role] == "assistant")) ->
        :ok

      attempts > 0 ->
        Process.sleep(25)
        assert_receive_assistant(conversation, attempts - 1)

      true ->
        flunk("assistant reply never settled: #{inspect(messages)}")
    end
  end
end
