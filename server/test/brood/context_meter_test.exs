defmodule Brood.Server.ContextMeterTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation}
  alias Brood.Server.Provider.Router

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-context-meter-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    File.mkdir_p!(state_dir)
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      File.rm_rf(state_dir)

      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)

    %{state_dir: state_dir}
  end

  test "a provider-measured turn reports measured usage and real headroom" do
    agent_id = "context-measured"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 100_000}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)

    context = Conversation.context(conversation)
    limit = Router.context_limit("openai", "gpt-5.2")

    assert context.used == 100_000
    assert context.source == :measured
    assert context.measured == 100_000
    assert context.limit == limit
    assert context.headroom == limit - 100_000
    assert context.used_pct == Float.round(100_000 / limit * 100, 1)
    assert context.compacts_at < limit
    assert context.compact_imminent == false
    assert context.headroom_to_compact == context.compacts_at - 100_000
    assert context.provider == "openai"
    assert context.model == "gpt-5.2"
  end

  test "usage falls back to an estimate and says so after a model switch" do
    agent_id = "context-estimated"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 100_000}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)
    assert Conversation.context(conversation).source == :measured

    # Switching models drops the native continuation, so the measured figure no
    # longer describes what the next run sends: it is replaced by an estimate,
    # and the report must not present that estimate as a measurement.
    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-5"})
    :ok = Conversation.reload_settings(conversation)

    context = Conversation.context(conversation)

    assert context.source == :estimated
    assert context.used == context.estimated
    assert context.used < 100_000
    assert context.limit == Router.context_limit("anthropic", "claude-sonnet-5")
    assert context.headroom == context.limit - context.used
  end

  test "an oversized transcript reports imminent compaction and no remaining headroom" do
    agent_id = "context-imminent"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-5"})

    limit = Router.context_limit("anthropic", "claude-sonnet-5")
    # One turn wide enough that the next run must compact before inferring.
    huge = String.duplicate("token ", limit)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: fn _ -> {:ok, %{text: "done"}} end,
        store: false
      )

    :ok = Conversation.seed_transcript([%{role: "assistant", text: huge}], conversation)

    context = Conversation.context(conversation)

    assert context.used > context.compacts_at
    assert context.headroom_to_compact == 0
    assert context.compact_imminent
    assert context.messages > 0
  end

  test "usage provenance survives the JSON transcript round trip" do
    agent_id = "context-persisted"
    :ok = AgentMetadata.create(agent_id)
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})

    inference = fn _ -> {:ok, %{text: "done", input_tokens: 12_345}} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: true)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)
    assert Conversation.context(conversation).source == :measured
    :ok = GenServer.stop(conversation)

    # Metadata round-trips through JSON, where the atom becomes a string. A
    # restarted conversation must still call the figure measured rather than
    # falling through to :unknown.
    {:ok, restarted} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: true)

    context = Conversation.context(restarted)
    assert context.used == 12_345
    assert context.source == :measured
  end

  defp assert_eventually(check, attempts \\ 60)

  defp assert_eventually(check, attempts) when attempts > 0 do
    if check.() do
      :ok
    else
      Process.sleep(25)
      assert_eventually(check, attempts - 1)
    end
  end

  defp assert_eventually(_check, 0), do: flunk("condition did not become true")
end
