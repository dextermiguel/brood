defmodule Brood.Server.CloseTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  @tag :tmp_dir
  test "closing an idle agent stops its process but keeps it listed", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
    seed_message(agent.id, "remember this")

    state = :sys.get_state(Agents)
    pid = state.agents[agent.id]
    assert is_pid(pid)

    assert {:ok, summary} = Agents.close(agent.id)
    assert summary.id == agent.id
    assert summary.status == "inactive"
    assert summary.pid == nil
    assert summary.message_count > 0
    refute Process.alive?(pid)

    listed = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert listed.status == "inactive"
    assert listed.pid == nil
    assert listed.message_count > 0

    # Snapshot reads the durable transcript without starting a process.
    assert {:ok, %{status: "idle", messages: messages}} = Agents.snapshot(agent.id)
    assert length(messages) == summary.message_count
    assert is_nil(:sys.get_state(Agents).agents[agent.id])
  end

  @tag :tmp_dir
  test "closing a running agent is refused", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)

    state = :sys.get_state(Agents)
    pid = state.agents[agent.id]
    assert is_pid(pid)

    # Synthetic in-flight task: status is derived from state.task only.
    :sys.replace_state(pid, fn conv ->
      %{conv | task: %{ref: make_ref(), pid: self()}}
    end)

    assert {:error, "agent is running"} = Agents.close(agent.id)
    assert Process.alive?(pid)
    assert {:ok, %{status: "running"}} = Agents.snapshot(agent.id)

    :sys.replace_state(pid, fn conv -> %{conv | task: nil} end)
    assert :ok = Agents.delete(agent.id)
  end

  @tag :tmp_dir
  test "closing an already closed agent is a no-op success", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    assert {:ok, _} = Agents.close(agent.id)
    assert {:ok, %{status: "inactive", pid: nil}} = Agents.close(agent.id)
  end

  @tag :tmp_dir
  test "delete still removes an inactive agent from the inventory", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    seed_message(agent.id, "keep on disk")
    assert {:ok, _} = Agents.close(agent.id)

    assert :ok = Agents.delete(agent.id)
    refute Enum.any?(Agents.list(), &(&1.id == agent.id))
    assert {:error, _} = Agents.snapshot(agent.id)
  end

  # Persist a user turn without invoking a provider, then reload so the live
  # conversation and the on-disk transcript both see it.
  defp seed_message(id, text) do
    message = %{role: "user", text: text}
    assert :ok = Brood.Server.ConversationStore.append_message(message, id)
    state = :sys.get_state(Agents)
    pid = state.agents[id]

    if is_pid(pid) do
      :sys.replace_state(pid, fn conv ->
        %{conv | messages: conv.messages ++ [message], task: nil}
      end)
    end

    assert {:ok, %{status: "idle", messages: [_ | _]}} = Agents.snapshot(id)
  end
end
