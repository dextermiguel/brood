defmodule Brood.Server.ConversationUnmockedInferenceTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}

  setup do
    agent = "test-agent-#{System.unique_integer([:positive])}"

    :ok =
      AgentMetadata.update(agent, %{name: agent, provider: "openrouter", model: "openai/gpt-5.2"})

    {:ok, agent: agent}
  end

  test "unmocked inference in test fails closed instead of hitting live provider", %{agent: agent} do
    # When default_inference is :forbidden, starting inference without a mock raises
    Application.put_env(:brood_server, :default_inference, :forbidden)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: nil,
        store: false,
        agent_id: agent,
        register?: false
      )

    # Submitting a message triggers start_inference_task, which runs infer(nil, ...) in a Task
    Process.flag(:trap_exit, true)

    # Capture log to verify the failure raises the expected error
    assert ExUnit.CaptureLog.capture_log(fn ->
             assert {:ok, _} = Conversation.submit("test message", conversation)
             # Wait for the task to crash and report
             Process.sleep(50)
           end) =~ "Live inference is disabled in test"
  end

  test "default_inference function overrides nil inference cleanly", %{agent: agent} do
    test_pid = self()

    Application.put_env(:brood_server, :default_inference, fn messages ->
      send(test_pid, {:custom_inference_called, messages})
      {:ok, %{text: "mocked reply"}}
    end)

    on_exit(fn ->
      Application.put_env(:brood_server, :default_inference, :forbidden)
    end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: nil,
        store: false,
        agent_id: agent,
        register?: false
      )

    assert {:ok, _} = Conversation.submit("hello custom mock", conversation)
    assert_receive {:custom_inference_called, _messages}, 1_000

    # Wait for turn to settle
    Process.sleep(50)
    snapshot = Conversation.snapshot(conversation)
    assert snapshot.status == "idle"
    assert Enum.any?(snapshot.messages, &(&1.role == "assistant" and &1.text == "mocked reply"))
  end

  test "ambient provider API keys are stripped in test by default" do
    ambient = Application.get_env(:brood_server, :ambient_live_keys, %{})

    # If the developer had OPENROUTER_API_KEY exported in their shell,
    # verify it is in ambient_live_keys but stripped from the active System environment
    for {var, _val} <- ambient do
      assert System.get_env(var) == nil, "Expected #{var} to be stripped from test environment"
    end
  end
end
