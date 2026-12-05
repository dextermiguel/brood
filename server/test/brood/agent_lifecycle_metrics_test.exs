defmodule Brood.Server.AgentLifecycleMetricsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, Metrics, Prompt}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    Metrics.reset()

    on_exit(fn ->
      Metrics.reset()
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "real agent creation and demand revival record distinct lifecycle latency" do
    assert {:ok, agent} = Agents.create()
    assert Metrics.report().agent.starts == 0

    _ = Agents.context(agent.id)
    assert {:ok, %{status: "inactive"}} = Agents.stop(agent.id)
    _ = Agents.context(agent.id)

    report = Metrics.report().agent
    assert report.starts == 2
    assert report.creates == 0
    assert report.wakes == 2
    assert report.start_duration_ms.count == 2
    assert report.start_duration_ms.max >= 0
  end

  @tag :tmp_dir
  test "real prompt composition records its cost and output volume" do
    prompt = Prompt.compose(agent_id: "metrics-agent", project_root: System.tmp_dir!())

    report = Metrics.report().prompt
    assert report.compositions == 1
    assert report.bytes == byte_size(prompt)
    assert report.compose_duration_ms.count == 1
  end
end
