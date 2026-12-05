defmodule Brood.Server.AgentsForkTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, ConversationStore}

  test "fork copies a transcript prefix onto a new agent" do
    {:ok, source} = Agents.create()
    on_exit(fn -> Agents.delete(source.id) end)

    prefix = [
      %{role: "user", text: "first turn"},
      %{role: "assistant", text: "got it"},
      %{role: "user", text: "second turn"}
    ]

    Enum.each(prefix, &ConversationStore.append_message(&1, source.id))

    assert {:ok, %{agent: forked, conversation: seeded}} = Agents.fork(source.id, 1)
    on_exit(fn -> Agents.delete(forked.id) end)

    assert forked.id != source.id
    assert Enum.map(seeded.messages, & &1[:text]) == ["first turn", "got it"]
  end

  test "fork rejects an unknown source" do
    assert {:error, "unknown agent"} = Agents.fork("AAAAAAAAAAAAAAAAAAAAAA", 0)
  end
end
