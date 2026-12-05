defmodule Brood.Server.LatencyTelemetryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore, Metrics}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    Metrics.reset()

    on_exit(fn ->
      Metrics.reset()
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  def forward_first_token(_event, measurements, metadata, receiver) do
    send(receiver, {:first_token, measurements, metadata})
  end

  @tag :tmp_dir
  test "transcript replay reports loaded bytes and missing journals" do
    agent_id = "load-metrics-#{System.unique_integer([:positive])}"
    message = %{role: "user", text: "durable input"}
    :ok = ConversationStore.append_message(message, agent_id)

    assert {:ok, %{messages: [%{role: "user", text: "durable input"}]}} =
             ConversationStore.load_with_context(agent_id)

    assert {:ok, %{messages: []}} = ConversationStore.load_with_context(agent_id <> "-missing")

    report = Metrics.report().transcript
    assert report.loads == 2
    assert report.loaded == 1
    assert report.missing == 1
    assert report.errors == 0
    assert report.bytes > 0
    assert report.load_duration_ms.count == 2
  end

  @tag :tmp_dir
  test "the first visible assistant delta reports latency from the original submit" do
    agent_id = "first-token-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{name: agent_id})
    parent = self()

    inference = fn _messages, on_delta, _on_tool ->
      on_delta.("  ")
      on_delta.("hello")
      on_delta.(" world")
      send(parent, :inference_finished)
      {:ok, "hello world"}
    end

    handler_id = "latency-telemetry-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:brood, :conversation, :first_token],
        &__MODULE__.forward_first_token/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: agent_id,
        register?: false
      )

    submitted_at =
      System.monotonic_time() - System.convert_time_unit(20, :millisecond, :native)

    assert {:ok, _snapshot} =
             Conversation.submit("go", conversation, submitted_at: submitted_at)

    assert_receive :inference_finished, 1_000
    assert_receive {:first_token, %{duration: duration}, %{agent_id: ^agent_id}}, 1_000
    assert System.convert_time_unit(duration, :native, :millisecond) >= 20
    refute_receive {:first_token, _, _}, 50

    report = Metrics.report().conversation
    assert report.first_tokens == 1
    assert report.submit_to_first_token_ms.count == 1
    assert report.submit_to_first_token_ms.max >= 20
  end
end
