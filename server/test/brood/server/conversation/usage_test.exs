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

  test "stale estimated input_tokens never overrides live projected_tokens in reports, compaction, or context_fits" do
    big_message = %{role: "assistant", text: String.duplicate("word ", 60_000)}

    for source <- [:estimated, "estimated"] do
      state = %{
        messages: [big_message],
        metadata: %{input_tokens: 6_773, input_tokens_source: source},
        settings: %{provider: "codex", model: "gpt-5.6-luna"}
      }

      live_estimate = Usage.projected_tokens(state)
      assert live_estimate > 50_000

      assert Usage.deciding_tokens(state) == live_estimate

      report = Usage.context_report(state)
      assert report.used == live_estimate
      assert report.source == :estimated
      assert report.measured == nil

      # When transcript exceeds a smaller model limit, context_fits uses the live
      # estimate instead of the stale 6,773 snapshot.
      oversized = %{
        state
        | messages: [
            %{
              role: "assistant",
              text:
                String.duplicate(
                  "token ",
                  Brood.Server.AgentMetadata.context_limit("codex", "gpt-5.6-luna")
                )
            }
          ]
      }

      assert {:error, _} = Usage.context_fits(oversized, "codex", "gpt-5.6-luna")
      assert Usage.auto_compact_needed?(oversized)
    end
  end

  test "account_usage uses billed_input_tokens for multi-round turns while keeping single-request context occupancy" do
    incoming = %{
      provider: "codex",
      input_tokens: 150_308,
      cached_input_tokens: 150_016,
      billed_input_tokens: 750_000,
      billed_cached_input_tokens: 740_000,
      output_tokens: 420
    }

    merged = Usage.merge_provider_metadata(%{provider: "codex"}, incoming, "codex")
    accounted = Usage.account_usage(merged, incoming)

    assert merged.input_tokens == 150_308
    assert merged.cached_input_tokens == 150_016
    assert merged.input_tokens_source == :measured
    refute Map.has_key?(merged, :billed_input_tokens)
    refute Map.has_key?(merged, :billed_cached_input_tokens)

    assert accounted.usage_input_tokens == 750_000
    assert accounted.usage_cache_tokens == 740_000
    assert accounted.usage_output_tokens == 420
    assert accounted.usage_turns == 1
  end

  test "context_fits rejects oversized unmeasured transcripts when input_tokens is absent" do
    limit = Brood.Server.AgentMetadata.context_limit("codex", "gpt-5.6-luna")

    state = %{
      messages: [%{role: "assistant", text: String.duplicate("token ", limit)}],
      metadata: %{},
      settings: %{provider: "codex", model: "gpt-5.6-luna"}
    }

    assert {:error, _} = Usage.context_fits(state, "codex", "gpt-5.6-luna")
  end

  test "inline MCP base64 image payloads in tool output do not trigger false auto-compaction" do
    # Reproduces a 1 MiB PNG serialized inside a tool message's JSON content list.
    # Previously ContextTokens divided the 1M base64 chars by 2 (~500k tokens),
    # tripping auto_compact_after_tool_needed? at 9% measured context.
    inline_image_output =
      Jason.encode!(%{
        "content" => [
          %{"type" => "text", "text" => "{:ok, %{path: \"atlas.png\"}}"},
          %{
            "type" => "image",
            "data" => String.duplicate("B", 1_048_000),
            "mimeType" => "image/png"
          }
        ]
      })

    tool_msg = %{
      role: "tool",
      tool: "elixir_repl",
      call_id: "call_img",
      code: "Brood.see(\"atlas.png\")",
      output: inline_image_output,
      status: "success"
    }

    state = %{
      messages: [
        %{role: "user", text: "inspect the atlas"},
        tool_msg
      ],
      metadata: %{
        input_tokens: 24_800,
        input_tokens_source: :measured
      },
      context_measurement_message_count: 1,
      settings: %{provider: "codex", model: "gpt-6.3-astra"}
    }

    assert Brood.Server.ContextTokens.estimate([tool_msg]) < 5_000
    refute Usage.auto_compact_after_tool_needed?(state)
    summary = Usage.live_context_summary(state)
    assert summary.used < 30_000
    refute summary.compact_imminent
  end

  test "ContextTokens prices nested MCP image envelopes as images, not base64 code" do
    b64 = String.duplicate("QUJD", 250_000)
    image = %{"type" => "image", "data" => b64, "mimeType" => "image/png"}
    inner = Jason.encode!(%{"content" => [%{"type" => "text", "text" => "ok"}, image]})
    nested = Jason.encode!(%{"content" => [%{"type" => "text", "text" => inner}]})
    tool = fn output -> %{role: "tool", call_id: "c", code: "see()", output: output} end

    nested_tokens = Brood.Server.ContextTokens.estimate([tool.(nested)])
    plain_tokens = Brood.Server.ContextTokens.estimate([tool.("ok")])

    assert nested_tokens ==
             plain_tokens + Brood.Server.Attachments.image_token_estimate()

    # URL-backed image JSON is ordinary text, not an inline image.
    url_json = ~s({"id":1,"content":[{"type":"image","data":"https://example.com/hero.png"}]})

    assert Brood.Server.ContextTokens.estimate([tool.(url_json)]) ==
             Brood.Server.ContextTokens.estimate([
               tool.(String.duplicate("x", String.length(url_json)))
             ])
  end
end
