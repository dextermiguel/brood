defmodule Brood.Server.SecretConversationTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, SecretRequest, Secrets}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-secret-conv-#{System.unique_integer([:positive])}")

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

    :ok = AgentMetadata.create("secret-agent")
    %{agent: "secret-agent"}
  end

  defp payload do
    {:ok, payload} =
      SecretRequest.normalize(%{
        name: "EXA_API_KEY",
        prompt: "Exa search",
        hint: "https://exa.ai"
      })

    payload
  end

  test "ask_secret posts unread prose and pending state without a value", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    :ok = AgentMetadata.mark_read(agent)

    assert :ok = Conversation.ask_secret(payload(), conversation)

    assert_receive {:conversation_event, %{event: "message.created", message: %{text: rendered}}}
    assert rendered =~ "EXA_API_KEY"
    refute rendered =~ "sk-"

    assert_receive {:conversation_event,
                    %{event: "secret.pending", secret: %{name: "EXA_API_KEY"}}}

    snapshot = Conversation.snapshot(conversation)
    assert snapshot.pending_secret.name == "EXA_API_KEY"
    refute inspect(snapshot) =~ "sk-exa"
    assert AgentMetadata.unread(agent) == 1
    assert Conversation.question_pending?(conversation)
  end

  test "store_secret writes the vault, clears pending, and never echoes the value",
       %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)
    assert {:ok, snapshot} = Conversation.store_secret("sk-exa-never-leak", conversation)

    refute Map.has_key?(snapshot, :pending_secret)
    assert Secrets.exists?("EXA_API_KEY")
    assert {:ok, "sk-exa-never-leak"} = Secrets.fetch("EXA_API_KEY")

    notice = List.last(snapshot.messages).text
    assert notice == "[secret stored] EXA_API_KEY is available as ${EXA_API_KEY}"
    refute notice =~ "sk-exa"
    refute inspect(snapshot) =~ "sk-exa-never-leak"

    assert_receive {:conversation_event, %{event: "secret.cleared"}}
  end

  test "cancel_secret declines without writing the vault", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert :ok = Conversation.ask_secret(payload(), conversation)
    assert {:ok, snapshot} = Conversation.cancel_secret(conversation)

    refute Map.has_key?(snapshot, :pending_secret)
    refute Secrets.exists?("EXA_API_KEY")
    assert List.last(snapshot.messages).text == "[secret declined] EXA_API_KEY was not stored"
    assert_receive {:conversation_event, %{event: "secret.cleared"}}
  end

  test "a regular user reply does not clear a pending secret", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert :ok = Conversation.ask_secret(payload(), conversation)
    assert {:ok, _} = Conversation.submit("working on something else", conversation)
    assert Conversation.snapshot(conversation).pending_secret.name == "EXA_API_KEY"
  end

  test "pending secret survives a conversation restart", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert :ok = Conversation.ask_secret(payload(), conversation)
    snapshot = Conversation.snapshot(conversation)
    GenServer.stop(conversation)

    {:ok, restarted} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        register?: false,
        inference: fn _messages -> {:ok, "ok"} end
      )

    restored = Conversation.snapshot(restarted)
    assert restored.pending_secret.name == "EXA_API_KEY"
    assert List.last(restored.messages).text == List.last(snapshot.messages).text
  end

  test "store_secret without a pending request is an error", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert {:error, "no secret request pending"} =
             Conversation.store_secret("sk-nope", conversation)
  end
end
