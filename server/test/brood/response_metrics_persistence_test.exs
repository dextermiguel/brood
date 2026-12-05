defmodule Brood.Server.ResponseMetricsTransientTest do
  use ExUnit.Case, async: false

  alias Brood.Server.ConversationStore

  setup do
    previous = System.get_env("BROOD_STATE_DIR")

    state =
      Path.join(System.tmp_dir!(), "brood-response-metrics-23426")

    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")

      File.rm_rf(state)
    end)

    {:ok, agent_id: "response-metrics-23490"}
  end

  test "assistant response metrics do not become transcript content", %{agent_id: agent_id} do
    message = %{
      role: "assistant",
      text: "done",
      response_metrics: %{ttft_ms: 125, duration_ms: 2_000, output_tokens: 50}
    }

    :ok = ConversationStore.append_message(message, agent_id)

    assert {:ok, [restored]} = ConversationStore.load(agent_id)
    refute Map.has_key?(restored, :response_metrics)
  end

  test "invalid response metric fields do not leak into replay", %{agent_id: agent_id} do
    :ok =
      ConversationStore.append_message(
        %{role: "assistant", text: "done", response_metrics: %{duration_ms: "fast"}},
        agent_id
      )

    assert {:ok, [restored]} = ConversationStore.load(agent_id)
    refute Map.has_key?(restored, :response_metrics)
  end
end
