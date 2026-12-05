defmodule Brood.Server.ConversationReadTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, ConversationRead, ConversationStore}

  setup do
    prev = System.get_env("BROOD_STATE_DIR")
    tmp = Path.join(System.tmp_dir!(), "brood_conv_read_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if prev,
        do: System.put_env("BROOD_STATE_DIR", prev),
        else: System.delete_env("BROOD_STATE_DIR")

      File.rm_rf!(tmp)
    end)

    :ok
  end

  test "dormant/1 and get/1 preserve persisted usage counters and measured context stats" do
    agent_id = "dormant-measured-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{provider: "anthropic", model: "claude-sonnet-5"})
    limit = AgentMetadata.context_limit("anthropic", "claude-sonnet-5")

    :ok =
      ConversationStore.append_message(%{role: "user", text: "hello"}, agent_id)

    :ok =
      ConversationStore.append_message(%{role: "assistant", text: "hi there"}, agent_id)

    :ok =
      ConversationStore.append_metadata(
        %{
          provider: "anthropic",
          model: "claude-sonnet-5",
          input_tokens: 42_000,
          input_tokens_source: :measured,
          cached_input_tokens: 12_000,
          output_tokens: 350,
          usage_input_tokens: 80_000,
          usage_cache_tokens: 20_000,
          usage_output_tokens: 900,
          usage_turns: 3
        },
        agent_id
      )

    dormant = ConversationRead.dormant(agent_id)
    assert {:ok, fetched} = ConversationRead.get(agent_id)
    assert fetched == dormant

    assert dormant.input_tokens == 42_000
    assert dormant.cached_input_tokens == 12_000
    assert dormant.output_tokens == 350
    assert dormant.usage_input_tokens == 80_000
    assert dormant.usage_cache_tokens == 20_000
    assert dormant.usage_output_tokens == 900
    assert dormant.usage_turns == 3

    assert dormant.context.used == 42_000
    assert dormant.context.limit == limit
    assert dormant.context.headroom == max(limit - 42_000, 0)
    assert dormant.context.used_pct == Float.round(42_000 / limit * 100, 1)
    assert dormant.context.source == :measured
    assert dormant.context.compacts_at == trunc(limit * AgentMetadata.compact_ratio())
    assert dormant.context.headroom_to_compact == max(dormant.context.compacts_at - 42_000, 0)
    assert dormant.context.compact_imminent == 42_000 >= dormant.context.compacts_at
    assert dormant.context.compact_ratio == AgentMetadata.compact_ratio()
    assert length(dormant.messages) == 2
  end

  test "dormant/1 returns baseline 0 / 0.0% context when no persisted metadata exists" do
    agent_id = "dormant-fresh-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{provider: "openai", model: "gpt-5.2"})
    limit = AgentMetadata.context_limit("openai", "gpt-5.2")

    assert {:ok, dormant} = ConversationRead.get(agent_id)
    assert dormant.messages == []
    assert dormant.context.used == 0
    assert dormant.context.used_pct == 0.0
    assert dormant.context.limit == limit
    assert dormant.context.headroom == limit
    assert dormant.context.source == :estimated
    assert dormant.context.compact_imminent == false
  end
end
