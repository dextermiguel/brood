defmodule Brood.Server.ContextWebBoundaryTest do
  # Card 3638: the composer's ring and popover read a `context` field on the
  # conversation payload. context_meter_test.exs already pins the internal
  # accounting (Conversation.context/1); these tests pin the boundary the web
  # UI actually crosses — the same accounting reaching conversation.get's
  # `conversation.context`, the "assistant.completed" SSE broadcast, and the
  # "metadata.updated" broadcast a model switch fires — so the browser is
  # never left with fabricated or stale numbers.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}
  alias Brood.Server.Provider.Router

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-context-web-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    File.mkdir_p!(state_dir)
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      File.rm_rf(state_dir)

      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)

    :ok
  end

  defp assert_eventually(check, attempts \\ 60)

  defp assert_eventually(check, attempts) when attempts > 0 do
    if check.() do
      :ok
    else
      Process.sleep(25)
      assert_eventually(check, attempts - 1)
    end
  end

  defp assert_eventually(_check, 0), do: flunk("condition did not become true")

  test "conversation.get's context field is the genuine accounting, not a fabricated or partial one" do
    agent_id = "context-web-snapshot"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 42_000}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    report = Conversation.context(conversation)
    web_context = Conversation.snapshot(conversation).context

    # Same numbers as the internal accounting the terminal bar already trusts
    # — the composer ring must never show a number Brood.context/0 disagrees
    # with, only the `?`-suffixed key renamed for JSON.
    assert web_context.used == report.used
    assert web_context.used == 42_000
    assert web_context.limit == report.limit
    assert web_context.limit == Router.context_limit("openai", "gpt-5.2")
    assert web_context.headroom == report.headroom
    assert web_context.used_pct == report.used_pct
    assert web_context.compacts_at == report.compacts_at
    assert web_context.compact_ratio == report.compact_ratio
    assert web_context.headroom_to_compact == report.headroom_to_compact
    assert web_context.compact_imminent == report.compact_imminent
    assert web_context.source == :measured
  end

  test "assistant.completed carries fresh accounting, so an SSE client never freezes on stale numbers after a turn" do
    agent_id = "context-web-turn"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 55_000}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("hello", conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed", context: pushed}}, 1_000

    assert pushed.used == 55_000
    assert pushed.limit == Router.context_limit("openai", "gpt-5.2")
    assert pushed.source == :measured
    assert pushed == Conversation.snapshot(conversation).context
  end

  test "snapshot and context stay fast when a large agent fleet would make prompt compose expensive" do
    agent_id = "context-web-fleet"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 33_000}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    agents_root = Path.join(System.get_env("BROOD_STATE_DIR"), "agents")
    File.mkdir_p!(agents_root)

    {_, 0} =
      System.cmd("bash", [
        "-lc",
        "mkdir -p #{agents_root}/fleet-{1..8000} && for d in #{agents_root}/fleet-*; do : > \"$d/conversation.jsonl\"; done"
      ])

    {usec, {web_context, report}} =
      :timer.tc(fn ->
        {Conversation.snapshot(conversation).context, Conversation.context(conversation)}
      end)

    assert usec < 2_000_000
    assert web_context.used == report.used
    assert web_context.used == 33_000
    assert web_context.limit == report.limit
    assert web_context.limit == Router.context_limit("openai", "gpt-5.2")
    assert web_context.headroom == report.headroom
    assert web_context.used_pct == report.used_pct
    assert web_context.compacts_at == report.compacts_at
    assert web_context.compact_ratio == report.compact_ratio
    assert web_context.headroom_to_compact == report.headroom_to_compact
    assert web_context.compact_imminent == report.compact_imminent
    assert web_context.source == :measured
  end

  test "a model switch pushes the new model's real limit via metadata.updated, not the old model's" do
    agent_id = "context-web-switch"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 10_000}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    :ok = Conversation.subscribe(self(), conversation)
    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-4-5"})
    :ok = Conversation.reload_settings(conversation)

    assert_receive {:conversation_event, %{event: "metadata.updated", context: pushed}}, 1_000

    new_limit = Router.context_limit("anthropic", "claude-sonnet-4-5")
    old_limit = Router.context_limit("openai", "gpt-5.2")

    assert pushed.limit == new_limit
    refute pushed.limit == old_limit
    assert pushed.source == :estimated
    assert Conversation.snapshot(conversation).context.limit == new_limit
  end
end
