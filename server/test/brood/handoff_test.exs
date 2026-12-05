defmodule Brood.Server.HandoffTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Conversation, ConversationStore}

  setup do
    previous_inference = Application.get_env(:brood_server, :default_inference)
    Application.put_env(:brood_server, :default_inference, fn _messages -> {:ok, "done"} end)

    on_exit(fn ->
      if is_nil(previous_inference) do
        Application.delete_env(:brood_server, :default_inference)
      else
        Application.put_env(:brood_server, :default_inference, previous_inference)
      end
    end)

    :ok
  end

  test "redirected send waits for commit, then delivers and archives source" do
    {:ok, source} = Agents.create()
    _ = Agents.context(source.id)
    {:ok, target} = Agents.create()
    _ = Agents.context(target.id)
    on_exit(fn -> Agents.delete(source.id) end)
    on_exit(fn -> Agents.delete(target.id) end)
    :ok = Agents.subscribe(self())
    Process.put(:brood_agent_id, source.id)

    assert :ok = Brood.send(target.id, "Please take this", redirect: true)

    assert_receive {:conversation_event,
                    %{
                      event: "handoff.requested",
                      agent_id: source_id,
                      target_agent_id: target_id,
                      token: token,
                      countdown_seconds: 5
                    }}

    assert source_id == source.id
    assert target_id == target.id
    assert {:ok, %{messages: []}} = Agents.snapshot(target.id)
    refute AgentMetadata.load(source.id).archived

    assert {:ok, %{target_agent_id: ^target_id}} = Agents.commit_handoff(source.id, token)
    assert AgentMetadata.load(source.id).archived
    assert {:ok, %{messages: messages}} = Agents.snapshot(target.id)
    assert Enum.any?(messages, &(&1.role == "user" and &1.text =~ "[from: #{source.id}]"))
    assert {:error, "unknown handoff"} = Agents.commit_handoff(source.id, token)
  after
    Process.delete(:brood_agent_id)
  end

  test "redirected send completes when no terminal commits the countdown" do
    {:ok, source} = Agents.create()
    _ = Agents.context(source.id)
    {:ok, target} = Agents.create()
    _ = Agents.context(target.id)
    on_exit(fn -> Agents.delete(source.id) end)
    on_exit(fn -> Agents.delete(target.id) end)
    Process.put(:brood_agent_id, source.id)

    assert :ok = Brood.send(target.id, "Deliver without a terminal", redirect: true)
    assert {:ok, %{messages: []}} = Agents.snapshot(target.id)
    refute AgentMetadata.load(source.id).archived

    Process.sleep(6_250)

    assert AgentMetadata.load(source.id).archived
    assert {:ok, %{messages: messages}} = Agents.snapshot(target.id)

    assert Enum.count(messages, fn message ->
             message.role == "user" and message.text =~ "Deliver without a terminal"
           end) == 1
  after
    Process.delete(:brood_agent_id)
  end

  test "cancelling a redirected send preserves source and never delivers" do
    {:ok, source} = Agents.create()
    _ = Agents.context(source.id)
    {:ok, target} = Agents.create()
    _ = Agents.context(target.id)
    on_exit(fn -> Agents.delete(source.id) end)
    on_exit(fn -> Agents.delete(target.id) end)
    :ok = Agents.subscribe(self())

    assert :ok = Agents.send(source.id, target.id, "Do not deliver", 7, true)
    assert_receive {:conversation_event, %{event: "handoff.requested", token: token}}
    assert {:ok, %{cancelled: true}} = Agents.cancel_handoff(source.id, token)
    refute AgentMetadata.load(source.id).archived
    assert {:ok, %{messages: []}} = Agents.snapshot(target.id)
    assert {:error, "unknown handoff"} = Agents.commit_handoff(source.id, token)
  end

  test "failed send does not record outbound traffic" do
    {:ok, source} = Agents.create()
    _ = Agents.context(source.id)
    on_exit(fn -> Agents.delete(source.id) end)

    assert {:error, "unknown agent"} = Agents.send(source.id, "missing-agent", "lost", 7)
    assert {:ok, %{messages: []}} = Agents.snapshot(source.id)
    assert {:ok, []} = ConversationStore.load(source.id)
  end

  test "send steers an active recipient instead of adding a normal inbox entry" do
    {:ok, source} = Agents.create()
    _ = Agents.context(source.id)
    {:ok, target} = Agents.create()
    _ = Agents.context(target.id)
    on_exit(fn -> Agents.delete(source.id) end)
    on_exit(fn -> Agents.delete(target.id) end)

    target_pid = :sys.get_state(Agents).agents[target.id]
    :sys.replace_state(target_pid, &Map.put(&1, :task, :active_target_for_test))
    :ok = Conversation.subscribe(self(), target_pid)

    assert :ok = Agents.send(source.id, target.id, "Interrupt with this", 7)

    assert_receive {:conversation_event, %{event: "inbox.steering", steer_count: 1}}
    assert {:ok, snapshot} = Agents.snapshot(target.id)
    assert snapshot.status == "running"
    assert snapshot.queue_count == 0
    assert snapshot.steer_count == 1

    # This is the provider's next tool-break drain. It receives the active-send
    # immediately rather than waiting for run settlement in the ordinary inbox.
    expected = "[from: #{source.id}]\n\nInterrupt with this"
    assert [%{role: "user", text: ^expected}] = GenServer.call(target_pid, :drain_inbox)

    assert {:ok, %{queue_count: 0, steer_count: 0}} = Agents.snapshot(target.id)
  end
end
