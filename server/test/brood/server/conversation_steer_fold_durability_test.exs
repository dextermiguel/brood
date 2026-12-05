defmodule Brood.Server.ConversationSteerFoldDurabilityTest do
  # Board card 3691: a cancel or a model/settings-switch restart folds the
  # steer_queue into `inbox`. Steer items are control input with no `:id` and
  # were never journaled, so a naive fold produced a phantom queue_count with no
  # durable `inbox.enqueued` backing: it inflated the badge, diverged from disk,
  # and vanished on the next restart. These tests exercise the real Conversation
  # cancel and reload_settings paths against a persisted journal and assert the
  # end-state invariant: an idle agent's live inbox is fully reproducible by
  # ConversationStore replay over its own journal (every inbox item has a
  # matching durable inbox.enqueued), and the folded messages actually survive a
  # reload and deliver rather than being stranded.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-steer-fold-#{System.unique_integer([:positive])}")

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

    :ok
  end

  defp blocking_inference(parent) do
    fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end
  end

  defp ids(items), do: items |> Enum.map(& &1.id) |> MapSet.new()
  defp texts(items), do: items |> Enum.map(& &1.text) |> Enum.sort()

  test "cancel preserves durable peer messages in the steering lane across replay" do
    parent = self()
    agent_id = "steer-fold-cancel"

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    assert {:ok, _} = Conversation.submit("turn1", conv)
    assert_receive {:inference_started, _task1, _}, 1_000

    # Peer messages to a RUNNING recipient go through the steer path: they land
    # in steer_queue with no :id and are NOT journaled.
    assert {:ok, _} = Conversation.steer("peer-a", "alpha", 5, conv)
    assert {:ok, _} = Conversation.steer("peer-b", "beta", 6, conv)

    # A normal queued user message behind the run: this one is journaled.
    assert {:ok, %{queue_count: 1}} = Conversation.submit("queued", conv)

    assert {:ok, _} = Conversation.cancel(conv)

    cancelled = :sys.get_state(conv)
    live = cancelled.inbox ++ cancelled.steer_queue
    assert Conversation.snapshot(conv).queue_count == 1
    assert texts(cancelled.inbox) == ["queued"]
    assert texts(cancelled.steer_queue) == ["alpha", "beta"]
    assert Enum.all?(live, &is_binary(&1.id)), "a pending item is missing a durable id"

    # Every live lane is fully reproducible by replaying the journal.
    replayed = elem(ConversationStore.load_with_context(agent_id), 1).inbox
    assert length(replayed) == length(live)
    assert ids(replayed) == ids(live)
    assert texts(replayed) == ["alpha", "beta", "queued"]

    # They survive a real reload as a restored queue. A process start must
    # not infer — leftover work stays queued until something live asks.
    :ok = GenServer.stop(conv)

    {:ok, reloaded} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    snap = Conversation.snapshot(reloaded)
    assert snap.status == "idle"
    assert snap.queue_count == 1
    assert snap.steer_count == 2
    assert texts(:sys.get_state(reloaded).inbox) == ["queued"]
    assert texts(:sys.get_state(reloaded).steer_queue) == ["alpha", "beta"]
    refute_receive {:inference_started, _task, _messages}, 200

    send(reloaded, :resume_inbox)
    delivered = drain_to_idle(reloaded, parent, [])

    # Delivered peer messages carry a `[from: peer]` prefix; the point is that
    # every folded item actually resumes and is delivered, not stranded.
    for fragment <- ["alpha", "beta", "queued"] do
      assert Enum.any?(delivered, &String.contains?(&1, fragment)),
             "folded message #{inspect(fragment)} was stranded across reload"
    end

    assert Conversation.snapshot(reloaded).queue_count == 0
  end

  test "model-switch restart folds unjournaled steer items into a durable inbox that replay reproduces" do
    parent = self()
    agent_id = "steer-fold-restart"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    assert {:ok, _} = Conversation.submit("long task", conv)
    assert_receive {:inference_started, task1, _}, 1_000
    first_ref = Process.monitor(task1)

    # Steer two peers into the busy run, then switch the model: the in-flight
    # run is killed and restarted, folding steer_queue into inbox.
    assert {:ok, _} = Conversation.steer("peer-a", "alpha", 5, conv)
    assert {:ok, _} = Conversation.steer("peer-b", "beta", 6, conv)

    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-4-5"})
    assert :ok = Conversation.reload_settings(conv)

    assert_receive {:DOWN, ^first_ref, :process, ^task1, _}, 1_000
    # The restarted run begins with the two steer items now queued behind it.
    assert_receive {:inference_started, task2, _}, 1_000

    live = Conversation.inbox(conv)
    assert length(live) == 2
    assert Enum.all?(live, &is_binary(&1.id)), "a folded inbox item is missing a durable id"
    assert texts(live) == ["alpha", "beta"]

    replayed = elem(ConversationStore.load_with_context(agent_id), 1).inbox
    assert length(replayed) == length(live)
    assert ids(replayed) == ids(live)

    # Let the restarted run settle so nothing leaks.
    send(task2, {:finish, "done on new model"})
    _ = drain_to_idle(conv, parent, [])
    assert Conversation.snapshot(conv).queue_count == 0
  end

  test "steer-only cancellation remains durable without creating queue entries" do
    parent = self()
    agent_id = "steer-fold-invariant"

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    assert {:ok, _} = Conversation.submit("turn1", conv)
    assert_receive {:inference_started, _task, _}, 1_000

    # The reported real case: an idle hub whose whole inbox is folded steer
    # traffic, every item a distinct peer sender.
    for i <- 1..5 do
      assert {:ok, _} = Conversation.steer("peer-#{i}", "msg-#{i}", i, conv)
    end

    assert {:ok, _} = Conversation.cancel(conv)

    # Cancel leaves the agent idle (all task slots nil).
    snapshot = Conversation.snapshot(conv)
    assert snapshot.status == "idle"

    state = :sys.get_state(conv)
    replayed = elem(ConversationStore.load_with_context(agent_id), 1).inbox

    assert snapshot.queue_count == 0
    assert snapshot.steer_count == 5
    assert state.inbox == []
    assert length(state.steer_queue) == length(replayed)
    assert ids(state.steer_queue) == ids(replayed)
    assert Enum.all?(state.steer_queue, &is_binary(&1.id))
  end

  test "a peer steer to a RUNNING recipient is journaled on arrival, before any fold" do
    parent = self()
    agent_id = "steer-arrival-journal"

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    assert {:ok, _} = Conversation.submit("turn1", conv)
    assert_receive {:inference_started, _task, _}, 1_000

    # The exact path Agents.deliver_message takes to a RUNNING recipient: steer.
    assert {:ok, _} = Conversation.steer("peer-a", "alpha", 5, conv)

    snap = Conversation.snapshot(conv)
    assert snap.status == "running"
    # Steer keeps its own lane — a steer is not a queued message.
    assert snap.steer_count == 1
    assert snap.queue_count == 0

    # Boundary under test: durability is independent of run-state. The steer is
    # on disk NOW, before any cancel/settle fold, reproducible by replay with a
    # durable id.
    journaled = ConversationStore.journaled_inbox(agent_id)
    assert [%{text: "alpha", id: id}] = journaled
    assert is_binary(id)
    assert ids(journaled) == ids(elem(ConversationStore.load_with_context(agent_id), 1).inbox)
  end

  test "a steered message survives settle: journaled on arrival, delivered mid-drain, idle invariant holds" do
    parent = self()
    agent_id = "steer-settle-invariant"

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    assert {:ok, _} = Conversation.submit("turn1", conv)
    assert_receive {:inference_started, task1, _}, 1_000

    assert {:ok, _} = Conversation.steer("peer-a", "alpha", 5, conv)
    # Journaled on arrival even though this run settles normally (no cancel).
    assert length(ConversationStore.journaled_inbox(agent_id)) == 1

    # Settle the running turn: the steer drains at the settle boundary and
    # starts its own run — steer semantics (it actually gets delivered) hold.
    send(task1, {:finish, "first done"})
    assert_receive {:inference_started, task2, msgs2}, 1_000

    assert Enum.any?(msgs2, fn
             %{role: "user", text: t} -> String.contains?(t, "alpha")
             _ -> false
           end)

    # Finish the steer's own run so the agent reaches true rest. If the at-rest
    # invariant diverged, enforce_at_rest would raise in the settle handler and
    # crash the process, so reaching a live idle snapshot is the assertion.
    send(task2, {:finish, "steer handled"})
    assert :ok = wait_for_idle(conv)

    snap = Conversation.snapshot(conv)
    assert snap.status == "idle"
    # queue_count is a projection of the journal: at rest the steer is retired.
    assert snap.queue_count == 0
    assert Conversation.inbox(conv) == []
    assert ConversationStore.journaled_inbox(agent_id) == []
  end

  test "queue_count counts only the user queue while every delivery lane is journaled" do
    parent = self()
    agent_id = "steer-queue-projection"

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        inference: blocking_inference(parent),
        store: true,
        agent_id: agent_id
      )

    assert {:ok, _} = Conversation.submit("turn1", conv)
    assert_receive {:inference_started, _task, _}, 1_000

    assert {:ok, _} = Conversation.steer("peer-a", "steered", 5, conv)
    assert {:ok, %{queue_count: 1}} = Conversation.submit("queued", conv)

    snap = Conversation.snapshot(conv)
    # queue_count is the user lane only; the steer sits in its own lane.
    assert snap.queue_count == 1
    assert snap.steer_count == 1

    # But BOTH lanes are durable: the journal holds the steer and the queued
    # message, so delivery durability never depended on which lane it took.
    journaled = ConversationStore.journaled_inbox(agent_id)
    assert length(journaled) == 2
    assert texts(journaled) == ["queued", "steered"]
  end

  # Polls the conversation to a live idle snapshot. Settle runs asynchronously
  # after a task finishes; if the at-rest guard raises, the process dies and
  # snapshot exits instead of ever reporting idle.
  defp wait_for_idle(conv, tries \\ 100) do
    case Conversation.snapshot(conv).status do
      "idle" ->
        :ok

      _ when tries > 0 ->
        Process.sleep(10)
        wait_for_idle(conv, tries - 1)

      _ ->
        :timeout
    end
  end

  # Drains a reloaded conversation to idle, finishing each resumed run and
  # collecting the user-authored texts that were delivered.
  defp drain_to_idle(conv, parent, acc) do
    receive do
      {:inference_started, task, messages} ->
        delivered =
          for %{role: "user", text: text} <- messages, reduce: acc do
            seen -> if text in seen, do: seen, else: [text | seen]
          end

        send(task, {:finish, "ok"})
        drain_to_idle(conv, parent, delivered)
    after
      300 -> acc
    end
  end
end
