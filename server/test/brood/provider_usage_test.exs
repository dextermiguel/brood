defmodule Brood.Server.ProviderUsageTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Conversation.Usage, as: ConversationUsage
  alias Brood.Server.Provider.{Capabilities, Event}
  alias Brood.Server.Provider.Usage, as: ProviderUsage

  test "Provider.Usage separates Antigravity step context occupancy from turn accumulation" do
    step1 =
      ProviderUsage.from_antigravity(%{
        "input_tokens" => 20_328,
        "cache_read_tokens" => 0,
        "output_tokens" => 328,
        "total_tokens" => 20_656
      })

    step2 =
      ProviderUsage.from_antigravity(%{
        "input_tokens" => 2_587,
        "cache_read_tokens" => 18_271,
        "output_tokens" => 45,
        "total_tokens" => 2_632
      })

    assert step1.context_tokens == 20_328
    assert step2.context_tokens == 20_858
    assert step2.uncached_input_tokens == 2_587
    assert step2.cached_input_tokens == 18_271

    turn = ProviderUsage.accumulate([step1, step2])
    assert turn.context_tokens == 20_858
    assert turn.uncached_input_tokens == 22_915
    assert turn.cached_input_tokens == 18_271
    assert turn.output_tokens == 373
  end

  test "Provider.Event.step_usage integrates with Conversation.Usage without false auto-compact" do
    step =
      ProviderUsage.from_antigravity(%{
        "input_tokens" => 2_292,
        "cache_read_tokens" => 18_996,
        "output_tokens" => 27,
        "total_tokens" => 2_319
      })

    %{event: "metadata.updated", metadata: incoming} =
      Event.step_usage(step, %{provider: "antigravity", model: "gemini-4-neon-medium"})

    metadata =
      %{}
      |> ConversationUsage.merge_provider_metadata(incoming, "antigravity")
      |> ConversationUsage.account_usage(incoming)

    assert metadata.input_tokens == 21_288
    assert metadata.cached_input_tokens == 18_996
    assert metadata.usage_input_tokens == 21_288
    assert metadata.usage_cache_tokens == 18_996
    assert metadata.usage_turns == 1

    state = %{
      settings: %{provider: "antigravity", model: "gemini-4-neon-medium"},
      metadata: metadata,
      messages: []
    }

    refute ConversationUsage.auto_compact_needed?(state)
  end

  test "Provider.Capabilities distinguishes CLI runtimes from direct HTTP providers" do
    agy = Capabilities.for_provider("antigravity")
    claude = Capabilities.for_provider("claude_code")
    google = Capabilities.for_provider("google")

    assert agy.native_session?
    assert agy.per_step_usage?
    refute agy.pruning?

    assert claude.native_session?
    assert claude.per_step_usage?

    codex = Capabilities.for_provider("codex")
    assert codex.native_session?
    refute codex.per_step_usage?
    assert codex.steering?
    refute codex.pruning?
    assert codex.compaction?

    refute google.native_session?
    assert google.pruning?
  end

  test "Provider.Usage normalizes Codex turn.completed billing without treating cumulative input_tokens as context occupancy" do
    usage =
      ProviderUsage.from_codex(%{
        "input_tokens" => 900_000,
        "cached_input_tokens" => 850_000,
        "output_tokens" => 250
      })

    assert usage.context_tokens == 0
    assert usage.cached_input_tokens == 850_000
    assert usage.uncached_input_tokens == 50_000
    assert usage.output_tokens == 250
  end
end
