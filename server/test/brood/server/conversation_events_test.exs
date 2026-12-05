defmodule Brood.Server.ConversationEventsTest do
  # Slice 4 (card 3695): reconnect/replay from the journal. Not async: creates
  # agents and writes their JSONL.
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, ConversationStore, Dispatch}

  test "events pages the raw journal and after: walks forward" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)

    :ok = ConversationStore.append_message(%{role: "user", text: "one"}, agent.id)
    :ok = ConversationStore.append_message(%{role: "assistant", text: "two"}, agent.id)

    :ok =
      ConversationStore.append_inbox(%{id: "in1", sender: "peer", text: "hi", hops: 0}, agent.id)

    assert {:ok, %{events: events, cursor: cursor, has_more: false}} =
             ConversationStore.events(agent.id)

    kinds = Enum.map(events, & &1["event"])
    assert "message" in kinds
    assert "inbox.enqueued" in kinds

    first = hd(events)

    assert {:ok, %{events: rest, has_more: false}} =
             ConversationStore.events(agent.id, after: first["at"])

    assert length(rest) == length(events) - 1
    refute Enum.any?(rest, &(&1["at"] == first["at"]))
    assert is_binary(cursor)
  end

  test "events on a missing journal is an empty page, not an error" do
    assert {:ok, %{events: [], cursor: nil, has_more: false}} =
             ConversationStore.events("no-such-agent-events")
  end

  test "limit pages and has_more reports the remainder" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)

    for i <- 1..5 do
      :ok = ConversationStore.append_message(%{role: "user", text: "m#{i}"}, agent.id)
    end

    assert {:ok, %{events: page, cursor: cursor, has_more: true}} =
             ConversationStore.events(agent.id, limit: 2)

    assert length(page) == 2

    assert {:ok, %{events: next, has_more: has_more}} =
             ConversationStore.events(agent.id, after: cursor, limit: 10)

    assert length(next) == 3
    refute has_more
  end

  test "conversation.events is a supported dispatch method" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)
    :ok = ConversationStore.append_message(%{role: "user", text: "wire"}, agent.id)

    assert %{events: events, has_more: false} =
             Dispatch.handle(%{
               "id" => "ev-1",
               "method" => "conversation.events",
               "params" => %{"agent_id" => agent.id, "limit" => 50}
             })

    assert Enum.any?(events, &(&1["event"] == "message" and &1["text"] == "wire"))
  end

  test "Brood.journal/2 reads the same page the store returns" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)
    :ok = ConversationStore.append_message(%{role: "user", text: "repl"}, agent.id)

    assert {:ok, via_store} = ConversationStore.events(agent.id)
    assert {:ok, via_repl} = Brood.journal(agent.id)
    assert via_repl.events == via_store.events
  end
end
