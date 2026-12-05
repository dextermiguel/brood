defmodule Brood.Server.Provider.CuratedTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.{Curated, Responses, Router}

  test "curated set pins codex, claude_code, grok, and the openrouter picks" do
    assert Curated.pinned?("codex", "gpt-5.6-sol")
    assert Curated.pinned?("codex", "gpt-5.6-terra")
    assert Curated.pinned?("codex", "gpt-5.6-luna")
    assert Curated.pinned?("xai", "grok-4.5")
    assert Curated.pinned?("openrouter", "google/gemini-3.8-flash")
    assert Curated.pinned?("openrouter", "deepseek/deepseek-v4-flash-0731")
    assert Curated.pinned?("openrouter", "moonshotai/kimi-k3")
    assert Curated.pinned?("openrouter", "z-ai/glm-5.2")
    assert Curated.pinned?("openrouter", "minimax/minimax-m3")

    # Every supported first-party Claude model is pinned under both explicit
    # transports. A direct API selection must remain provider=anthropic, while
    # the CLI fallback remains provider=claude_code.
    for %{model: model} <- Brood.Server.ClaudeCode.models() do
      assert Curated.pinned?("anthropic", model), "expected direct #{model} pinned"
      assert Curated.pinned?("claude_code", model), "expected CLI #{model} pinned"
    end

    refute Curated.pinned?("openrouter", "openai/gpt-5.2")
    refute Curated.pinned?("openai", "gpt-5.2-mini")
  end

  test "provider-documented effort defaults" do
    # OpenAI: medium across the gpt-5.6 family.
    assert Curated.default_effort("codex", "gpt-5.6-sol") == "medium"
    assert Curated.default_effort("codex", "gpt-5.6-terra") == "medium"
    assert Curated.default_effort("codex", "gpt-5.6-luna") == "medium"
    # xAI: high, cannot disable.
    assert Curated.default_effort("xai", "grok-4.5") == "high"
    # Kimi K3: vendor max -> xhigh.
    assert Curated.default_effort("openrouter", "moonshotai/kimi-k3") == "xhigh"
    # Unknown models fall back to medium.
    assert Curated.default_effort("openai", "gpt-5.2") == "medium"
  end

  test "effort level sets reflect per-model support" do
    assert Curated.capabilities("codex", "gpt-5.6-terra").effort_levels ==
             ["low", "medium", "high", "xhigh"]

    # Grok cannot disable reasoning and stops at high.
    assert Curated.capabilities("xai", "grok-4.5").effort_levels == ["low", "medium", "high"]

    # The Claude 4.6 line supports up to max; the 200k generation has no control.
    assert Curated.capabilities("claude_code", "claude-opus-4-6").effort_levels ==
             ["low", "medium", "high", "max"]

    assert Curated.capabilities("claude_code", "claude-haiku-4-5-20251001").effort_levels == []

    # MiniMax reasoning levels are unpublished: no effort UI.
    assert Curated.capabilities("openrouter", "minimax/minimax-m3").effort_levels == []
  end

  test "fast tier is advertised for Codex, Grok 4.6, and Gemini 3.8 Flash" do
    assert Curated.fast_mode_supported?("codex", "gpt-5.6-sol")
    assert Curated.fast_mode_supported?("codex", "gpt-5.6-terra")
    assert Curated.fast_mode_supported?("codex", "gpt-5.6-luna")
    assert Curated.fast_mode_supported?("xai", "grok-4.6")
    assert Curated.fast_mode_supported?("openrouter", "google/gemini-3.8-flash")
    refute Curated.fast_mode_supported?("xai", "grok-4.5")
    # Claude fast mode is an API-only preview the CLI cannot reach.
    refute Curated.fast_mode_supported?("claude_code", "claude-opus-5")

    assert Curated.fast_mode_model?("gpt-5.6-luna")
    assert Curated.fast_mode_model?("grok-4.6")
    assert Curated.fast_mode_model?("google/gemini-3.8-flash")
    refute Curated.fast_mode_model?("grok-4.5")
  end

  test "fast mode on gpt-6-astra puts priority on the Responses payload" do
    on = Responses.openai_payload([fast_mode: true, model: "gpt-6-astra"], "gpt-6-astra")
    assert on.service_tier == "priority"

    off = Responses.openai_payload([fast_mode: false, model: "gpt-6-astra"], "gpt-6-astra")
    refute off.service_tier == "priority"
  end

  test "annotate pins Astra with a max-inclusive effort ladder" do
    annotated = Curated.annotate(%{provider: "codex", model: "gpt-6-astra", available: true})
    assert annotated.pinned
    assert "max" in annotated.effort_levels
  end

  test "annotate marks pinned entries and defaults the rest" do
    pinned = Curated.annotate(%{provider: "xai", model: "grok-4.6", available: true})
    assert pinned.pinned
    assert pinned.effort_levels == ["low", "medium", "high"]
    assert pinned.default_effort == "high"
    assert pinned.fast_mode

    older = Curated.annotate(%{provider: "xai", model: "grok-4.5", available: true})
    assert older.pinned
    refute older.fast_mode

    other = Curated.annotate(%{provider: "openrouter", model: "qwen/qwen-max", available: true})
    refute other.pinned
    assert other.effort_levels == []
    assert other.default_effort == "medium"
  end

  test "Router delegates provider defaults to the curated table" do
    assert Router.default_effort("codex", "gpt-5.6-luna") == "medium"
    assert Router.default_effort("xai", "grok-4.5") == "high"
    refute Router.default_fast_mode("codex", "gpt-5.6-terra")
  end

  test "annotate preserves live-discovered effort_levels and pinned flags for unlisted models" do
    discovered_cc =
      Curated.annotate(%{
        provider: "claude_code",
        model: "claude-opus-5-5",
        pinned: true,
        effort_levels: ["low", "medium", "high", "xhigh", "max"],
        default_effort: "medium",
        fast_mode: false,
        available: true
      })

    assert discovered_cc.pinned
    assert discovered_cc.effort_levels == ["low", "medium", "high", "xhigh", "max"]

    discovered_ag =
      Curated.annotate(%{
        provider: "antigravity",
        model: "gemini-5-argon",
        pinned: true,
        effort_levels: ["low", "high", "max"],
        default_effort: "high",
        available: true
      })

    assert discovered_ag.pinned
    assert discovered_ag.effort_levels == ["low", "high", "max"]
    assert discovered_ag.default_effort == "high"

    discovered_anth =
      Curated.annotate(%{
        provider: "anthropic",
        model: "claude-opus-5-5",
        available: true
      })

    assert discovered_anth.pinned
    assert discovered_anth.effort_levels == ["low", "medium", "high", "xhigh", "max"]
  end
end
