defmodule Brood.Server.IdentityNoticeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, Identity, Paths}

  @marker "Identity not claimed"

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-identity-#{System.unique_integer([:positive])}")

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

  defp capture_inference(parent) do
    fn messages ->
      send(parent, {:payload, messages})
      {:ok, "ack"}
    end
  end

  defp start(agent, opts \\ []) do
    {:ok, conversation} =
      Conversation.start_link(
        [name: nil, agent_id: agent, store: true, inference: capture_inference(self())] ++ opts
      )

    :ok = Conversation.subscribe(self(), conversation)
    conversation
  end

  defp notice?(message), do: String.contains?(to_string(message[:text]), @marker)

  test "unnamed root agent gets the notice immediately before the user message" do
    agent = "unnamed-root"
    :ok = AgentMetadata.create(agent)
    conversation = start(agent)

    _ = Conversation.submit("diagnose the daemon", conversation)
    assert_receive {:payload, messages}, 2_000

    users = Enum.filter(messages, &(&1[:role] == "user"))
    assert Enum.count(users, &notice?/1) == 1

    # Order is the whole point: the nudge is read on the way into the request,
    # and the user's own words keep the recency position.
    notice_at = Enum.find_index(messages, &notice?/1)
    user_at = Enum.find_index(messages, &(&1[:text] == "diagnose the daemon"))
    assert notice_at == user_at - 1
    assert user_at == length(messages) - 1
  end

  test "the notice never reaches the durable transcript or the client" do
    agent = "unnamed-store"
    :ok = AgentMetadata.create(agent)
    conversation = start(agent)

    _ = Conversation.submit("hello", conversation)
    assert_receive {:payload, _}, 2_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 2_000

    # No client ever renders it.
    events =
      for {:conversation_event, %{event: "message.created", message: m}} <- drain_mailbox(),
          do: to_string(m[:text])

    refute Enum.any?(events, &String.contains?(&1, @marker))

    # Nor does it enter in-memory history or the JSONL on disk.
    snapshot = Conversation.snapshot(conversation)
    refute Enum.any?(snapshot.messages, &String.contains?(to_string(&1[:text]), @marker))

    log = Path.join([Paths.state_dir(), "agents", agent, "conversation.jsonl"])
    assert File.exists?(log)
    refute File.read!(log) =~ @marker
    assert File.read!(log) =~ "hello"
  end

  test "the notice is transient: it is not replayed once a name is claimed" do
    agent = "claims-a-name"
    :ok = AgentMetadata.create(agent)
    conversation = start(agent)

    _ = Conversation.submit("first", conversation)
    assert_receive {:payload, first}, 2_000
    assert Enum.any?(first, &notice?/1)

    # Standing in for Brood.identify/2: the predicate is metadata, reloaded per
    # dispatch, so the notice self-clears with nothing to clean up.
    :ok = AgentMetadata.update(agent, %{name: "daemon-health"})

    _ = Conversation.submit("second", conversation)
    assert_receive {:payload, second}, 2_000
    refute Enum.any?(second, &notice?/1)

    # And the earlier round's notice left no residue in the replayed history.
    assert Enum.count(second, &notice?/1) == 0
    assert Enum.any?(second, &(&1[:text] == "first"))
  end

  test "named agents and subagents are never nudged" do
    named = "already-named"
    :ok = AgentMetadata.create(named, %{name: "payments-api"})
    c1 = start(named)
    _ = Conversation.submit("go", c1)
    assert_receive {:payload, m1}, 2_000
    refute Enum.any?(m1, &notice?/1)

    # A spawned worker's parent-assigned brief is its intended identity.
    sub = "spawned-worker"
    :ok = AgentMetadata.create(sub, %{subagent: true, parent_id: named})
    c2 = start(sub)
    _ = Conversation.submit("go", c2)
    assert_receive {:payload, m2}, 2_000
    refute Enum.any?(m2, &notice?/1)
  end

  test "an agent whose name fell back to its own id still counts as unclaimed" do
    # AgentMetadata.create/2 writes an empty name, but the load fallback
    # substitutes the agent id. Both mean "never claimed a lane".
    assert Identity.unclaimed?(%{name: ""}, "abc")
    assert Identity.unclaimed?(%{name: "abc"}, "abc")
    assert Identity.unclaimed?(%{name: nil}, "abc")
    refute Identity.unclaimed?(%{name: "checkout-flow"}, "abc")
    refute Identity.unclaimed?(%{name: "", subagent: true}, "abc")
  end

  test "insertion counts only real user turns, not tool results" do
    tool_round = [
      %{role: "user", text: "do it"},
      %{role: "assistant", text: "working"},
      %{role: "tool", text: "output"}
    ]

    assert Identity.trailing_user_count(tool_round) == 0

    user_run = tool_round ++ [%{role: "user", text: "a"}, %{role: "user", text: "b"}]
    assert Identity.trailing_user_count(user_run) == 2

    # Insertion clamps rather than crashing when the provider input is a
    # shorter delta than the durable message list.
    assert Identity.insert_before_trailing([:x], [:n], 5) == [:n, :x]
    assert Identity.insert_before_trailing([], [:n], 3) == [:n]
    assert Identity.insert_before_trailing([:a, :b, :c], [:n], 1) == [:a, :b, :n, :c]
  end

  defp drain_mailbox(acc \\ []) do
    receive do
      msg -> drain_mailbox([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
