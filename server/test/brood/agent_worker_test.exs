defmodule Brood.Server.AgentWorkerTest do
  @moduledoc """
  Behavioral regression for per-agent supervision: Conversation + AgentRepl
  are siblings under AgentWorker so a flapping agent cannot empty the fleet
  DynamicSupervisor.
  """

  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentWorker, Agents}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "waking an agent starts AgentWorker with sibling Conversation and REPL" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    worker = AgentWorker.whereis(agent.id)
    assert is_pid(worker)
    assert Process.alive?(worker)

    conversation = AgentWorker.conversation_pid(agent.id)
    repl = AgentWorker.repl_pid(agent.id)
    assert is_pid(conversation) and Process.alive?(conversation)
    assert is_pid(repl) and Process.alive?(repl)

    # Agents map still points at the Conversation (API surface unchanged).
    state = :sys.get_state(Agents)
    assert state.agents[agent.id] == conversation

    # Both are children of the worker, not of the fleet DS.
    children = Supervisor.which_children(worker)
    child_pids = Enum.map(children, fn {_id, pid, _type, _mods} -> pid end)
    assert conversation in child_pids
    assert repl in child_pids

    # Fleet DS child is the worker, not the conversation.
    ds_children = DynamicSupervisor.which_children(Brood.Server.AgentSupervisor)
    ds_pids = Enum.map(ds_children, fn {_id, pid, _type, _mods} -> pid end)
    assert worker in ds_pids
    refute conversation in ds_pids
  end

  @tag :tmp_dir
  test "killing the REPL restarts it under the worker; peer conversation stays up" do
    {:ok, a} = Agents.create()
    {:ok, b} = Agents.create()
    _ = Agents.context(a.id)
    _ = Agents.context(b.id)

    worker_a = AgentWorker.whereis(a.id)
    conv_a = AgentWorker.conversation_pid(a.id)
    repl_a = AgentWorker.repl_pid(a.id)
    conv_b = AgentWorker.conversation_pid(b.id)
    repl_b = AgentWorker.repl_pid(b.id)
    worker_b = AgentWorker.whereis(b.id)

    assert Enum.all?([worker_a, conv_a, repl_a, conv_b, repl_b, worker_b], &Process.alive?/1)

    ref = Process.monitor(repl_a)
    Process.exit(repl_a, :kill)
    assert_receive {:DOWN, ^ref, :process, ^repl_a, :killed}, 1_000

    # Peer B is completely untouched.
    assert Process.alive?(worker_b)
    assert Process.alive?(conv_b)
    assert Process.alive?(repl_b)
    assert AgentWorker.conversation_pid(b.id) == conv_b
    assert AgentWorker.repl_pid(b.id) == repl_b

    # Agent A recovers a live REPL (and, under rest_for_one, a fresh Conversation).
    assert wait_until(fn ->
             repl = AgentWorker.repl_pid(a.id)
             is_pid(repl) and Process.alive?(repl) and repl != repl_a
           end)

    assert wait_until(fn ->
             conv = AgentWorker.conversation_pid(a.id)
             is_pid(conv) and Process.alive?(conv)
           end)

    assert Process.alive?(worker_a)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(a.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(b.id)
  end

  @tag :tmp_dir
  test "ensure_agent demand-revives a stopped agent under a new worker" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    worker_before = AgentWorker.whereis(agent.id)
    assert is_pid(worker_before)

    assert {:ok, %{status: "inactive"}} = Agents.stop(agent.id)
    refute Process.alive?(worker_before)
    assert AgentWorker.whereis(agent.id) == nil

    # Snapshot stays dormant; work submission demand-revives the worker.
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
    assert AgentWorker.whereis(agent.id) == nil
    _ = Agents.context(agent.id)
    worker_after = AgentWorker.whereis(agent.id)
    assert is_pid(worker_after)
    assert worker_after != worker_before
    assert is_pid(AgentWorker.conversation_pid(agent.id))
    assert is_pid(AgentWorker.repl_pid(agent.id))
  end

  defp wait_until(fun, attempts \\ 50)

  defp wait_until(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end

  defp wait_until(_fun, 0), do: false
end
