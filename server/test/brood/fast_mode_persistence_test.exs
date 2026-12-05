defmodule Brood.Server.FastModePersistenceTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}

  test "a completed provider response cannot reset the agent's Fast Mode choice" do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-fast-mode-#{System.unique_integer([:positive])}")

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

    :ok = AgentMetadata.create("fast-agent")
    :ok = AgentMetadata.update("fast-agent", %{fast_mode: true})

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: "fast-agent",
        store: false,
        inference: fn _messages ->
          # Simulates a provider response that reports a normal service tier.
          {:ok, %{text: "done", service_tier: "default", fast_mode: false}}
        end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, %{status: "running"}} = Conversation.submit("continue", conversation)

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", metadata: %{fast_mode: true}}}

    assert %{fast_mode: true} = Conversation.snapshot(conversation)
  end
end
