defmodule Brood.Server.StopTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "stopping a running agent halts it without archiving" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)

    state = :sys.get_state(Agents)
    pid = state.agents[agent.id]
    assert is_pid(pid)

    # Synthetic in-flight task: close refuses this state, stop must not.
    :sys.replace_state(pid, fn conv ->
      %{conv | task: %{ref: make_ref(), pid: self()}}
    end)

    assert {:error, "agent is running"} = Agents.close(agent.id)
    assert {:ok, summary} = Agents.stop(agent.id)
    assert summary.status == "inactive"
    assert summary.pid == nil
    refute Process.alive?(pid)
    refute AgentMetadata.load(agent.id).archived

    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
    assert is_nil(:sys.get_state(Agents).agents[agent.id])
  end

  @tag :tmp_dir
  test "stopping an already inactive agent is a no-op success" do
    {:ok, agent} = Agents.create()
    assert {:ok, _} = Agents.stop(agent.id)
    assert {:ok, %{status: "inactive", pid: nil}} = Agents.stop(agent.id)
  end

  @tag :tmp_dir
  test "stopping an unknown agent fails" do
    assert {:error, _} = Agents.stop("no-such-agent")
  end
end
