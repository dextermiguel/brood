defmodule Brood.Server.Provider.Curated do
  @moduledoc """
  Curated model catalog: the pinned set shown by default in the picker, plus
  per-model capabilities researched ahead of time (effort levels, fast-tier
  support, provider-preferred default effort).

  Everything outside this set stays selectable but hidden behind the picker's
  "show all models" toggle. Capabilities are pinned in code deliberately:
  provider catalog APIs do not publish effort or fast-tier metadata, so these
  were verified against vendor docs (Aug 2026) rather than guessed at runtime.

  Effort levels use Brood Agent's ladder (low/medium/high/xhigh/max). Most vendors
  map their top tier to xhigh; Anthropic 4.6 models expose max as a distinct level. An empty level list means the model has no
  effort control (or it is unverified) - clients should not offer switching.
  """

  alias Brood.Server.ClaudeCode
  alias Brood.Server.Provider.ModelManifest
  alias Brood.Server.Provider.PinnedModels

  @recent_release_days 180

  @entries [
    # -- Codex (ChatGPT subscription): every supported model is pinned. -------
    # developers.openai.com/codex/models + /api/docs/guides/latest-model:
    # gpt-5.6 family accepts none..max (Brood Agent exposes low..xhigh), default medium.
    # Fast tier (priority service tier) is documented for the 5.6 family.
    %{
      provider: "codex",
      model: "gpt-5.6-sol",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: true,
      context_limit: 872_000,
      hint: "flagship balanced · ChatGPT subscription"
    },
    %{
      provider: "codex",
      model: "gpt-5.6-terra",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: true,
      context_limit: 872_000,
      hint: "strongest reasoning · ChatGPT subscription"
    },
    %{
      provider: "codex",
      model: "gpt-5.6-luna",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: true,
      context_limit: 872_000,
      hint: "fast and cheap · ChatGPT subscription"
    },
    # gpt-6-astra: vendor docs list low/medium/high/xhigh/max. The Codex
    # endpoint accepts the priority service tier for this model and rejects
    # the literal fast tier.
    %{
      provider: "codex",
      model: "gpt-6-astra",
      effort_levels: ["low", "medium", "high", "xhigh", "max"],
      default_effort: "medium",
      fast_mode: true,
      context_limit: 872_000,
      hint: "newest flagship · ChatGPT subscription"
    },
    # -- Meta Model API --------------------------------------------------------
    %{
      provider: "meta",
      model: "muse-spark-1.3",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "flagship agentic coding and reasoning · Meta API"
    },
    %{
      provider: "meta",
      model: "muse-spark-1.3-contributor",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "discounted training tier · Meta API"
    },
    # -- Muse Code CLI ---------------------------------------------------------
    %{
      provider: "muse_code",
      model: "muse-spark-1.3",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "headless CLI agent · Muse Code"
    },
    %{
      provider: "muse_code",
      model: "muse-spark-1.3-contributor",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "discounted training tier · Muse Code"
    },
    # -- Google Antigravity ----------------------------------------------------
    # Managed Google developer subscription via the official Antigravity CLI (`agy`).
    %{
      provider: "antigravity",
      model: "gemini-4-neon",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Gemini 4 Neon · Google Antigravity"
    },
    %{
      provider: "antigravity",
      model: "gemini-4-hydrogen",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Gemini 4 Hydrogen · Google Antigravity"
    },
    %{
      provider: "antigravity",
      model: "gemini-4-carbon",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Gemini 4 Carbon · Google Antigravity"
    },
    %{
      provider: "antigravity",
      model: "claude-opus-5-5",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Claude Opus 5.5 · Google Antigravity"
    },
    %{
      provider: "antigravity",
      model: "claude-sonnet-5-5",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Claude Sonnet 5.5 · Google Antigravity"
    },
    # -- Z.ai ------------------------------------------------------------------
    # docs.z.ai/guides/llm/glm-5.2: 1M context and reasoning_effort through max.
    # Brood maps the vendor's max tier to xhigh; Z.ai has no priority service tier.
    %{
      provider: "zai",
      model: "glm-5.2",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "xhigh",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "long-context coding and tool use · Z.ai API"
    },
    # -- xAI -------------------------------------------------------------------
    # docs.x.ai: reasoning_effort low/medium/high, default high, cannot disable.
    # Confirmed against api.x.ai/v1/responses: effort "none" is refused ("this
    # model does not support ... `none`") and "max" is invalid. "xhigh" is
    # accepted but clamped - measured reasoning tokens on one hard prompt were
    # low 3,319, high 16,908, xhigh 14,895, unset 13,070 - so the ladder tops
    # out at high, and unset tracks high, which is the pinned default.
    # Fast Mode is Priority Processing (service_tier: "priority") at 2x rates.
    # https://docs.x.ai/developers/advanced-api-usage/priority-processing
    %{
      provider: "xai",
      model: "grok-4.6",
      effort_levels: ["low", "medium", "high"],
      default_effort: "high",
      fast_mode: true,
      context_limit: 500_000,
      hint: "newest flagship agentic tool use · xAI"
    },
    %{
      provider: "xai",
      model: "grok-4.5",
      effort_levels: ["low", "medium", "high"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 500_000,
      hint: "fast, cheap agentic tool use · xAI"
    },
    # -- TeamoRouter -----------------------------------------------------------
    # teamorouter.com/docs/api-integration: Chat Completions for every family;
    # Fast mode is service_tier "fast" on GPT models.
    %{
      provider: "teamorouter",
      model: "gpt-5.6-sol",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: true,
      context_limit: 1_050_000,
      hint: "flagship balanced · TeamoRouter"
    },
    %{
      provider: "teamorouter",
      model: "claude-sonnet-5",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 200_000,
      hint: "Claude Sonnet 5 · TeamoRouter"
    },
    %{
      provider: "teamorouter",
      model: "kimi-k3",
      effort_levels: ["low", "high", "xhigh"],
      default_effort: "xhigh",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "frontier open-weights reasoning · TeamoRouter"
    },
    %{
      provider: "teamorouter",
      model: "deepseek-v4-flash",
      effort_levels: ["high", "xhigh"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "cheap & fast open-weights MoE · TeamoRouter"
    },
    # -- OpenRouter picks ------------------------------------------------------
    # openrouter.ai/google/gemini-3.8-flash - newest high-speed Gemini flash model;
    # supports priority service tier (Fast Mode) and low/medium/high reasoning.
    %{
      provider: "openrouter",
      model: "google/gemini-3.8-flash",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: true,
      context_limit: 1_048_576,
      hint: "fast multimodal reasoning · Google"
    },
    # openrouter.ai/deepseek/deepseek-v4-flash-0731 - newest flash variant;
    # reasoning high/max (max -> xhigh).
    %{
      provider: "openrouter",
      model: "deepseek/deepseek-v4-flash-0731",
      effort_levels: ["high", "xhigh"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "cheap & fast open-weights MoE · DeepSeek"
    },
    # platform.kimi.ai: low/high/max, default max (always thinks).
    %{
      provider: "openrouter",
      model: "moonshotai/kimi-k3",
      effort_levels: ["low", "high", "xhigh"],
      default_effort: "xhigh",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "frontier open-weights reasoning · Moonshot"
    },
    # z.ai/blog/glm-5.2: reasoning high/max; MIT open weights.
    %{
      provider: "openrouter",
      model: "z-ai/glm-5.2",
      effort_levels: ["high", "xhigh"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 1_048_576,
      hint: "open-weights long-horizon coding · Zhipu"
    },
    # minimax.io/blog/minimax-m3: reasoning levels unpublished - no effort UI.
    %{
      provider: "openrouter",
      model: "minimax/minimax-m3",
      effort_levels: [],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 524_288,
      hint: "very cheap multimodal agentic · MiniMax"
    },
    # -- Google AI Studio & Vertex AI ------------------------------------------
    %{
      provider: "google",
      model: "gemini-4-hydrogen",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 300_000,
      hint: "Gemini 4 Hydrogen · Google AI Studio"
    },
    %{
      provider: "google",
      model: "gemini-4-neon",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 300_000,
      hint: "Gemini 4 Neon · Google AI Studio"
    },
    %{
      provider: "google",
      model: "gemini-2.5-pro",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Gemini 2.5 Pro · Google AI Studio"
    },
    %{
      provider: "vertex",
      model: "gemini-2.5-pro",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Gemini 2.5 Pro · Vertex AI"
    },
    %{
      provider: "vertex",
      model: "gemini-4-hydrogen",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 300_000,
      hint: "Gemini 4 Hydrogen · Vertex AI"
    },
    # -- Tinfoil (verified secure enclaves) ------------------------------------
    # docs.tinfoil.sh/models/chat: traffic is pinned to an attested SEV-SNP/TDX
    # router enclave via the embedded `brood __tinfoil_proxy`.
    %{
      provider: "tinfoil",
      model: "kimi-k3-1-pro",
      effort_levels: ["low", "medium", "high", "xhigh"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "Kimi K3.1 Pro · Tinfoil verified enclave"
    },
    %{
      provider: "tinfoil",
      model: "glm-5-3",
      effort_levels: ["low", "high", "xhigh"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "GLM-5.3 · Tinfoil verified enclave"
    },
    %{
      provider: "tinfoil",
      model: "deepseek-v4-1-flash",
      effort_levels: ["low", "high", "xhigh"],
      default_effort: "high",
      fast_mode: false,
      context_limit: 1_000_000,
      hint: "DeepSeek V4.1 Flash · Tinfoil verified enclave"
    },
    %{
      provider: "tinfoil",
      model: "gpt-oss-120b",
      effort_levels: ["low", "medium", "high"],
      default_effort: "medium",
      fast_mode: false,
      context_limit: 131_072,
      hint: "GPT-OSS 120B · Tinfoil verified enclave"
    }
  ]

  # Claude Code: the whole supported list is pinned. Effort support varies per
  # model (code.claude.com/docs/en/model-config): the 5.x/4.8/4.7 line takes
  # low..xhigh, the 4.6 line stops at high, and the 200k-generation models have
  # no effort control at all. Anthropic does not publish per-model defaults, so
  # medium stands in. Fast mode is a Claude-API-only research preview (Opus 5 /
  # Opus 4.8) that the Claude Code CLI cannot use - all entries stay false.
  @claude_effort %{
    "claude-fable-5" => ["low", "medium", "high", "xhigh"],
    "claude-mythos-5" => ["low", "medium", "high", "xhigh"],
    "claude-opus-5" => ["low", "medium", "high", "xhigh"],
    "claude-sonnet-5" => ["low", "medium", "high", "xhigh"],
    "claude-opus-4-8" => ["low", "medium", "high", "xhigh"],
    "claude-opus-4-7" => ["low", "medium", "high", "xhigh"],
    "claude-opus-4-6" => ["low", "medium", "high", "max"],
    "claude-sonnet-4-6" => ["low", "medium", "high", "max"]
  }

  @claude_providers ["anthropic", "claude_code"]

  @doc "All curated entries, first-party Claude models expanded per transport."
  def entries do
    @entries ++ Enum.flat_map(@claude_providers, &claude_entries/1)
  end

  defp claude_entries(provider) do
    Enum.map(ClaudeCode.models(), fn %{model: model} = entry ->
      %{
        provider: provider,
        model: model,
        effort_levels: Map.get(@claude_effort, model, []),
        default_effort: "medium",
        fast_mode: false,
        context_limit: entry.context_limit,
        hint: entry.hint
      }
    end)
  end

  @doc "Whether this exact model is in the curated (pinned) set."
  def pinned?(provider, model) do
    Enum.any?(entries(), &(&1.provider == provider and &1.model == model))
  end

  @doc "Capability entry for a model, or nil when it is not curated."
  def capabilities("antigravity", model) when is_binary(model) do
    base = Brood.Server.Antigravity.normalize_model(model)

    Enum.find(
      entries(),
      &(&1.provider == "antigravity" and (&1.model == model or &1.model == base))
    )
  end

  def capabilities(provider, model) do
    Enum.find(entries(), &(&1.provider == provider and &1.model == model))
  end

  @doc "Provider-preferred effort when the user has no per-model preference."
  def default_effort(provider, model) do
    case capabilities(provider, model) do
      %{default_effort: effort} -> effort
      nil -> "medium"
    end
  end

  @doc "Provider-preferred Fast Mode when the user has no per-model preference."
  def default_fast_mode(_provider, _model), do: false

  @doc "Whether the model supports a fast/priority service tier."
  def fast_mode_supported?(provider, model) do
    case capabilities(provider, model) do
      %{fast_mode: fast} -> fast
      nil -> false
    end
  end

  @doc """
  Fast-tier support looked up by bare model id, for request paths that do not
  carry a provider id (the shared Responses engine).
  """
  def fast_mode_model?(model) when is_binary(model) do
    Enum.any?(entries(), &(&1.model == model and &1.fast_mode))
  end

  def fast_mode_model?(_model), do: false

  @doc "Annotates a catalog model map with pinned/capability fields."
  # Local models the user actually pulled should not hide behind "show all".
  def annotate(%{provider: provider} = entry) when provider in ["ollama", "llamacpp"] do
    pinned = apply_pin_override(provider, Map.get(entry, :model), true)

    Map.merge(entry, %{
      pinned: pinned,
      effort_levels: [],
      default_effort: "medium",
      fast_mode: false
    })
  end

  def annotate(%{provider: "antigravity", model: model} = entry) do
    fallback =
      case capabilities("antigravity", model) do
        nil ->
          {base_model, embedded} = Brood.Server.Antigravity.split_effort_suffix(model)
          effort_levels = Brood.Server.Antigravity.supported_efforts(base_model)

          %{
            pinned: false,
            effort_levels: effort_levels,
            default_effort: embedded || "medium",
            fast_mode: false
          }

        caps ->
          %{
            pinned: true,
            effort_levels: caps.effort_levels,
            default_effort: caps.default_effort,
            fast_mode: caps.fast_mode
          }
      end

    base = merge_live_capabilities(entry, fallback)
    pinned = apply_pin_override("antigravity", model, base.pinned)
    Map.merge(entry, %{base | pinned: pinned})
  end

  def annotate(%{provider: provider, model: model} = entry) do
    fallback =
      case capabilities(provider, model) do
        nil ->
          case ModelManifest.lookup(provider, model) do
            %{reasoning: reasoning, effort_levels: effort_levels, release_date: release_date} ->
              %{
                pinned: recent_release?(release_date),
                effort_levels: if(reasoning, do: effort_levels, else: []),
                default_effort: "medium",
                fast_mode: false
              }

            nil ->
              default_provider_capabilities(provider, model)
          end

        caps ->
          %{
            pinned: true,
            effort_levels: caps.effort_levels,
            default_effort: caps.default_effort,
            fast_mode: caps.fast_mode
          }
      end

    base = merge_live_capabilities(entry, fallback)
    pinned = apply_pin_override(provider, model, base.pinned)
    Map.merge(entry, %{base | pinned: pinned})
  end

  defp merge_live_capabilities(entry, fallback) do
    %{
      pinned: if(is_boolean(Map.get(entry, :pinned)), do: entry.pinned, else: fallback.pinned),
      effort_levels:
        if(is_list(Map.get(entry, :effort_levels)),
          do: entry.effort_levels,
          else: fallback.effort_levels
        ),
      default_effort:
        if(is_binary(Map.get(entry, :default_effort)),
          do: entry.default_effort,
          else: fallback.default_effort
        ),
      fast_mode:
        if(is_boolean(Map.get(entry, :fast_mode)), do: entry.fast_mode, else: fallback.fast_mode)
    }
  end

  defp default_provider_capabilities("anthropic", model) when is_binary(model) do
    cond do
      Regex.match?(~r/^claude-[a-z]+-(5|4-[789])(?:-|$)/, model) ->
        %{
          pinned: true,
          effort_levels: ["low", "medium", "high", "xhigh", "max"],
          default_effort: "medium",
          fast_mode: false
        }

      Regex.match?(~r/^claude-[a-z]+-4-6(?:-|$)/, model) ->
        %{
          pinned: true,
          effort_levels: ["low", "medium", "high", "max"],
          default_effort: "medium",
          fast_mode: false
        }

      true ->
        %{pinned: false, effort_levels: [], default_effort: "medium", fast_mode: false}
    end
  end

  defp default_provider_capabilities(_provider, _model) do
    %{pinned: false, effort_levels: [], default_effort: "medium", fast_mode: false}
  end

  defp apply_pin_override(provider, model, default_pinned) do
    case PinnedModels.override(provider, model) do
      :pinned -> true
      :unpinned -> false
      :default -> default_pinned
    end
  end

  defp recent_release?(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} ->
        diff = Date.diff(Date.utc_today(), date)
        diff >= -7 and diff <= @recent_release_days

      _ ->
        false
    end
  end

  defp recent_release?(_), do: false
end
