defmodule Brood.Server.BackgroundJobScopeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, BackgroundJobs}
  alias Brood.Server.Gateway.Session

  setup do
    previous = System.get_env("BROOD_STATE_DIR")

    state_dir =
      Path.join(System.tmp_dir!(), "brood-job-scope-#{System.unique_integer([:positive])}")

    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    here = Path.join(state_dir, "project-here")
    there = Path.join(state_dir, "project-there")
    File.mkdir_p!(here)
    File.mkdir_p!(there)

    {:ok, mine} = Agents.create(project_root: here)
    {:ok, stranger} = Agents.create(project_root: there)

    on_exit(fn ->
      BackgroundJobs.cancel_all(mine.id)
      BackgroundJobs.cancel_all(stranger.id)
    end)

    %{here: here, there: there, mine: mine.id, stranger: stranger.id}
  end

  test "a job running in another project never reaches a scoped terminal", context do
    session = attach(context.here)

    {:ok, _} = BackgroundJobs.start(context.stranger, "peer project suite", &block/0)
    roster = await_roster(session, context.stranger)

    refute Enum.any?(roster, &(&1["id"] == context.stranger))
    assert Enum.sum(Enum.map(roster, & &1["background_job_count"])) == 0

    {:ok, _} = BackgroundJobs.start(context.mine, "my suite", &block/0)
    roster = await_roster(session, context.mine)

    assert %{"background_job_count" => 1} = Enum.find(roster, &(&1["id"] == context.mine))
    assert Enum.sum(Enum.map(roster, & &1["background_job_count"])) == 1
  end

  test "the roster's show-all reveal survives the next pushed roster", context do
    session = attach(context.here)

    request =
      Jason.encode!(%{
        type: "request",
        id: "reveal",
        method: "agents.list",
        params: %{show_all: true}
      })

    assert {:ok, session} = Session.handle_in({request, opcode: :text}, session)
    assert_receive {:response, "reveal", %{show_all: true}}

    {:ok, _} = BackgroundJobs.start(context.stranger, "peer project suite", &block/0)
    roster = await_roster(session, context.stranger)
    assert %{"background_job_count" => 1} = Enum.find(roster, &(&1["id"] == context.stranger))
  end

  defp attach(root) do
    assert {:ok, session} = Session.init(authentication: :local)
    assert_receive :send_ready

    request =
      Jason.encode!(%{
        type: "request",
        id: "scope",
        method: "session.scope",
        params: %{root: root}
      })

    assert {:reply, :ok, {:text, response}, session} =
             Session.handle_in({request, opcode: :text}, session)

    assert %{"result" => %{"project_root" => ^root}} = Jason.decode!(response)
    session
  end

  defp block, do: Process.sleep(60_000)

  defp await_roster(session, agent_id, deadline \\ deadline()) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)
    assert timeout > 0, "timed out waiting for the terminal's next message"

    receive do
      {:conversation_event, event} ->
        case Session.handle_info({:conversation_event, event}, session) do
          {:push, {:text, json}, _session} ->
            case Jason.decode!(json) do
              %{"event" => "agents.updated", "agents" => agents} ->
                case Enum.find(agents, &(&1["id"] == agent_id)) do
                  nil ->
                    agents

                  agent ->
                    if agent["background_job_count"] > 0,
                      do: agents,
                      else: await_roster(session, agent_id, deadline)
                end

              _ ->
                await_roster(session, agent_id, deadline)
            end

          {:ok, _session} ->
            await_roster(session, agent_id, deadline)
        end
    after
      timeout -> flunk("timed out waiting for roster update")
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 5_000
end
