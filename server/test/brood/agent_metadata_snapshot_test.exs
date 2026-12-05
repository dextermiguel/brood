defmodule Brood.Server.AgentMetadataSnapshotTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}

  test "a newly loaded agent snapshot exposes its persisted model settings" do
    state_dir =
      Path.join(
        System.tmp_dir!(),
        "brood-agent-metadata-#{System.unique_integer([:positive])}"
      )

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

    :ok = AgentMetadata.create("configured-agent")

    :ok =
      AgentMetadata.update("configured-agent", %{
        model: "gpt-5.6-terra",
        effort: "high",
        fast_mode: true
      })

    {:ok, conversation} =
      Conversation.start_link(name: nil, store: false, agent_id: "configured-agent")

    assert %{
             agent_id: "configured-agent",
             model: "gpt-5.6-terra",
             effort: "high",
             fast_mode: true
           } =
             Conversation.snapshot(conversation)
  end
end
