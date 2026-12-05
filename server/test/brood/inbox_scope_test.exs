defmodule Brood.Server.InboxScopeTest do
  # Not async: swaps BROOD_STATE_DIR and drives the Agents registry directly.
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, Conversation}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()

    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)

    # The first operation starts the conversation, which is where the queue lives.
    assert {:ok, _} = Agents.inbox(agent.id)
    pid = :sys.get_state(Agents).agents[agent.id]
    assert is_pid(pid)

    {:ok, agent: agent, conversation: pid}
  end

  defp queue(pid, entries) do
    :sys.replace_state(pid, fn state -> %{state | inbox: entries} end)
  end

  @tag :tmp_dir
  test "a message the user queued is withheld from the agent until it is delivered",
       %{agent: agent, conversation: pid} do
    queue(pid, [
      %{id: "m1", sender: "user", text: "typed while you were running", hops: 8},
      %{id: "m2", sender: "peer-1", text: "worker report", hops: 7}
    ])

    # Queuing is the user's control over when this agent reads something. Peer
    # reports are what the accessor exists for and keep flowing.
    assert {:ok, visible} = Agents.inbox(agent.id)
    assert Enum.map(visible, & &1.text) == ["worker report"]

    # Withholding must not consume or reorder the queue: the user's message is
    # still owed, still first, and still shown to them as queued.
    assert Enum.map(Conversation.inbox(pid), & &1.sender) == ["user", "peer-1"]

    {:ok, snapshot} = Agents.snapshot(agent.id)

    assert Enum.any?(snapshot.queued_messages, &(&1.text =~ "typed while you were running")),
           "the terminal must still show the message sitting in the queue"
  end

  @tag :tmp_dir
  test "an inbox of nothing but queued user messages reads as empty, not as work to answer",
       %{agent: agent, conversation: pid} do
    queue(pid, [
      %{id: "m1", sender: "user", text: "first", hops: 8},
      %{id: "m2", sender: "user", text: "second", hops: 8}
    ])

    assert {:ok, []} = Agents.inbox(agent.id)
    assert length(Conversation.inbox(pid)) == 2
  end

  @tag :tmp_dir
  test "a stuffed background notice is not peer inbox work",
       %{agent: agent, conversation: pid} do
    queue(pid, [
      %{id: "m1", sender: "background", text: "suite finished", hops: 8},
      %{id: "m2", sender: "peer-1", text: "worker report", hops: 7}
    ])

    assert {:ok, visible} = Agents.inbox(agent.id)
    assert Enum.map(visible, & &1.text) == ["worker report"]
  end
end
