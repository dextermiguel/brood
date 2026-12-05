defmodule Brood.Server.UpdateCheckTest do
  use ExUnit.Case, async: true

  alias Brood.Server.UpdateCheck

  defp start_check(context, opts) do
    test_process = self()

    defaults = [
      name: nil,
      initial_delay_ms: :timer.hours(1),
      current_version: "v1.0.0",
      session_debounce_ms: 0,
      broadcast: fn event -> send(test_process, {:broadcast, event}) end
    ]

    start_supervised!({UpdateCheck, Keyword.merge(defaults, opts)}, id: context.test)
  end

  test "broadcasts once when the channel publishes a newer version", context do
    pid = start_check(context, fetch: fn _url -> {:ok, "v1.1.0\n"} end)

    assert UpdateCheck.check_now(pid) == "v1.1.0"
    assert_receive {:broadcast, %{event: "update_available", version: "v1.1.0"}}

    # The same version does not re-broadcast on later checks.
    assert UpdateCheck.check_now(pid) == "v1.1.0"
    refute_receive {:broadcast, _}, 50
  end

  test "stays silent when the channel matches the running version", context do
    pid = start_check(context, fetch: fn _url -> {:ok, "v1.0.0"} end)

    assert UpdateCheck.check_now(pid) == nil
    refute_receive {:broadcast, _}, 50
  end

  test "clears a stale notice when the running build catches up", context do
    {:ok, agent} = Agent.start_link(fn -> "v1.1.0" end)
    fetch = fn _url -> {:ok, Agent.get(agent, & &1)} end
    pid = start_check(context, fetch: fetch)

    assert UpdateCheck.check_now(pid) == "v1.1.0"
    assert_receive {:broadcast, %{event: "update_available", version: "v1.1.0"}}

    Agent.update(agent, fn _ -> "v1.0.0" end)
    assert UpdateCheck.check_now(pid) == nil
    assert_receive {:broadcast, %{event: "update_available", version: ""}}
  end

  test "an unreachable channel keeps the previous state", context do
    pid = start_check(context, fetch: fn _url -> {:error, "HTTP 500"} end)
    assert UpdateCheck.check_now(pid) == nil
    refute_receive {:broadcast, _}, 50
  end

  test "request_check runs a check for late-connecting sessions", context do
    pid = start_check(context, fetch: fn _url -> {:ok, "v2.0.0"} end)

    assert :ok = UpdateCheck.request_check(pid)
    assert_receive {:broadcast, %{event: "update_available", version: "v2.0.0"}}, 500
    assert UpdateCheck.available(pid) == "v2.0.0"
  end

  test "request_check debounces bursty session connects", context do
    {:ok, hits} = Agent.start_link(fn -> 0 end)

    fetch = fn _url ->
      Agent.update(hits, &(&1 + 1))
      {:ok, "v1.1.0"}
    end

    pid =
      start_check(context,
        fetch: fetch,
        session_debounce_ms: 60_000
      )

    assert :ok = UpdateCheck.request_check(pid)
    assert_receive {:broadcast, %{event: "update_available", version: "v1.1.0"}}, 500
    assert :ok = UpdateCheck.request_check(pid)
    assert :ok = UpdateCheck.request_check(pid)
    # Give casts a moment; only the first check should have fetched.
    Process.sleep(50)
    assert Agent.get(hits, & &1) == 1
  end

  test "request_check is a no-op when the checker is not running" do
    assert :ok = UpdateCheck.request_check(:missing_update_check_process)
  end
end
