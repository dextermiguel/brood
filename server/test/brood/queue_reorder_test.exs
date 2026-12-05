defmodule Brood.Server.QueueReorderTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, Conversation, Dispatch}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    on_exit(fn -> Agents.delete(agent.id) end)

    assert {:ok, _} = Agents.inbox(agent.id)
    pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(pid, fn state -> %{state | task: :running} end)
    :ok = Conversation.subscribe(self(), pid)

    {:ok, agent: agent, conversation: pid}
  end

  defp enqueue_three(%{conversation: pid}) do
    assert {:ok, _} = Conversation.submit("alpha", pid)
    assert {:ok, _} = Conversation.submit("beta", pid)
    assert {:ok, _} = Conversation.submit("gamma", pid)

    snapshot = Conversation.snapshot(pid)
    ids = Enum.map(snapshot.queued_messages, & &1.id)
    assert Enum.map(snapshot.queued_messages, & &1.text) == ["alpha", "beta", "gamma"]
    assert Enum.all?(ids, &is_binary/1)
    snapshot.queued_messages
  end

  @tag :tmp_dir
  test "conversation.queue.reorder permutes inbox and snapshot ids", context do
    [alpha, beta, gamma] = enqueue_three(context)

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "reorder-1",
               "method" => "conversation.queue.reorder",
               "params" => %{
                 "agent_id" => context.agent.id,
                 "order" => [beta.id, gamma.id, alpha.id]
               }
             })

    assert Enum.map(conversation.queued_messages, &{&1.id, &1.text}) == [
             {beta.id, "beta"},
             {gamma.id, "gamma"},
             {alpha.id, "alpha"}
           ]

    assert Enum.map(Conversation.inbox(context.conversation), & &1.id) == [
             beta.id,
             gamma.id,
             alpha.id
           ]
  end

  @tag :tmp_dir
  test "conversation.queue.reorder keeps unknown ids out of the permutation", context do
    [alpha, beta, gamma] = enqueue_three(context)

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "reorder-unknown",
               "method" => "conversation.queue.reorder",
               "params" => %{
                 "agent_id" => context.agent.id,
                 "order" => [gamma.id, "missing-id", alpha.id]
               }
             })

    assert Enum.map(conversation.queued_messages, & &1.id) == [gamma.id, alpha.id, beta.id]
  end

  @tag :tmp_dir
  test "conversation.queue.remove drops the item and emits inbox.drained", context do
    [alpha, beta, gamma] = enqueue_three(context)

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "remove-1",
               "method" => "conversation.queue.remove",
               "params" => %{"agent_id" => context.agent.id, "id" => beta.id}
             })

    assert Enum.map(conversation.queued_messages, &{&1.id, &1.text}) == [
             {alpha.id, "alpha"},
             {gamma.id, "gamma"}
           ]

    assert_receive {:conversation_event,
                    %{
                      event: "inbox.drained",
                      queued_messages: [
                        %{id: alpha_id, text: "alpha"},
                        %{id: gamma_id, text: "gamma"}
                      ]
                    }}

    assert {alpha_id, gamma_id} == {alpha.id, gamma.id}
  end

  @tag :tmp_dir
  test "conversation.queue.send_now promotes the item ahead of the others", context do
    [alpha, beta, gamma] = enqueue_three(context)

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "send-now-1",
               "method" => "conversation.queue.send_now",
               "params" => %{"agent_id" => context.agent.id, "id" => beta.id}
             })

    assert Enum.map(conversation.queued_messages, &{&1.id, &1.text}) == [
             {alpha.id, "alpha"},
             {gamma.id, "gamma"}
           ]

    assert Enum.map(conversation.steered_messages, &{&1.id, &1.text}) == [{beta.id, "beta"}]

    assert_receive {:conversation_event,
                    %{
                      event: "inbox.steering",
                      queued_messages: [%{id: alpha_id}, %{id: gamma_id}]
                    }}

    assert {alpha_id, gamma_id} == {alpha.id, gamma.id}
  end

  @tag :tmp_dir
  test "conversation.queue.remove and send_now return error for an unknown id", context do
    _queued = enqueue_three(context)

    assert %{error: "unknown queued message"} =
             Dispatch.handle(%{
               "id" => "remove-missing",
               "method" => "conversation.queue.remove",
               "params" => %{"agent_id" => context.agent.id, "id" => "missing-id"}
             })

    assert %{error: "unknown queued message"} =
             Dispatch.handle(%{
               "id" => "send-now-missing",
               "method" => "conversation.queue.send_now",
               "params" => %{"agent_id" => context.agent.id, "id" => "missing-id"}
             })
  end
end
