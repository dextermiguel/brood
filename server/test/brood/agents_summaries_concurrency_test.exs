defmodule Brood.Server.AgentsSummariesConcurrencyTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  @tag :tmp_dir
  test "roster summary content and chronological order are unchanged by the concurrent fan-out",
       %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    # Sequential creation with a real gap between each so `created_at` (the
    # sort key when nothing else has happened) is strictly increasing.
    ids =
      for _ <- 1..4 do
        {:ok, agent} = Agents.create()
        Process.sleep(5)
        agent.id
      end

    [first_id, second_id, third_id, fourth_id] = ids

    Enum.each([first_id, third_id, fourth_id], &Agents.context/1)

    # Exercise both branches `summary/3` can take under the fan-out: a live
    # conversation pid (Conversation.snapshot/1 round-trip) and a closed
    # agent whose entry stays in the inventory with pid nil (disk-backed
    # summary/3 fallback).
    _ = Agents.context(second_id)
    assert {:ok, _} = Agents.close(second_id)

    on_exit(fn -> Enum.each(ids, &Agents.delete/1) end)

    listed = Agents.list()
    by_id = Map.new(listed, &{&1.id, &1})

    # Every created agent survived the fan-out - none dropped, none duplicated.
    assert Enum.map(ids, &Map.has_key?(by_id, &1)) == [true, true, true, true]
    assert Enum.count(listed, &(&1.id in ids)) == 4

    # Ordering: oldest first, exactly the creation order, identical to what
    # the old serial `Enum.map` produced (`ordered: true` on the fan-out
    # keeps each summary paired with its `{id, pid}` input).
    observed_order = listed |> Enum.filter(&(&1.id in ids)) |> Enum.map(& &1.id)
    assert observed_order == [first_id, second_id, third_id, fourth_id]

    # Content: the live path and the closed/disk-fallback path both still
    # report the fields a caller depends on.
    assert by_id[first_id].status == "idle"
    assert by_id[first_id].pid != nil

    assert by_id[second_id].status == "inactive"
    assert by_id[second_id].pid == nil

    assert by_id[third_id].status == "idle"
    assert by_id[fourth_id].status == "idle"
  end

  @tag :tmp_dir
  test "a metadata write still broadcasts the updated roster to subscribers", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    assert :ok = Agents.subscribe(self())
    assert_receive {:conversation_event, %{event: "agents.updated"}}

    assert {:ok, _} = Agents.update_metadata(agent.id, %{pinned: true})

    assert_pinned_broadcast(agent.id)
  end

  defp assert_pinned_broadcast(agent_id) do
    receive do
      {:conversation_event, %{event: "agents.updated", agents: agents}} ->
        case Enum.find(agents, &(&1.id == agent_id)) do
          %{pinned: true} -> :ok
          _ -> assert_pinned_broadcast(agent_id)
        end

      _other ->
        assert_pinned_broadcast(agent_id)
    after
      1_000 -> flunk("pinned metadata write was not broadcast")
    end
  end
end
