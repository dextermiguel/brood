defmodule Brood.Server.TurnSpeedTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}
  alias Brood.Server.Provider.Timing

  # Per-turn generation speed must be observable server-side, not only in the
  # TUI's transient stats row: on the `assistant.completed` event, on
  # `Conversation.snapshot/1`, and in the journaled settle record for that
  # turn - and only for that turn.

  setup do
    agent = "turn-speed-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent, %{name: agent})
    {:ok, agent: agent}
  end

  defp start(agent, inference, opts \\ []) do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: Keyword.get(opts, :store, false),
        agent_id: agent,
        register?: false
      )

    :ok = Conversation.subscribe(self(), conversation)
    conversation
  end

  defp complete_turn(conversation) do
    {:ok, _} = Conversation.submit("go", conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed", metadata: metadata}},
                   2_000

    metadata
  end

  # Scripted multi-turn inference: the Nth call runs the Nth function.
  defp scripted(turns) do
    counter = :counters.new(1, [])

    fn messages, on_delta, on_tool ->
      :counters.add(counter, 1, 1)
      Enum.at(turns, :counters.get(counter, 1) - 1).(messages, on_delta, on_tool)
    end
  end

  defp journaled_metrics(agent) do
    {:ok, %{events: events}} = ConversationStore.events(agent, limit: 10_000)

    events
    |> Enum.filter(&(&1["event"] == "conversation.metadata"))
    |> Enum.map(&get_in(&1, ["metadata", "response_metrics"]))
    |> Enum.reject(&is_nil/1)
  end

  defp streamed(tokens, sleep_ms) do
    fn _messages, on_delta, _on_tool ->
      on_delta.("x")
      Process.sleep(sleep_ms)
      {:ok, %{text: "x", input_tokens: 3, output_tokens: tokens}}
    end
  end

  test "a streamed turn with output carries a rate derived from its own duration", %{
    agent: agent
  } do
    conversation = start(agent, streamed(40, 50))
    event_metadata = complete_turn(conversation)
    metrics = Conversation.snapshot(conversation).response_metrics

    assert metrics.output_tokens == 40
    assert is_integer(metrics.ttft_ms)
    assert metrics.duration_ms >= 50
    assert metrics.output_tokens_per_sec == round(40 * 1000 / metrics.duration_ms)
    assert metrics.output_tokens_per_sec > 0
    assert event_metadata.output_tokens_per_sec == metrics.output_tokens_per_sec
  end

  test "a turn that reports no output tokens has no rate rather than a zero", %{agent: agent} do
    conversation = start(agent, fn _messages, _on_delta, _on_tool -> {:ok, %{text: "done"}} end)
    event_metadata = complete_turn(conversation)
    metrics = Conversation.snapshot(conversation).response_metrics

    assert is_integer(metrics.duration_ms)
    assert metrics.output_tokens_per_sec == nil
    assert event_metadata.output_tokens_per_sec == nil
  end

  test "a final round already reported mid-turn is not counted twice", %{agent: agent} do
    # Provider.Loop reports a round via metadata.updated, then settles with the
    # same round and account_final_usage?: false (e.g. a question-halted round).
    inference = fn _messages, on_delta, on_tool ->
      on_delta.("x")
      on_tool.(%{event: "metadata.updated", metadata: %{input_tokens: 3, output_tokens: 40}})
      Process.sleep(20)
      {:ok, %{text: "x", input_tokens: 3, output_tokens: 40, account_final_usage?: false}}
    end

    conversation = start(agent, inference)
    event_metadata = complete_turn(conversation)
    metrics = Conversation.snapshot(conversation).response_metrics

    assert metrics.output_tokens == 40
    assert metrics.output_tokens_per_sec == round(40 * 1000 / metrics.duration_ms)
    assert event_metadata.output_tokens_per_sec == metrics.output_tokens_per_sec
  end

  test "each settled turn is journaled once with its own speed", %{agent: agent} do
    on_exit(fn -> File.rm(ConversationStore.path(agent)) end)

    second_turn = fn _messages, on_delta, on_tool ->
      on_delta.("y")
      # Mid-turn metadata writes must not re-journal the first turn's speed.
      on_tool.(%{event: "metadata.updated", metadata: %{input_tokens: 4, output_tokens: 7}})
      Process.sleep(10)
      on_tool.(%{event: "metadata.updated", metadata: %{input_tokens: 5, output_tokens: 5}})
      Process.sleep(10)
      {:ok, %{text: "y", input_tokens: 5, output_tokens: 5, account_final_usage?: false}}
    end

    conversation = start(agent, scripted([streamed(30, 20), second_turn]), store: true)
    complete_turn(conversation)
    first = Conversation.snapshot(conversation).response_metrics
    complete_turn(conversation)
    second = Conversation.snapshot(conversation).response_metrics

    assert second.output_tokens == 12

    assert [journaled_first, journaled_second] = journaled_metrics(agent)
    assert journaled_first["output_tokens"] == 30
    assert journaled_first["output_tokens_per_sec"] == first.output_tokens_per_sec
    assert journaled_second["output_tokens"] == 12
    assert journaled_second["output_tokens_per_sec"] == second.output_tokens_per_sec
  end

  test "a failed turn leaves no previous turn's speed behind", %{agent: agent} do
    on_exit(fn -> File.rm(ConversationStore.path(agent)) end)

    failing = fn _messages, on_delta, on_tool ->
      on_delta.("z")
      on_tool.(%{event: "metadata.updated", metadata: %{input_tokens: 4, output_tokens: 9}})
      {:error, "provider exploded"}
    end

    conversation = start(agent, scripted([streamed(30, 10), failing]), store: true)
    complete_turn(conversation)
    assert Conversation.snapshot(conversation).response_metrics.output_tokens == 30

    {:ok, _} = Conversation.submit("again", conversation)
    assert_receive {:conversation_event, %{event: "assistant.failed"}}, 2_000

    assert Conversation.snapshot(conversation).response_metrics == nil
    assert [%{"output_tokens" => 30}] = journaled_metrics(agent)
  end

  test "rate needs both a measured duration and measured output" do
    assert Timing.tokens_per_second(40, 1_000) == 40
    assert Timing.tokens_per_second(40, nil) == nil
    assert Timing.tokens_per_second(40, 0) == nil
    assert Timing.tokens_per_second(0, 1_000) == nil
    assert Timing.tokens_per_second(nil, 1_000) == nil
  end
end
