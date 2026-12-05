defmodule Brood.Server.AgentTiersTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{
    AgentMetadata,
    AgentWorker,
    Agents,
    ConversationStore,
    Dispatch
  }

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "conversation.get on a closed agent returns the transcript without starting processes" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    :ok = ConversationStore.append_message(%{role: "user", text: "remember this"}, agent.id)
    wake(agent.id)
    assert {:ok, _} = Agents.close(agent.id)
    refute_live(agent.id)

    :ok = Agents.subscribe(self())
    flush_agent_events()
    :ok = AgentMetadata.update(agent.id, %{unread: true})

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "get-closed",
               "method" => "conversation.get",
               "params" => %{"agent_id" => agent.id}
             })

    assert conversation.agent_id == agent.id
    assert Enum.any?(conversation.messages, &(&1.text == "remember this"))
    refute_live(agent.id)
    assert AgentMetadata.load(agent.id)[:unread] == false

    assert_receive {:conversation_event, %{event: "agent.updated", agent_id: id, agent: updated}}
                   when id == agent.id

    assert updated.unread == 0
  end

  @tag :tmp_dir
  test "conversation.get answers while the Agents mailbox is suspended" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    :ok = ConversationStore.append_message(%{role: "user", text: "on disk"}, agent.id)

    :sys.suspend(Agents)

    try do
      assert %{conversation: conversation} =
               Dispatch.handle(%{
                 "id" => "get-suspended",
                 "method" => "conversation.get",
                 "params" => %{"agent_id" => agent.id}
               })

      assert Enum.any?(conversation.messages, &(&1.text == "on disk"))
      refute_live(agent.id)
    after
      :sys.resume(Agents)
    end
  end

  @tag :tmp_dir
  test "model switch on a dormant agent does not start processes" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    refute_live(agent.id)

    assert {:ok, updated} =
             Agents.update_metadata(agent.id, %{provider: "anthropic", model: "claude-sonnet-4-5"})

    assert updated.provider == "anthropic"
    assert updated.model == "claude-sonnet-4-5"
    refute_live(agent.id)

    {:ok, messages} = ConversationStore.load(agent.id)

    assert Enum.any?(
             messages,
             &(&1.role == "system" and String.contains?(&1.text, "Model changed"))
           )
  end

  @tag :tmp_dir
  test "submit on a dormant agent starts the worker tree" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    refute_live(agent.id)

    assert {:ok, _turn} = Agents.submit(agent.id, "wake up")
    assert is_pid(AgentWorker.whereis(agent.id))
    assert is_pid(AgentWorker.conversation_pid(agent.id))
    assert is_pid(AgentWorker.repl_pid(agent.id))
  end

  @tag :tmp_dir
  test "agents.list with a scope does not summarize out-of-scope agents" do
    here = Path.join(System.tmp_dir!(), "brood-tiers-here-#{System.unique_integer([:positive])}")

    there =
      Path.join(System.tmp_dir!(), "brood-tiers-there-#{System.unique_integer([:positive])}")

    File.mkdir_p!(here)
    File.mkdir_p!(there)
    on_exit(fn -> Enum.each([here, there], &File.rm_rf/1) end)

    {:ok, local} = Agents.create(project_root: here)
    {:ok, foreign} = Agents.create(project_root: there)
    on_exit(fn -> Enum.each([local, foreign], &Agents.delete(&1.id)) end)

    _ = Agents.context(foreign.id)
    foreign_pid = :sys.get_state(Brood.Server.Agents).agents[foreign.id]
    assert is_pid(foreign_pid)
    :sys.suspend(foreign_pid)

    try do
      task = Task.async(fn -> Agents.list(Brood.Server.Paths.normalize_root(here)) end)
      scoped = Task.await(task, 3_000)
      ids = Enum.map(scoped, & &1.id)
      assert local.id in ids
      refute foreign.id in ids
    after
      :sys.resume(foreign_pid)
    end
  end

  defp wake(id) do
    _ = Agents.context(id)
    pid = :sys.get_state(Agents).agents[id]
    assert is_pid(pid)
    pid
  end

  defp refute_live(id) do
    assert is_nil(AgentWorker.whereis(id))
    assert is_nil(AgentWorker.conversation_pid(id))
    assert is_nil(AgentWorker.repl_pid(id))
    assert [] == Registry.lookup(Brood.Server.AgentRegistry, id)
  end

  defp flush_agent_events do
    receive do
      {:conversation_event, _} -> flush_agent_events()
    after
      50 -> :ok
    end
  end
end
