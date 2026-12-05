defmodule Brood.Server.Conversation.UsageTest do
  use ExUnit.Case, async: true

  alias Brood.Server.ContextTokens
  alias Brood.Server.Conversation.Usage

  test "account_usage bills measured input and skips estimates" do
    base = %{}

    estimated =
      Usage.account_usage(base, %{input_tokens: 100, input_tokens_source: :estimated})

    assert estimated == base

    measured =
      Usage.account_usage(base, %{
        input_tokens: 100,
        cached_input_tokens: 20,
        output_tokens: 5
      })

    assert measured.usage_input_tokens == 100
    assert measured.usage_cache_tokens == 20
    assert measured.usage_output_tokens == 5
    assert measured.usage_turns == 1

    # Anthropic-style separate counters: input < cache → add
    anthropic =
      Usage.account_usage(base, %{
        input_tokens: 10,
        cached_input_tokens: 50,
        output_tokens: 1
      })

    assert anthropic.usage_input_tokens == 60
  end

  test "merge_provider_metadata drops prior usage on provider change and marks measured" do
    current = %{
      provider: "anthropic",
      input_tokens: 9,
      input_tokens_source: :measured,
      cached_input_tokens: 1
    }

    merged =
      Usage.merge_provider_metadata(current, %{input_tokens: 42, output_tokens: 3}, "xai")

    assert merged.input_tokens == 42
    assert merged.input_tokens_source == :measured
    assert merged.output_tokens == 3
    refute Map.has_key?(merged, :cached_input_tokens)
  end

  test "strip_provider_context_limit removes catalog window keys" do
    stripped =
      Usage.strip_provider_context_limit(%{
        :context_limit => 500_000,
        "context_limit" => 1,
        :x => 1
      })

    assert stripped == %{x: 1}
  end

  test "percent and usage_source edge cases" do
    assert Usage.percent(50, 0) == 0.0
    assert Usage.percent(50, 200) == 25.0
    assert Usage.usage_source(%{}, nil) == :estimated
    assert Usage.usage_source(%{input_tokens_source: :measured}, 1) == :measured
    assert Usage.usage_source(%{}, 1) == :unknown
  end

  test "deciding_tokens prefers measured meter over estimate" do
    state = %{
      messages: [],
      metadata: %{input_tokens: 12000},
      settings: %{provider: "xai", model: "grok"}
    }

    assert Usage.deciding_tokens(state) == 12000

    bare = %{state | metadata: %{}}
    assert Usage.deciding_tokens(bare) == Usage.projected_tokens(bare)
    assert Usage.deciding_tokens(bare) == 0
  end

  test "projected_tokens counts transcript messages only" do
    message = %{role: "user", text: String.duplicate("hello ", 80)}

    state = %{
      messages: [message],
      metadata: %{},
      settings: %{provider: "xai", model: "grok"}
    }

    assert Usage.projected_tokens(state) == ContextTokens.estimate([message])
    refute Usage.projected_tokens(state) == 0
  end

  test "context_report prefers measured used and keeps the message-token estimate" do
    message = %{role: "user", text: "hello"}

    state = %{
      messages: [message],
      metadata: %{input_tokens: 42_000, input_tokens_source: :measured},
      settings: %{provider: "openai", model: "gpt-5.2"}
    }

    report = Usage.context_report(state)

    assert report.used == 42_000
    assert report.estimated == ContextTokens.estimate([message])
    assert report.source == :measured
    assert report.limit == Brood.Server.AgentMetadata.context_limit("openai", "gpt-5.2")
  end

  test "project_metadata anchors to measured baseline and subtracts reclaimed delta" do
    tool_msg = %{
      role: "tool",
      tool: "elixir_repl",
      call_id: "call_abc",
      code: "Enum.to_list(1..1000)",
      output: String.duplicate("data", 500)
    }

    state = %{
      messages: [tool_msg],
      metadata: %{input_tokens: 20_000, input_tokens_source: :measured},
      settings: %{provider: "openrouter", model: "google/gemini-3.8-flash"}
    }

    new_projection = %{pruned_tool_calls: ["call_abc"]}
    projected = Usage.project_metadata(state, new_projection)
    reclaimed = ContextTokens.estimate([tool_msg])

    assert projected.input_tokens_source == :measured
    assert projected.input_tokens == 20_000 - reclaimed
  end

  test "resync_metadata preserves measured source and accounts for tail messages" do
    state = %{
      messages: [%{role: "assistant", text: "Done with everything."}],
      metadata: %{input_tokens: 15_000, input_tokens_source: :measured},
      settings: %{provider: "openrouter", model: "google/gemini-3.8-flash"},
      context_measurement_message_count: 0
    }

    resynced = Usage.resync_metadata(state)
    assert resynced.input_tokens_source == :measured
    assert resynced.input_tokens >= 15_000
  end

  test "account_usage does not double-count cache and context_report/auto_compact_needed reflect full prompt tokens" do
    billed =
      Usage.account_usage(%{}, %{
        input_tokens: 25_000,
        cached_input_tokens: 22_000,
        output_tokens: 100
      })

    assert billed.usage_input_tokens == 25_000
    assert billed.usage_cache_tokens == 22_000

    limit = Brood.Server.AgentMetadata.context_limit("anthropic", "claude-sonnet-5")
    threshold = trunc(limit * Brood.Server.AgentMetadata.compact_ratio())

    state = %{
      messages: [%{role: "user", text: "hi"}],
      metadata: %{
        input_tokens: threshold,
        cached_input_tokens: threshold - 1_000,
        input_tokens_source: :measured
      },
      settings: %{provider: "anthropic", model: "claude-sonnet-5"}
    }

    report = Usage.context_report(state)
    assert report.used == threshold
    assert report.compact_imminent == true
    assert Usage.auto_compact_needed?(state)
  end

  test "projection_invalidated? reads task flag" do
    assert Usage.projection_invalidated?(%{task: %{projection_invalidated: true}})
    refute Usage.projection_invalidated?(%{task: %{}})
    refute Usage.projection_invalidated?(%{task: nil})
  end
end
