defmodule Brood.Server.UnreadTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Conversation, ConversationStore, Dispatch, Question}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-unread-#{System.unique_integer([:positive])}")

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

    :ok = AgentMetadata.create("unread-agent")
    %{agent: "unread-agent"}
  end

  defp reply(agent, text) do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _ -> {:ok, text} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    {:ok, _} = Conversation.submit("ping", conversation)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 2_000
    messages = Conversation.snapshot(conversation).messages
    :ok = GenServer.stop(conversation)
    messages
  end

  test "replies stay unread until read, and the marker survives a restart", %{agent: agent} do
    _live = reply(agent, "first reply")
    assert AgentMetadata.unread(agent) == 1

    # The transcript on disk is what a restarted server counts from, so unread
    # must be identical there — this is the boundary the agent list reads.
    {:ok, _stored} = ConversationStore.load(agent)
    assert AgentMetadata.unread(agent) == 1

    :ok = AgentMetadata.mark_read(agent)
    assert AgentMetadata.unread(agent) == 0

    {:ok, _after_restart} = ConversationStore.load(agent)
    assert AgentMetadata.unread(agent) == 0

    # A new reply arriving after the marker is unread again.
    _ = reply(agent, "second reply")
    {:ok, _later} = ConversationStore.load(agent)
    assert AgentMetadata.unread(agent) == 1
  end

  test "multiple finalized replies still represent one unread agent", %{agent: agent} do
    _ = reply(agent, "first unseen reply")
    _messages = reply(agent, "second unseen reply")
    assert AgentMetadata.unread(agent) == 1
  end

  # A finalized turn is durable unread state: a terminal that was detached (or
  # a daemon that restarted) must still find the badge on disk. The terminal
  # clears it by acknowledging conversation.read for the conversation it is
  # attached to; conversation.get does the same when it opens one.
  test "a finalized turn writes durable unread that conversation.read clears", %{agent: agent} do
    :ok = AgentMetadata.mark_read(agent)
    _ = reply(agent, "detached reply")
    assert AgentMetadata.load(agent)[:unread] == true

    {:ok, registered} = Agents.create()
    on_exit(fn -> Agents.delete(registered.id) end)
    :ok = AgentMetadata.update(registered.id, %{unread: true})
    :ok = Agents.subscribe(self())
    assert Registry.lookup(Brood.Server.AgentRegistry, registered.id) == []

    assert %{read: true} =
             Dispatch.handle(%{
               "id" => "read-1",
               "method" => "conversation.read",
               "params" => %{"agent_id" => registered.id}
             })

    assert AgentMetadata.load(registered.id)[:unread] == false
    assert %{unread: 0} = Enum.find(Agents.list(), &(&1.id == registered.id))

    assert_receive {:conversation_event,
                    %{event: "agent.updated", agent_id: id, agent: %{unread: 0}}}
                   when id == registered.id

    assert Registry.lookup(Brood.Server.AgentRegistry, registered.id) == []

    # Opening a conversation is reading it, so the snapshot request moves the
    # same durable marker.
    :ok = AgentMetadata.update(registered.id, %{unread: true})

    assert %{conversation: _} =
             Dispatch.handle(%{
               "id" => "get-1",
               "method" => "conversation.get",
               "params" => %{"agent_id" => registered.id}
             })

    assert AgentMetadata.load(registered.id)[:unread] == false

    assert %{error: _} =
             Dispatch.handle(%{
               "id" => "read-2",
               "method" => "conversation.read",
               "params" => %{"agent_id" => "AAAAAAAAAAAAAAAAAAAAAA"}
             })
  end

  # An idle Brood.ask is a finalized, question-halted turn: it sets unread for a
  # detached terminal exactly like a completed run, survives a restart, and is
  # cleared by the same read acknowledgement.
  test "an idle ask sets durable unread that survives a restart", %{agent: agent} do
    :ok = AgentMetadata.mark_read(agent)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "answered"} end
      )

    {:ok, question} =
      Question.normalize(%{question: "Pick?", options: [%{label: "A"}, %{label: "B"}]})

    assert :ok = GenServer.call(conversation, {:ask, question})
    :ok = GenServer.stop(conversation)

    {:ok, _stored} = ConversationStore.load(agent)
    assert AgentMetadata.unread(agent) == 1
    assert AgentMetadata.load(agent)[:unread] == true

    :ok = AgentMetadata.mark_read(agent)
    assert AgentMetadata.unread(agent) == 0
  end

  test "agents whose metadata predates boolean unread tracking start read", %{agent: agent} do
    :ok = AgentMetadata.save(agent, AgentMetadata.load(agent) |> Map.delete(:unread))
    assert AgentMetadata.unread(agent) == 0
    assert :ok = AgentMetadata.ensure_read_marker(agent)
    assert AgentMetadata.unread(agent) == 0
  end

  test "archived summaries suppress terminal unread without moving the marker" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    :ok = AgentMetadata.update(agent.id, %{archived: true, unread: true})

    # The durable marker stays so an unarchive-and-open path can still clear
    # it; the roster must not advertise unread while the conversation is filed
    # away.
    assert AgentMetadata.load(agent.id)[:unread] == true
    assert AgentMetadata.unread(agent.id) == 1
    assert %{archived: true, unread: 0} = Enum.find(Agents.list(), &(&1.id == agent.id))
  end

  test "Telegram-owned summaries suppress terminal unread without moving the marker" do
    {:ok, agent} = Agents.create(channel_owner: "telegram")
    on_exit(fn -> Agents.delete(agent.id) end)

    assert %{channel_owner: "telegram", unread: 0} = agent
    assert AgentMetadata.load(agent.id)[:unread] == false

    # Channel agents must stay identifiable in the terminal roster: they are
    # created named rather than surfacing as raw-ID rows.
    assert %{name: "telegram", description: "Telegram channel conversation"} =
             AgentMetadata.load(agent.id)

    assert {:ok, _} = Agents.close(agent.id)
    :ok = ConversationStore.append_message(%{role: "assistant", text: "channel reply"}, agent.id)
    {:ok, _messages} = ConversationStore.load(agent.id)

    # A durable message alone is not a finalized turn and must not create unread.
    assert AgentMetadata.unread(agent.id) == 0
    assert AgentMetadata.load(agent.id)[:unread] == false

    assert %{channel_owner: "telegram", unread: 0} =
             Enum.find(Agents.list(), &(&1.id == agent.id))

    {:ok, terminal_agent} = Agents.create()
    on_exit(fn -> Agents.delete(terminal_agent.id) end)
    refute Map.has_key?(AgentMetadata.load(terminal_agent.id), :channel_owner)
  end

  test "agent summaries carry unread and mark_read clears it" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    :ok = Agents.subscribe(self())

    assert %{unread: 0} = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert {:ok, %{unread: 0}} = Agents.mark_read(agent.id)

    assert_receive {:conversation_event,
                    %{event: "agent.updated", agent_id: id, agent: %{unread: 0}}}
                   when id == agent.id

    assert {:error, _} = Agents.mark_read("no-such-agent")
  end
end
