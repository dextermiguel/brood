defmodule Brood.Server.ConversationDeliverTest do
  # Slice 3 (card 3695): async backpressured delivery. Not async: some cases
  # suspend a Conversation process and swap BROOD_STATE_DIR.
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, Conversation, ConversationStore}

  test "deliver refuses an absent recipient without calling it" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}, 1_000

    assert {:error, :absent} = Conversation.deliver("peer", "hello", 0, dead)
  end

  test "deliver retries a mailbox at the backlog limit" do
    parent = self()
    recipient = spawn(fn -> relay_deliveries(parent) end)
    :erlang.suspend_process(recipient)

    for _ <- 1..1_024, do: send(recipient, :backlog)

    assert {:ok, :retrying} = Conversation.deliver("peer", "one more", 0, recipient)
    refute_receive {:delivered, "one more"}, 25

    :erlang.resume_process(recipient)
    assert_receive {:delivered, "one more"}, 2_000
    Process.exit(recipient, :kill)
  end

  test "committing input does not wait for a busy REPL" do
    {:ok, repl} = Brood.Server.AgentRepl.start_link(agent_id: nil)
    :erlang.suspend_process(repl)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        repl: repl,
        inference: fn _ -> {:ok, "done"} end,
        store: false
      )

    started = System.monotonic_time(:millisecond)
    assert {:ok, _snapshot} = Conversation.submit("hello", conversation)
    assert System.monotonic_time(:millisecond) - started < 500

    :erlang.resume_process(repl)
    GenServer.stop(conversation)
    GenServer.stop(repl)
  end

  test "a herd of senders is accepted without blocking and every item is journaled" do
    id = "deliver-herd-#{System.unique_integer([:positive])}"

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: id,
        inference: fn _ -> {:ok, "done"} end,
        store: true
      )

    :erlang.suspend_process(conversation)

    started = System.monotonic_time(:millisecond)

    results =
      1..32
      |> Task.async_stream(
        fn i -> Conversation.deliver("peer-#{i}", "msg-#{i}", 0, conversation) end,
        timeout: 200,
        max_concurrency: 32
      )
      |> Enum.map(fn {:ok, result} -> result end)

    elapsed = System.monotonic_time(:millisecond) - started

    assert Enum.all?(results, &(&1 == {:ok, :accepted}))
    # The old path was GenServer.call(..., 5000). A herd must not wait on it.
    assert elapsed < 500

    :erlang.resume_process(conversation)
    # A snapshot call is queued behind the casts, so it observes them applied.
    _ = Conversation.snapshot(conversation)

    {:ok, %{events: events}} = ConversationStore.events(id)
    enqueued = Enum.filter(events, &(&1["event"] == "inbox.enqueued"))
    assert length(enqueued) == 32

    assert Enum.map(enqueued, & &1["inbox"]["text"]) |> Enum.sort() ==
             Enum.map(1..32, &"msg-#{&1}") |> Enum.sort()

    GenServer.stop(conversation)
  end

  defp relay_deliveries(parent) do
    receive do
      {:"$gen_cast", {:deliver, _sender, text, _hops, _attachments}} ->
        send(parent, {:delivered, text})
        relay_deliveries(parent)

      _other ->
        relay_deliveries(parent)
    end
  end

  test "Agents.send accepts into a live recipient and the next snapshot sees it" do
    {:ok, sender} = Agents.create()
    _ = Agents.context(sender.id)
    {:ok, recipient} = Agents.create()
    _ = Agents.context(recipient.id)
    on_exit(fn -> Agents.delete(sender.id) end)
    on_exit(fn -> Agents.delete(recipient.id) end)

    assert :ok = Agents.send(sender.id, recipient.id, "async hello", 0)

    {:ok, snap} = Agents.snapshot(recipient.id)

    assert Enum.any?(snap.queued_messages ++ snap.messages, fn m ->
             is_map(m) and is_binary(m[:text]) and m.text =~ "async hello"
           end)
  end
end
