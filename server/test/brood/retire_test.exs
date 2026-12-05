defmodule Brood.Server.RetireTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  @tag :tmp_dir
  test "a retired agent is deleted once idle and stays gone", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    {:ok, agent} = Agents.create()
    assert {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)

    {:ok, updated} =
      Agents.update_metadata(agent.id, %{description: "Use this agent when testing retire"})

    assert updated.description == "Use this agent when testing retire"

    :ok = Agents.retire(agent.id)

    assert await(fn -> match?({:error, _}, Agents.snapshot(agent.id)) end),
           "retired agent was never deleted"
  end

  defp await(check, attempts \\ 100) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        await(check, attempts - 1)
    end
  end
end
