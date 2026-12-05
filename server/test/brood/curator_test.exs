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
        File.write!(Soul.path(agent), @fenced)
        {:ok, "Recorded the user's mix test preference."}
      end)

    turn(curator)

    assert_receive {:curated, prompt}, 1_000
    assert prompt =~ Soul.path(agent)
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
  test "PASS leaves the soul untouched and says nothing", %{tmp_dir: tmp} do
    agent = "curator-pass"
    setup_state(tmp, agent)
    {_conversation, curator} = start_pair(agent, fn _prompt -> {:ok, "PASS"} end)

    turn(curator)

    refute_receive {:conversation_event, %{event: "message.created"}}, 300
    assert Soul.read(agent) == "# SOUL\n\nHand-written identity line.\n"
  end

  @tag :tmp_dir
  test "a rewrite that drops hand-written text is reverted from the snapshot",
       %{tmp_dir: tmp} do
    agent = "curator-handwritten"
    setup_state(tmp, agent)

    {_conversation, curator} =
      start_pair(agent, fn _prompt ->
        File.write!(
          Soul.path(agent),
          "<!-- curated:start -->\n- only my notes\n<!-- curated:end -->\n"
        )

        {:ok, "Rewrote the whole file."}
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
      start_pair(agent, fn _prompt ->
        File.write!(Soul.path(agent), "")
        {:ok, "wiped"}
      end)

    turn(curator)
    refute_receive {:conversation_event, %{event: "message.created"}}, 500
    await_soul(agent, "# SOUL\n\nHand-written identity line.\n")

    bloat =
      "# SOUL\n\nHand-written identity line.\n\n<!-- curated:start -->\n" <>
        String.duplicate("- a durable lesson\n", 2_000) <> "<!-- curated:end -->\n"

    {_conversation, curator} =
      start_pair(agent, fn _prompt ->
        File.write!(Soul.path(agent), bloat)
        {:ok, "wrote an essay"}
      end)

    turn(curator)
    refute_receive {:conversation_event, %{event: "message.created"}}, 500
    await_soul(agent, "# SOUL\n\nHand-written identity line.\n")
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
