defmodule Brood.Server.ReapTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentReaper, Agents}

  @tag :tmp_dir
  test "the reaper sleeps an idle agent with no received message for fifteen minutes", %{
    tmp_dir: tmp
  } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    make_stale(agent.id)

    assert {:ok, reaped} = AgentReaper.sweep()
    assert agent.id in reaped

    assert %{id: id, pid: nil, status: "inactive"} =
             Enum.find(Agents.list(), &(&1.id == agent.id))

    assert id == agent.id
    refute AgentMetadata.load(agent.id)[:deleted]
  end

  @tag :tmp_dir
  test "the reaper retains an idle agent with a recent received message", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)

    :ok =
      AgentMetadata.update(agent.id, %{
        last_received_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })

    assert {:ok, reaped} = AgentReaper.sweep()
    refute agent.id in reaped
    assert %{id: id, status: "idle"} = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert id == agent.id
  end

  @tag :tmp_dir
  test "the reaper retains a stale agent while it has an active job", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    _ = Agents.context(agent.id)
    make_stale(agent.id)
    pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(pid, &Map.put(&1, :task, %{ref: make_ref()}))

    assert {:ok, reaped} = AgentReaper.sweep()
    refute agent.id in reaped
    assert %{id: id, status: "running"} = Enum.find(Agents.list(), &(&1.id == agent.id))
    assert id == agent.id
  end

  test "agent reaper is supervised with the application" do
    assert is_pid(Process.whereis(AgentReaper))
  end

  test "agent reaper survives a timed-out sweep and runs the next sweep" do
    parent = self()
    counter = :counters.new(1, [])

    {:ok, pid} =
      AgentReaper.start_link(
        name: nil,
        initial_delay: 10,
        interval: 20,
        sweep_fn: fn ->
          attempt = :counters.get(counter, 1) + 1
          :counters.put(counter, 1, attempt)
          send(parent, {:sweep_attempt, attempt})

          if attempt == 1 do
            exit({:timeout, {GenServer, :call, [Agents, :reap_idle, 5000]}})
          end

          {:ok, []}
        end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    assert_receive {:sweep_attempt, 1}, 1_000
    assert_receive {:sweep_attempt, 2}, 1_000
    assert Process.alive?(pid)
  end

  @tag :tmp_dir
  test "reap snapshots do not block capacity", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    {:ok, snapshot} = Agents.snapshot(agent.id)
    parent = self()

    fake =
      spawn(fn ->
        receive do
          {:"$gen_call", from, :snapshot} ->
            send(parent, {:snapshot_waiting, self()})

            receive do
              :release -> GenServer.reply(from, snapshot)
            end
        end
      end)

    old_pid = :sys.get_state(Agents).agents[agent.id]
    :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], fake) end)

    try do
      request = Task.async(fn -> Agents.reap_idle() end)
      assert_receive {:snapshot_waiting, ^fake}, 2_000
      capacity = Task.async(fn -> Agents.capacity() end)
      assert %{limit: _, live: _} = Task.await(capacity, 1_000)
      send(fake, :release)
      assert {:ok, reaped} = Task.await(request)
      refute agent.id in reaped
    after
      send(fake, :release)
      :sys.replace_state(Agents, fn state -> put_in(state, [:agents, agent.id], old_pid) end)
      Agents.delete(agent.id)
    end
  end

  defp make_stale(id) do
    stale = DateTime.utc_now() |> DateTime.add(-16, :minute) |> DateTime.to_iso8601()
    :ok = AgentMetadata.update(id, %{last_received_at: stale})
  end
end
