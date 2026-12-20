defmodule Brood.Server.Provider.Router do
  @moduledoc false

  @providers %{
    "anthropic" => Brood.Server.Anthropic,
    "antigravity" => Brood.Server.Antigravity,
    "claude_code" => Brood.Server.ClaudeCode,
    "codex" => Brood.Server.Codex,
    "fireworks" => Brood.Server.Fireworks,
    "google" => Brood.Server.Google,
    "meta" => Brood.Server.Meta,
    "muse_code" => Brood.Server.MuseCode,
    "openai" => Brood.Server.OpenAI,
    "openrouter" => Brood.Server.OpenRouter,
    "teamorouter" => Brood.Server.TeamoRouter,
    "tinfoil" => Brood.Server.Tinfoil,
    "vertex" => Brood.Server.Vertex,
    "zai" => Brood.Server.ZAI,
    "xai" => Brood.Server.XAI,
    "ollama" => Brood.Server.Ollama,
    "llamacpp" => Brood.Server.LlamaCpp
  }

  @wrappers %{
    "anthropic" => Brood.Server.Provider.Anthropic,
    "antigravity" => Brood.Server.Provider.Antigravity,
    "claude_code" => Brood.Server.Provider.ClaudeCode,
    "codex" => Brood.Server.Provider.Codex,
    "fireworks" => Brood.Server.Provider.Fireworks,
    "google" => Brood.Server.Provider.Google,
    "meta" => Brood.Server.Provider.Meta,
    "muse_code" => Brood.Server.Provider.MuseCode,
    "openai" => Brood.Server.Provider.OpenAI,
    "openrouter" => Brood.Server.Provider.OpenRouter,
    "teamorouter" => Brood.Server.Provider.TeamoRouter,
    "tinfoil" => Brood.Server.Provider.Tinfoil,
    "vertex" => Brood.Server.Provider.Vertex,
    "zai" => Brood.Server.Provider.ZAI,
    "xai" => Brood.Server.Provider.XAI,
    "ollama" => Brood.Server.Provider.Ollama,
    "llamacpp" => Brood.Server.Provider.LlamaCpp
  }

  # Preferred picker order and seed defaults. Live catalogs extend this list.
  @catalog [
    %{provider: "openai", model: "gpt-5.2", context_limit: 272_000, hint: "OpenAI API"},
    %{
      provider: "anthropic",
      model: "claude-sonnet-5",
      context_limit: 200_000,
      hint: "Anthropic API"
    },
    %{
      provider: "google",
      model: "gemini-4-hydrogen",
      context_limit: 300_000,
      hint: "Gemini 4 Hydrogen · Google AI Studio"
    },
    %{
      provider: "google",
      model: "gemini-4-neon",
      context_limit: 300_000,
      hint: "Gemini 4 Neon · Google AI Studio"
    },
    %{
      provider: "google",
      model: "gemini-2.5-pro",
      context_limit: 1_000_000,
      hint: "Gemini 2.5 Pro · Google AI Studio"
    },
    %{
      provider: "vertex",
      model: "gemini-2.5-pro",
      context_limit: 1_000_000,
      hint: "Gemini 2.5 Pro · Vertex AI"
    },
    %{
      provider: "vertex",
      model: "gemini-4-hydrogen",
      context_limit: 300_000,
      hint: "Gemini 4 Hydrogen · Vertex AI"
    },
    %{
      provider: "meta",
      model: "muse-spark-1.3",
      context_limit: 1_048_576,
      hint: "Meta Muse Spark 1.3 · Meta API"
    },
    %{
      provider: "meta",
      model: "muse-spark-1.3-contributor",
      context_limit: 1_048_576,
      hint: "Meta Muse Spark 1.3 Contributor · Meta API"
    },
    %{
      provider: "muse_code",
      model: "muse-spark-1.3",
      context_limit: 1_048_576,
      hint: "Muse Code CLI (muse exec)"
    },
    %{
      provider: "antigravity",
      model: "gemini-4-neon",
      context_limit: 1_000_000,
      hint: "Gemini 4 Neon · Antigravity"
    },
    %{
      provider: "antigravity",
      model: "gemini-4-hydrogen",
      context_limit: 1_000_000,
      hint: "Gemini 4 Hydrogen · Antigravity"
    },
    %{
      provider: "antigravity",
      model: "gemini-4-carbon",
      context_limit: 1_000_000,
      hint: "Gemini 4 Carbon · Antigravity"
    },
    %{
      provider: "antigravity",
      model: "claude-opus-5-5",
      context_limit: 1_000_000,
      hint: "Claude Opus 5.5 · Antigravity"
    },
    %{
      provider: "antigravity",
      model: "claude-sonnet-5-5",
      context_limit: 1_000_000,
      hint: "Claude Sonnet 5.5 · Antigravity"
    },
    %{
      provider: "claude_code",
      model: "claude-sonnet-5",
      context_limit: 1_000_000,
      hint: "Claude Sonnet 5 · Claude Code"
    },
    %{
      provider: "zai",
      model: "glm-5.2",
      context_limit: 1_000_000,
      hint: "long-context coding and tool use · Z.ai API"
    },
    %{
      provider: "xai",
      model: "grok-4.6",
      context_limit: 500_000,
      hint: "newest flagship agentic tool use · xAI"
    },
    # Kept alongside 4.6: this seed is also the offline validity list, so
    # dropping a model here makes an existing pinned selection invalid.
    %{
      provider: "xai",
      model: "grok-4.5",
      context_limit: 500_000,
      hint: "fast, cheap agentic tool use · xAI"
    },
    %{
      provider: "openrouter",
      model: "openai/gpt-5.2",
      context_limit: 128_000,
      hint: "OpenRouter API"
    },
    %{
      provider: "teamorouter",
      model: "gpt-5.6-sol",
      context_limit: 1_050_000,
      hint: "flagship balanced · TeamoRouter"
    },
    %{
      provider: "teamorouter",
      model: "claude-sonnet-5",
      context_limit: 200_000,
      hint: "Claude Sonnet 5 · TeamoRouter"
    },
    %{
      provider: "teamorouter",
      model: "kimi-k3",
      context_limit: 1_048_576,
      hint: "frontier open-weights reasoning · TeamoRouter"
    },
    %{
      provider: "teamorouter",
      model: "deepseek-v4-flash",
      context_limit: 1_048_576,
      hint: "cheap & fast open-weights MoE · TeamoRouter"
    },
    %{
      provider: "codex",
      model: "gpt-5.6-terra",
      context_limit: 272_000,
      hint: "strongest reasoning · ChatGPT subscription"
    },
    %{
      provider: "codex",
      model: "gpt-5.6-luna",
      context_limit: 272_000,
      hint: "fast and cheap · ChatGPT subscription"
    },
    %{
      provider: "codex",
      model: "gpt-5.6-sol",
      context_limit: 272_000,
      hint: "flagship balanced · ChatGPT subscription"
    },
    %{
      provider: "codex",
      model: "gpt-6-astra",
      context_limit: 272_000,
      hint: "newest flagship · ChatGPT subscription"
    },
    # Curated OpenRouter picks (see Provider.Curated for capabilities).
    %{
      provider: "openrouter",
      model: "deepseek/deepseek-v4-flash-0731",
      context_limit: 1_048_576,
      hint: "cheap & fast open-weights MoE · DeepSeek"
    },
    %{
      provider: "openrouter",
      model: "moonshotai/kimi-k3",
      context_limit: 1_048_576,
      hint: "frontier open-weights reasoning · Moonshot"
    },
    %{
      provider: "openrouter",
      model: "z-ai/glm-5.2",
      context_limit: 1_048_576,
      hint: "open-weights long-horizon coding · Zhipu"
    },
    %{
      provider: "openrouter",
      model: "minimax/minimax-m3",
      context_limit: 524_288,
      hint: "very cheap multimodal agentic · MiniMax"
    },
    # Fireworks seeds. This list doubles as the offline validity list, so a
    # pinned selection stays valid when the live catalog cannot be fetched.
    %{
      provider: "fireworks",
      model: "accounts/fireworks/models/kimi-k2-instruct",
      context_limit: 131_072,
      hint: "fast open-weights agentic · Fireworks"
    },
    %{
      provider: "fireworks",
      model: "accounts/fireworks/models/deepseek-v3",
      context_limit: 131_072,
      hint: "open-weights reasoning · Fireworks"
    },
    # Tinfoil verified-enclave seeds.
    %{
      provider: "tinfoil",
      model: "kimi-k3-1-pro",
      context_limit: 1_000_000,
      hint: "Kimi K3.1 Pro · Tinfoil verified enclave"
    },
    %{
      provider: "tinfoil",
      model: "glm-5-3",
      context_limit: 1_000_000,
      hint: "GLM-5.3 · Tinfoil verified enclave"
    },
    %{
      provider: "tinfoil",
      model: "deepseek-v4-1-flash",
      context_limit: 1_000_000,
      hint: "DeepSeek V4.1 Flash · Tinfoil verified enclave"
    },
    %{
      provider: "tinfoil",
      model: "gpt-oss-120b",
      context_limit: 131_072,
      hint: "GPT-OSS 120B · Tinfoil verified enclave"
    }
  ]

  @provider_order [
    "codex",
    "claude_code",
    "muse_code",
    "antigravity",
    "openai",
    "meta",
    "anthropic",
    "google",
    "vertex",
    "zai",
    "xai",
    "openrouter",
    "teamorouter",
    "fireworks",
    "tinfoil",
    "ollama",
    "llamacpp"
  ]

  @limits_key {__MODULE__, :context_limits}

  # The model a provider should land on right after `brood login` succeeds, so
  # authenticating also finishes the job of selecting something usable.
  def provider_default_model("ollama"), do: Brood.Server.Ollama.default_selection()
  def provider_default_model("llamacpp"), do: Brood.Server.LlamaCpp.default_selection()

  def provider_default_model(provider) when is_binary(provider) do
    case Enum.find(@catalog, &(&1.provider == provider)) do
      nil -> Brood.Server.CustomProvider.default_selection(provider)
      choice -> Map.take(choice, [:provider, :model])
    end
  end

  def provider_default_model(_provider), do: nil

  @doc """
  Provider-preferred reasoning effort for a model when the user has not saved a
  per-model preference. Backed by the curated capability table.
  """
  defdelegate default_effort(provider, model), to: Brood.Server.Provider.Curated

  @doc """
  Provider-preferred Fast Mode for a model when the user has not saved a
  per-model preference. Backed by the curated capability table.
  """
  defdelegate default_fast_mode(provider, model), to: Brood.Server.Provider.Curated

  def supported?(id) when is_binary(id),
    do: Map.has_key?(@providers, id) or Brood.Server.CustomProvider.known?(id)

  def supported?(_id), do: false

  def context_limit(provider, model \\ nil)

  def context_limit("claude_code", model), do: Brood.Server.ClaudeCode.context_limit(model)

  def context_limit("codex", model), do: Brood.Server.Codex.context_limit(model)

  def context_limit("llamacpp" = provider, model) when is_binary(model) do
    case remembered_limit(provider, model) do
      limit when is_integer(limit) -> limit
      nil -> schedule_local_context_refresh(provider, model)
    end
  end

  def context_limit(provider, model) when is_binary(provider) do
    remembered = remembered_limit(provider, model)

    cond do
      is_integer(remembered) ->
        remembered

      match?(
        %{context_limit: _},
        Enum.find(@catalog, &(&1.provider == provider and &1.model == model))
      ) ->
        Enum.find(@catalog, &(&1.provider == provider and &1.model == model)).context_limit

      true ->
        manifest_context_limit(provider, model)
    end
  end

  def context_limit(_provider, _model), do: nil

  # Resolve credentials and, when possible, replace the bundled seed catalog with
  # each provider's live model list. Failures fall back to the seed entry so the
  # picker still works offline or with a broken catalog endpoint.
  def available_models(opts \\ []) do
    models =
      (@provider_order ++ Brood.Server.Credentials.registered_providers())
      |> Enum.uniq()
      |> Task.async_stream(
        fn provider -> provider_models(provider, opts) end,
        ordered: true,
        timeout: Keyword.get(opts, :timeout, 20_000),
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.flat_map(fn
        {:ok, models} when is_list(models) ->
          models

        {:exit, {provider, _reason}} ->
          fallback_models(provider, false, "model catalog timed out")

        {:exit, _} ->
          []
      end)

    remember_limits(models)
    Enum.map(models, &Brood.Server.Provider.Curated.annotate/1)
  end

  # Offline-fast catalog shared by /models-derived validation (e.g. the
  # permission classifier): seed entries plus live models whose context limits
  # the picker already remembered. Never touches provider endpoints, so callers
  # get the same view the picker had the last time it fetched, deterministically.
  def known_models do
    seed = Enum.map(@catalog, &normalize_model(&1.provider, &1))
    seed = seed ++ local_known_models() ++ custom_known_models()
    merge_known(seed, remembered_model_entries())
  end

  defp local_known_models do
    Enum.flat_map(
      [
        {"ollama", Brood.Server.Ollama.default_selection(), "local Ollama"},
        {"llamacpp", Brood.Server.LlamaCpp.default_selection(), "local llama.cpp"}
      ],
      fn
        {provider, %{model: model}, hint} ->
          case remembered_limit(provider, model) do
            limit when is_integer(limit) ->
              [normalize_model(provider, %{model: model, context_limit: limit, hint: hint})]

            _ ->
              [normalize_model(provider, %{model: model, context_limit: nil, hint: hint})]
          end

        _ ->
          []
      end
    )
  end

  defp custom_known_models do
    Enum.flat_map(Brood.Server.Credentials.registered_providers(), fn provider ->
      case Brood.Server.CustomProvider.default_selection(provider) do
        %{model: model} ->
          case remembered_limit(provider, model) do
            limit when is_integer(limit) ->
              [normalize_model(provider, %{model: model, context_limit: limit, hint: provider})]

            _ ->
              [normalize_model(provider, %{model: model, context_limit: nil, hint: provider})]
          end

        _ ->
          []
      end
    end)
  end

  # The remembered-limits table doubles as the live model list: every entry the
  # picker fetches gets a remembered context limit, so its keys already capture
  # exactly which live models were seen.
  defp remembered_model_entries do
    case :persistent_term.get(@limits_key, %{}) do
      limits when is_map(limits) ->
        for {provider, inner} <- limits,
            {model, limit} <- inner,
            is_binary(provider) and is_binary(model) and is_integer(limit) do
          %{provider: provider, model: model, context_limit: limit, hint: nil}
        end

      _ ->
        []
    end
  end

  defp merge_known(seed, remembered) do
    seed
    |> Kernel.++(remembered)
    |> Enum.reduce(%{}, fn model, acc ->
      Map.update(acc, {model.provider, model.model}, model, fn existing ->
        %{model | hint: model.hint || existing.hint}
      end)
    end)
    |> Map.values()
    |> Enum.sort_by(fn model ->
      {Enum.find_index(@catalog, &(&1.provider == model.provider)) || 99, model.model}
    end)
  end

  # Agent creation and defaults must stay offline-fast: only credential-check the
  # seed catalog. The /model picker uses available_models/1 for live lists.
  def default_model do
    models = seed_availability()

    preferred =
      Enum.find_value(@catalog, fn choice ->
        if Enum.any?(
             models,
             &(&1.available and &1.provider == choice.provider and &1.model == choice.model)
           ) do
          Map.take(choice, [:provider, :model])
        end
      end)

    preferred || Brood.Server.Ollama.default_selection() ||
      Brood.Server.LlamaCpp.default_selection() ||
      custom_default_model() ||
      case Enum.find(models, & &1.available) do
        nil -> nil
        choice -> Map.take(choice, [:provider, :model])
      end
  end

  defp custom_default_model do
    Brood.Server.Credentials.registered_providers()
    |> Enum.find_value(&Brood.Server.CustomProvider.default_selection/1)
  end

  defp seed_availability do
    # Match the historical API-key seed set; Codex remains subscription-login only
    # and is selected via the live picker / explicit defaults, not env defaults.
    @catalog
    |> Enum.reject(&(&1.provider in ["codex", "claude_code"]))
    |> Enum.map(fn choice ->
      case seed_credential(choice.provider) do
        {:ok, source} ->
          Map.merge(normalize_model(choice.provider, choice), %{
            available: true,
            credential_source: source
          })

        {:error, reason} ->
          Map.merge(normalize_model(choice.provider, choice), %{
            available: false,
            reason: reason
          })
      end
    end)
  end

  defp seed_credential(provider) do
    case Brood.Server.Credentials.resolve(provider) do
      {:ok, %{source: source}} -> {:ok, source}
      {:error, reason} -> {:error, reason}
    end
  end

  def complete(id, messages, repl, on_delta, on_tool, on_inbox, opts) do
    if id != "codex" and Keyword.get(opts, :effort) == "persistent" do
      {:error,
       "persistent effort is only supported on Codex models that advertise it (got #{id})"}
    else
      do_complete(id, messages, repl, on_delta, on_tool, on_inbox, opts)
    end
  end

  defp do_complete(id, messages, repl, on_delta, on_tool, on_inbox, opts) do
    messages =
      if Keyword.get(opts, :inject_runtime_context, false),
        do: Brood.Server.Prompt.inject_runtime_context(messages, opts),
        else: messages

    case Map.fetch(@wrappers, id) do
      {:ok, provider} ->
        provider.complete(messages, repl, on_delta, on_tool, on_inbox, opts)

      :error ->
        if Brood.Server.CustomProvider.known?(id) do
          Brood.Server.CustomProvider.complete(
            id,
            messages,
            repl,
            on_delta,
            on_tool,
            on_inbox,
            opts
          )
        else
          {:error, "unsupported provider: #{inspect(id)}"}
        end
    end
  end

  defp provider_models(provider, opts) do
    result =
      case Map.fetch(@providers, provider) do
        {:ok, adapter} -> adapter.list_models(opts)
        :error -> Brood.Server.CustomProvider.list_models(provider, opts)
      end

    case result do
      {:ok, %{models: models, source: source}} when is_list(models) and models != [] ->
        models
        |> Enum.map(&normalize_model(provider, &1))
        |> Enum.map(&Map.merge(&1, %{available: true, credential_source: source}))

      {:ok, %{models: [], source: source}} ->
        fallback_models(provider, true, nil, source)

      {:error, {:credentials, reason}} ->
        fallback_models(provider, false, reason)

      {:error, {:fetch, reason}} ->
        # Credentials worked; keep the seed models selectable offline.
        fallback_models(provider, true, "catalog unavailable: #{reason}", :resolved)

      {:error, {:proxy, reason}} ->
        fallback_models(provider, false, "enclave verification failed: #{reason}")

      other ->
        fallback_models(provider, false, "unexpected catalog response: #{inspect(other)}")
    end
  end

  defp custom_fallback_seeds(provider) do
    case Brood.Server.CustomProvider.default_selection(provider) do
      %{model: model} ->
        [%{provider: provider, model: model, context_limit: nil, hint: provider}]

      _ ->
        []
    end
  end

  defp fallback_models(provider, available, reason, source \\ nil) do
    seeds =
      case Enum.filter(@catalog, &(&1.provider == provider)) do
        [] -> custom_fallback_seeds(provider)
        found -> found
      end

    seeds
    |> Enum.map(fn choice ->
      base = normalize_model(provider, choice)

      if available do
        Map.merge(base, %{available: true, credential_source: source || :fallback})
      else
        Map.merge(base, %{available: false, reason: reason || "unavailable"})
      end
    end)
  end

  defp normalize_model(provider, model) when is_map(model) do
    name = model[:model] || model["model"]
    limit = model[:context_limit] || model["context_limit"]
    limit = if is_integer(limit), do: limit, else: seed_context_limit(provider, name)
    hint = model[:hint] || model["hint"] || model[:display_name] || model["display_name"]

    %{
      provider: provider,
      model: name,
      context_limit: limit,
      hint: hint || provider
    }
    |> put_optional_capability(:effort_levels, model, &is_list/1)
    |> put_optional_capability(:default_effort, model, &is_binary/1)
    |> put_optional_capability(:pinned, model, &is_boolean/1)
    |> put_optional_capability(:fast_mode, model, &is_boolean/1)
  end

  defp put_optional_capability(acc, key, source, guard_fun) do
    case Map.fetch(source, key) do
      {:ok, value} -> if guard_fun.(value), do: Map.put(acc, key, value), else: acc
      :error -> acc
    end
  end

  defp seed_context_limit(provider, model) do
    case Enum.find(@catalog, &(&1.provider == provider and &1.model == model)) do
      %{context_limit: limit} -> limit
      nil -> manifest_context_limit(provider, model)
    end
  end

  defp manifest_context_limit(provider, model) when is_binary(model) do
    case Brood.Server.Provider.ModelManifest.lookup(provider, model) do
      %{context_limit: limit} when is_integer(limit) and limit > 0 -> limit
      _ -> nil
    end
  end

  defp manifest_context_limit(_provider, _model), do: nil

  def clear_remembered_limits do
    :persistent_term.erase(@limits_key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  def remember_context_limits(models) when is_list(models), do: remember_model_limits(models)

  defp remember_limits(models) do
    limits =
      Enum.reduce(models, %{}, fn model, acc ->
        if is_binary(model[:model]) and is_integer(model[:context_limit]) do
          Map.update(acc, model.provider, %{model.model => model.context_limit}, fn inner ->
            Map.put(inner, model.model, model.context_limit)
          end)
        else
          acc
        end
      end)

    :persistent_term.put(@limits_key, limits)
  rescue
    _ -> :ok
  end

  defp remembered_limit(provider, model) when is_binary(provider) and is_binary(model) do
    case :persistent_term.get(@limits_key, %{}) do
      %{^provider => %{^model => limit}} -> limit
      _ -> nil
    end
  end

  defp remembered_limit(_, _), do: nil

  # llama.cpp publishes the effective runtime window in /v1/models metadata.
  # Resolve it on a cold daemon and retain it only in memory: auth.json is user
  # configuration, not a cache of server-owned capabilities.
  defp schedule_local_context_refresh(provider, model) do
    key = {__MODULE__, :context_refresh, provider, model}

    if :persistent_term.get(key, false) == false do
      :persistent_term.put(key, true)

      Task.start(fn ->
        case Brood.Server.Local.list_models(provider, receive_timeout: 5_000) do
          {:ok, %{models: models}} -> remember_model_limits(models)
          _ -> :ok
        end

        :persistent_term.erase(key)
      end)
    end

    nil
  end

  defp remember_model_limits(models) do
    current = :persistent_term.get(@limits_key, %{})

    merged =
      Enum.reduce(models, current, fn entry, acc ->
        if is_binary(entry[:provider]) and is_binary(entry[:model]) and
             is_integer(entry[:context_limit]) do
          Map.update(acc, entry.provider, %{entry.model => entry.context_limit}, fn limits ->
            Map.put(limits, entry.model, entry.context_limit)
          end)
        else
          acc
        end
      end)

    :persistent_term.put(@limits_key, merged)
    :ok
  rescue
    _ -> :ok
  end
end
