defmodule Brood.Server.ConversationMetadataPersistenceTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}
  alias Brood.Server.Provider.Router

  test "provider token usage survives a conversation process restart" do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-metadata-#{System.unique_integer([:positive])}")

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

    # Providers report runtime usage; the selected model's catalog/router limit
    # is authoritative for context_limit. The regression is that input_tokens
    # (and the derived limit) must reload from the transcript after a restart.
    inference = fn _ ->
      {:ok, %{text: "done", context_limit: 200_000, input_tokens: 81_000}}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: "durable-agent", inference: inference)

    assert {:ok, %{status: "running"}} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    snapshot = Conversation.snapshot(conversation)
    assert snapshot.input_tokens == 81_000

    assert snapshot.context_limit ==
             Router.context_limit(snapshot.provider, snapshot.model)

    :ok = GenServer.stop(conversation)

    {:ok, restored} =
      Conversation.start_link(name: nil, agent_id: "durable-agent", inference: inference)

    restored_snapshot = Conversation.snapshot(restored)
    assert restored_snapshot.input_tokens == 81_000
    assert restored_snapshot.context_limit == snapshot.context_limit
  end

  test "Claude provider session cursor survives a conversation process restart" do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-claude-session-#{System.unique_integer([:positive])}")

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

    agent_id = "claude-session-agent"
    :ok = AgentMetadata.update(agent_id, %{provider: "claude_code", model: "claude-sonnet-5"})

    inference = fn _ ->
      {:ok,
       %{
         text: "first reply",
         provider_session: %{session_id: "session-1"},
         next_input: []
       }}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference)

    assert {:ok, %{status: "running"}} = Conversation.submit("first turn", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    assert %{
             claude_session_compatible: true,
             claude_session_model: "claude-sonnet-5"
           } = Conversation.snapshot(conversation)

    :ok = GenServer.stop(conversation)

    assert {:ok,
            %{
              provider_session: %{
                provider: "claude_code",
                model: "claude-sonnet-5",
                session_id: "session-1",
                cursor: 2
              },
              context_provider: "claude_code",
              context_model: "claude-sonnet-5"
            }} = ConversationStore.load_with_context(agent_id)

    {:ok, restored} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference)

    assert Conversation.snapshot(restored).claude_session_compatible
  end

  defp assert_eventually(check, attempts \\ 20)

  defp assert_eventually(check, attempts) when attempts > 0 do
    if check.() do
      :ok
    else
      Process.sleep(10)
      assert_eventually(check, attempts - 1)
    end
  end

  defp assert_eventually(_check, 0), do: flunk("condition did not become true")
end
