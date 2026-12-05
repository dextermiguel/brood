defmodule Brood.Server.WebMessageBoundaryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, ConversationStore, Dispatch}

  test "the web RPC methods submit durably before acknowledging and replay after restart" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    assert %{agents: agents} =
             Dispatch.handle(%{"id" => "web-list", "method" => "agents.list"})

    assert Enum.any?(agents, &(&1.id == agent.id))

    assert %{conversation: submitted} =
             Dispatch.handle(%{
               "id" => "web-send",
               "method" => "conversation.send",
               "params" => %{"agent_id" => agent.id, "text" => "persist from browser"}
             })

    assert Enum.any?(submitted.messages, fn message ->
             message.role == "user" and message.text == "persist from browser"
           end)

    # The protocol response comes only after enqueue_message has appended the
    # inbox and user row. Stop the process to force the next GET through JSONL
    # replay rather than allowing an in-memory snapshot to satisfy the test.
    assert File.exists?(ConversationStore.path(agent.id))
    assert {:ok, _summary} = Agents.stop(agent.id)

    assert %{conversation: restored} =
             Dispatch.handle(%{
               "id" => "web-get-after-restart",
               "method" => "conversation.get",
               "params" => %{"agent_id" => agent.id, "limit" => 250}
             })

    assert Enum.any?(restored.messages, fn message ->
             message.role == "user" and message.text == "persist from browser"
           end)
  end
end
