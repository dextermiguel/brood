defmodule Brood.Server.CuratorTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{Conversation, Curator, Soul}

  @fenced """
  # SOUL

  Hand-written identity line.

  <!-- curated:start -->
  - The user prefers `mix test` over `mix test --stale`.
  <!-- curated:end -->
  """

  defp proposal(memory, summary) do
    {:ok, Jason.encode!(%{memory: memory, summary: summary})}
  end

  defp activity do
    "The user corrected me twice about running the suite with mix test, " <>
      String.duplicate("and explained the reasoning at length. ", 8)
  end

  defp start_pair(agent, curate, options \\ []) do
    {inference, options} = Keyword.pop(options, :inference, fn _ -> {:ok, "ok"} end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        inference: inference,
        store: false
      )

    {:ok, curator} =
      Curator.start_link(
        [
          agent_id: agent,
          conversation: conversation,
          curate: curate,
          idle_delay: 10,
          min_interval: 0
        ] ++ options
      )

    # Leftover curators resolve Soul.path/1 at settle time via the process-global
    # BROOD_STATE_DIR. Kill both sides on exit so a later case cannot rewrite
    # the next tmp dir's soul.
    on_exit(fn ->
      if Process.alive?(curator), do: Process.exit(curator, :kill)
      if Process.alive?(conversation), do: Process.exit(conversation, :kill)
    end)

    :ok = Conversation.subscribe(self(), conversation)
    {conversation, curator}
  end

  defp turn(curator) do
    send(
      curator,
      {:conversation_event,
       %{event: "assistant.completed", message: %{role: "assistant", text: activity()}}}
    )
  end

  # The envelope closes after the run settles, which is a different process
  # boundary than the events under test: poll for the file the curator was
  # supposed to leave behind instead of assuming a fixed delay.
  defp await_soul(agent, expected, remaining \\ 4_000) do
    cond do
      Soul.read(agent) == expected ->
        assert Soul.read(agent) == expected

      remaining <= 0 ->
        assert Soul.read(agent) == expected

      true ->
        Process.sleep(25)
        await_soul(agent, expected, remaining - 25)
    end
  end

  defp setup_state(tmp, agent) do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok = Soul.write(agent, "# SOUL\n\nHand-written identity line.\n")
  end

  @tag :tmp_dir
  test "an idle turn curates the soul, backs up the previous file, and announces itself",
       %{tmp_dir: tmp} do
    agent = "curator-idle"
    setup_state(tmp, agent)
    parent = self()

    {_conversation, curator} =
      start_pair(agent, fn prompt ->
        send(parent, {:curated, prompt})
        proposal(@fenced, "Recorded the user's mix test preference.")
      end)

    turn(curator)

    assert_receive {:curated, prompt}, 1_000
    assert Jason.decode!(prompt)["memory"] =~ "Hand-written identity line."
    assert prompt =~ "mix test"

    # The note is a durable transcript row, not a live-only event: it arrives
    # as message.created and survives replay like every other system note.
    assert_receive {:conversation_event,
                    %{event: "message.created", agent_id: ^agent, message: note}},
                   1_000

    assert note.role == "system"
    assert note.kind == "memory"
    assert note.text == "memory updated · +1 −0 · Recorded the user's mix test preference."
    assert Soul.read(agent) == @fenced
    assert File.read!(Soul.path(agent) <> ".bak") == "# SOUL\n\nHand-written identity line.\n"
  end

  @tag :tmp_dir
  test "legacy completion is not consent and stale onboarding cannot override a refusal", %{
    tmp_dir: tmp
  } do
    alias Brood.Server.{Dispatch, Onboarding}
    setup_state(tmp, "legacy")
    :ok = Onboarding.complete()
    timestamp = File.read!(Onboarding.path())

    request = %{
      "id" => 1,
      "method" => "curator.set",
      "params" => %{"enabled" => true},
      "local_transport" => true
    }

    assert %{error: _} = Dispatch.handle(request)
    assert is_nil(Onboarding.decision(:curator))
    refute Curator.enabled?()
    local = Map.put(request, :local_transport, true)
    assert %{error: _} = Dispatch.handle(put_in(local, ["params", "enabled"], "yes"))

    assert %{curator: %{decided: true, enabled: false}} =
             Dispatch.handle(put_in(local, ["params", "enabled"], false))

    assert %{curator: %{enabled: false}} =
             Dispatch.handle(put_in(local, ["params", "onboarding"], true))

    assert Onboarding.decision(:curator) == false
    assert %{curator: %{decided: true}} = Dispatch.handle(local)
    assert Onboarding.decision(:curator)
    assert File.read!(Onboarding.path()) == timestamp
  end

  @tag :tmp_dir
  test "a local decision applies to an already live conversation", %{tmp_dir: tmp} do
    alias Brood.Server.Agents
    setup_state(tmp, "propagate")
    old = Application.fetch_env!(:brood_server, :curator)
    {:ok, agent} = Agents.create()

    try do
      Application.put_env(:brood_server, :curator, true)
      Agents.context(agent.id)
      assert [] == Registry.lookup(Brood.Server.AgentRegistry, {:curator, agent.id})
      assert :ok = Agents.set_curator(true, true)
      [{pid, _}] = Registry.lookup(Brood.Server.AgentRegistry, {:curator, agent.id})
      turn(pid)
      assert is_binary(Curator.status(agent.id).next_run)
      assert :ok = Agents.set_curator(false, false)
      assert %{enabled: false, next_run: nil} = Curator.status(agent.id)
    after
      Application.put_env(:brood_server, :curator, old)
      Agents.set_curator(false, false)
      Agents.delete(agent.id)
    end
  end

  @tag :tmp_dir
  test "revocation clears queued activity and re-enabling requires a new event", %{tmp_dir: tmp} do
    setup_state(tmp, "revoke")
    parent = self()

    {_, pid} =
      start_pair("revoke", fn _ ->
        send(parent, :called)
        {:ok, "PASS"}
      end)

    turn(pid)
    send(pid, {:preference, false})
    send(pid, :curate)
    turn(pid)
    send(pid, {:preference, true})
    send(pid, :curate)
    assert Curator.diagnostics(pid).next_run == nil
    refute_receive :called, 100
    turn(pid)
    assert_receive :called, 1000
  end

  @tag :tmp_dir
  test "failed reviews report a safe reason without claiming success", %{tmp_dir: tmp} do
    setup_state(tmp, "failure")
    {_, pid} = start_pair("failure", fn _ -> {:error, "private details"} end)
    turn(pid)
    refute_receive {:conversation_event, %{event: "message.created"}}, 300
    assert %{last_error: reason, last_success: nil, running: false} = Curator.diagnostics(pid)
    assert reason =~ "Codex"
    refute reason =~ "private"
  end

  @tag :tmp_dir
  test "PASS leaves the soul untouched and says nothing", %{tmp_dir: tmp} do
    agent = "curator-pass"
    setup_state(tmp, agent)
    {_conversation, curator} = start_pair(agent, fn _prompt -> {:ok, "PASS"} end)

    turn(curator)

    refute_receive {:conversation_event, %{event: "message.created"}}, 300
    assert is_binary(Curator.diagnostics(curator).last_success)
    assert Soul.read(agent) == "# SOUL\n\nHand-written identity line.\n"
  end

  @tag :tmp_dir
  test "a rewrite that drops hand-written text is reverted from the snapshot",
       %{tmp_dir: tmp} do
    agent = "curator-handwritten"
    setup_state(tmp, agent)

    {_conversation, curator} =
      start_pair(agent, fn _ ->
        proposal(
          "<!-- curated:start -->\n- only my notes\n<!-- curated:end -->\n",
          "Rewrote the whole file."
        )
      end)

    turn(curator)

    refute_receive {:conversation_event, %{event: "message.created"}}, 500
    await_soul(agent, "# SOUL\n\nHand-written identity line.\n")
  end

  @tag :tmp_dir
  test "an oversized or emptied soul is reverted from the snapshot", %{tmp_dir: tmp} do
    agent = "curator-size"
    setup_state(tmp, agent)

    {_conversation, curator} =
      start_pair(agent, fn _ ->
        proposal("", "wiped")
      end)

    turn(curator)
    refute_receive {:conversation_event, %{event: "message.created"}}, 500
    await_soul(agent, "# SOUL\n\nHand-written identity line.\n")

    bloat =
      "# SOUL\n\nHand-written identity line.\n\n<!-- curated:start -->\n" <>
        String.duplicate("- a durable lesson\n", 2_000) <> "<!-- curated:end -->\n"

    {_conversation, curator} =
      start_pair(agent, fn _ ->
        proposal(bloat, "wrote an essay")
      end)

    turn(curator)
    refute_receive {:conversation_event, %{event: "message.created"}}, 500
    await_soul(agent, "# SOUL\n\nHand-written identity line.\n")
  end

  @tag :tmp_dir
  test "revocation cancels in-flight work and discards its staged changes", %{tmp_dir: tmp} do
    agent = "cancel"
    setup_state(tmp, agent)
    parent = self()
    before = Soul.read(agent)

    {_, pid} =
      start_pair(agent, fn _ ->
        send(parent, {:staged, self()})

        receive do
          :finish -> {:ok, "updated"}
        end
      end)

    turn(pid)
    assert_receive {:staged, worker}, 1000
    assert Curator.diagnostics(pid).running
    assert Soul.read(agent) == before
    send(pid, {:preference, false})
    assert Curator.idle?(pid)
    refute Process.alive?(worker)
    assert Soul.read(agent) == before
    refute_receive {:conversation_event, %{event: "message.created"}}, 100
  end

  @tag :tmp_dir
  test "a concurrent manual edit wins over a valid draft", %{tmp_dir: tmp} do
    agent = "manual"
    setup_state(tmp, agent)

    {_, pid} =
      start_pair(agent, fn _ ->
        Soul.write(agent, "manual edit")
        proposal(@fenced, "updated")
      end)

    turn(pid)
    refute_receive {:conversation_event, %{event: "message.created"}}, 300
    assert Curator.diagnostics(pid).last_error =~ "changed"
    assert Soul.read(agent) == "manual edit"
  end

  @tag :tmp_dir
  test "backup failure leaves memory untouched and reports a storage error", %{tmp_dir: tmp} do
    agent = "backup-error"
    setup_state(tmp, agent)
    before = Soul.read(agent)
    File.mkdir!(Soul.path(agent) <> ".bak")
    {_, pid} = start_pair(agent, fn _ -> proposal(@fenced, "edit") end)
    turn(pid)
    refute_receive {:conversation_event, %{event: "message.created"}}, 300
    assert Curator.diagnostics(pid).last_error =~ "Cannot save"
    assert Soul.read(agent) == before
    assert Path.wildcard(Soul.path(agent) <> ".tmp-*") == []
  end

  @tag :tmp_dir
  test "non-JSON replies do not count as a successful review", %{tmp_dir: tmp} do
    setup_state(tmp, "malformed")
    {_, pid} = start_pair("malformed", fn _ -> {:ok, "edited!"} end)
    turn(pid)
    refute_receive {:conversation_event, %{event: "message.created"}}, 300
    assert %{last_success: nil, last_error: reason} = Curator.diagnostics(pid)
    assert is_binary(reason)
  end

  @tag :tmp_dir
  test "curation waits while the agent is mid-run", %{tmp_dir: tmp} do
    agent = "curator-running"
    setup_state(tmp, agent)
    parent = self()

    {conversation, curator} =
      start_pair(
        agent,
        fn _prompt ->
          send(parent, :curated)
          {:ok, "PASS"}
        end,
        inference: fn _ -> Process.sleep(:infinity) end
      )

    {:ok, _} =
      Conversation.submit(
        "hello",
        conversation
      )

    turn(curator)
    refute_receive :curated, 300
  end
end
