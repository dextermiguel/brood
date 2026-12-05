defmodule Brood.Server.Tinfoil do
  @moduledoc """
  Direct adapter for Tinfoil confidential AI inference over a verified secure
  enclave proxy (`Brood.Server.Tinfoil.Proxy`).

  All requests flow through the local `brood __tinfoil_proxy` process, which
  verifies the enclave's hardware attestation (AMD SEV-SNP / Intel TDX) and
  Sigstore supply-chain provenance before pinning the upstream TLS connection
  (or sealing request/response bodies with EHBP). If enclave verification fails,
  this adapter fails closed and never falls back to unverified direct HTTPS.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.{ChatCompletions, Failure, HTTP}
  alias Brood.Server.Tinfoil.Proxy

  @default_model "kimi-k3-1-pro"
  @default_context_limit 131_072
  @models_timeout_ms 10_000

  @known_models %{
    "kimi-k3-1-pro" => %{
      display_name: "Kimi K3.1 Pro",
      hint: "Kimi K3.1 Pro · Tinfoil verified enclave",
      context_limit: 1_000_000
    },
    "glm-5-3" => %{
      display_name: "GLM-5.3",
      hint: "GLM-5.3 · Tinfoil verified enclave",
      context_limit: 1_000_000
    },
    "deepseek-v4-1-flash" => %{
      display_name: "DeepSeek V4.1 Flash",
      hint: "DeepSeek V4.1 Flash · Tinfoil verified enclave",
      context_limit: 1_000_000
    },
    "inkling-2-small" => %{
      display_name: "Inkling 2 Small",
      hint: "Inkling 2 Small · Tinfoil verified enclave",
      context_limit: 524_288
    },
    "gpt-oss-120b" => %{
      display_name: "GPT-OSS 120B",
      hint: "GPT-OSS 120B · Tinfoil verified enclave",
      context_limit: 131_072
    },
    "gemma4-31b" => %{
      display_name: "Gemma 4 31B",
      hint: "Gemma 4 31B · Tinfoil verified enclave",
      context_limit: 131_072
    },
    "llama3-3-70b" => %{
      display_name: "Llama 3.3 70B",
      hint: "Llama 3.3 70B · Tinfoil verified enclave",
      context_limit: 131_072
    }
  }

  @doc false
  def list_models(opts \\ []) do
    with {:ok, credential} <- credential_result(),
         {:ok, base_url} <- proxy_base_url(opts) do
      headers = [
        {"authorization", "Bearer #{credential.key}"},
        {"user-agent", "brood/0.1"}
      ]

      models_url = "#{base_url}/v1/models"

      models =
        case fetch_models(models_url, headers, opts) do
          {:ok, %{"data" => data}} when is_list(data) ->
            parsed =
              data
              |> Enum.filter(&is_map/1)
              |> Enum.filter(&tinfoil_chat_model?(&1["id"]))
              |> Enum.map(&normalize_model_entry/1)
              |> Enum.uniq_by(& &1.model)
              |> Enum.sort_by(& &1.model)

            if parsed == [], do: fallback_models(), else: parsed

          _ ->
            fallback_models()
        end

      {:ok, %{models: models, source: credential.source}}
    end
  end

  def complete(messages, repl),
    do: complete(messages, repl, fn _delta -> :ok end, fn _event -> :ok end)

  def complete(messages, repl, on_delta),
    do: complete(messages, repl, on_delta, fn _event -> :ok end)

  def complete(messages, repl, on_delta, on_tool),
    do: complete(messages, repl, on_delta, on_tool, fn -> [] end)

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    with {:ok, credential} <- credential_for_completion(),
         {:ok, base_url} <- proxy_base_url_for_completion(opts) do
      ChatCompletions.complete(
        config(base_url, credential, opts),
        messages,
        repl,
        on_delta,
        on_tool,
        on_inbox,
        opts
      )
    end
  end

  @doc false
  def map_reasoning_effort(model, effort) when is_binary(effort) do
    normalized = effort |> String.trim() |> String.downcase()

    cond do
      normalized == "" ->
        nil

      model == "glm-5-3" ->
        case normalized do
          "none" -> "low"
          "minimal" -> "low"
          "low" -> "low"
          "medium" -> "high"
          "high" -> "high"
          "xhigh" -> "max"
          "max" -> "max"
          other -> other
        end

      model == "deepseek-v4-1-flash" ->
        case normalized do
          "none" -> "low"
          "minimal" -> "low"
          "medium" -> "high"
          other -> other
        end

      true ->
        case normalized do
          "xhigh" -> "max"
          other -> other
        end
    end
  end

  def map_reasoning_effort(_model, _effort), do: nil

  defp config(base_url, credential, opts) do
    model = Keyword.get(opts, :model, @default_model)

    %{
      name: "Tinfoil",
      provider_id: "tinfoil",
      endpoint: "#{base_url}/v1/chat/completions",
      default_model: @default_model,
      context_limit: model_context_limit(model),
      credential: fn -> {:ok, credential} end,
      include_tool_stream: false,
      include_thinking: false,
      include_prompt_cache_key: false,
      reasoning_effort: fn opts ->
        model = Keyword.get(opts, :model, @default_model)
        map_reasoning_effort(model, Keyword.get(opts, :effort))
      end,
      headers: fn cred ->
        [
          {"authorization", "Bearer #{cred.key}"},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: fn _opts -> %{} end
    }
  end

  defp credential_result do
    case credential() do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, {:credentials, reason}}
    end
  end

  defp credential_for_completion do
    case credential() do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, Failure.credential("tinfoil", reason)}
    end
  end

  defp proxy_base_url(opts) do
    case resolve_proxy(opts) do
      {:ok, %{base_url: url}} when is_binary(url) and url != "" ->
        {:ok, String.trim_trailing(url, "/")}

      {:ok, url} when is_binary(url) and url != "" ->
        {:ok, String.trim_trailing(url, "/")}

      {:error, reason} ->
        {:error, {:proxy, reason}}
    end
  end

  defp proxy_base_url_for_completion(opts) do
    case proxy_base_url(opts) do
      {:ok, url} ->
        {:ok, url}

      {:error, {:proxy, reason}} ->
        {:error, "Tinfoil enclave verification failed: #{format_reason(reason)}"}
    end
  end

  defp resolve_proxy(opts) do
    cond do
      is_binary(opts[:proxy_base_url]) and opts[:proxy_base_url] != "" ->
        {:ok, opts[:proxy_base_url]}

      is_function(opts[:ensure_proxy], 0) ->
        opts[:ensure_proxy].()

      is_function(opts[:ensure_proxy], 1) ->
        opts[:ensure_proxy].(opts)

      true ->
        proxy_opts = Keyword.get(opts, :proxy_opts, [])
        Proxy.ensure_started(proxy_opts)
    end
  end

  defp fetch_models(models_url, headers, opts) do
    http_opts = Keyword.put_new(opts, :receive_timeout, @models_timeout_ms)

    case Keyword.get(opts, :http_get) do
      fun when is_function(fun, 3) ->
        normalize_fetch_result(fun.(models_url, headers, http_opts))

      fun when is_function(fun, 2) ->
        normalize_fetch_result(fun.(models_url, headers))

      fun when is_function(fun, 1) ->
        normalize_fetch_result(fun.(models_url))

      _ ->
        request_opts =
          case Keyword.get(opts, :transport) do
            fun when is_function(fun, 1) -> Keyword.put(http_opts, :request, fun)
            _ -> http_opts
          end

        HTTP.get_json(models_url, headers, request_opts)
    end
  end

  defp normalize_fetch_result({:ok, %{status: status, body: body}}) when status in 200..299 do
    decode_json_body(body)
  end

  defp normalize_fetch_result({:ok, %{status: status}}), do: {:error, "HTTP #{status}"}
  defp normalize_fetch_result({:ok, body}) when is_map(body), do: {:ok, body}
  defp normalize_fetch_result({:ok, body}) when is_binary(body), do: decode_json_body(body)
  defp normalize_fetch_result({:error, _} = err), do: err
  defp normalize_fetch_result(other), do: {:error, other}

  defp decode_json_body(body) when is_map(body), do: {:ok, body}

  defp decode_json_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, :invalid_json}
    end
  end

  defp decode_json_body(_), do: {:error, :invalid_body}

  defp tinfoil_chat_model?(id) when is_binary(id) do
    trimmed = String.trim(id)
    down = String.downcase(trimmed)

    trimmed != "" and
      not Enum.any?(
        [
          "embed",
          "whisper",
          "tts",
          "audio",
          "asr",
          "rerank",
          "image",
          "video",
          "moderation",
          "kokoro",
          "flux",
          "transcribe",
          "voxtral",
          "realtime",
          "doc-upload",
          "pii-filter",
          "websearch",
          "safeguard"
        ],
        &String.contains?(down, &1)
      )
  end

  defp tinfoil_chat_model?(_), do: false

  defp normalize_model_entry(entry) do
    id = String.trim(entry["id"])
    known = Map.get(@known_models, id, %{})

    display_name =
      case entry["display_name"] || entry["name"] || known[:display_name] do
        name when is_binary(name) and name != "" -> name
        _ -> id
      end

    context_limit =
      case entry["context_length"] || entry["context_limit"] || entry["max_context_length"] ||
             known[:context_limit] do
        limit when is_integer(limit) and limit > 0 -> limit
        _ -> @default_context_limit
      end

    %{
      provider: "tinfoil",
      model: id,
      display_name: display_name,
      hint: known[:hint] || "#{display_name} · Tinfoil verified enclave",
      context_limit: context_limit
    }
  end

  defp fallback_models do
    [
      %{
        provider: "tinfoil",
        model: "kimi-k3-1-pro",
        display_name: "Kimi K3.1 Pro",
        hint: "Kimi K3.1 Pro · Tinfoil verified enclave",
        context_limit: 1_000_000
      },
      %{
        provider: "tinfoil",
        model: "glm-5-3",
        display_name: "GLM-5.3",
        hint: "GLM-5.3 · Tinfoil verified enclave",
        context_limit: 1_000_000
      },
      %{
        provider: "tinfoil",
        model: "deepseek-v4-1-flash",
        display_name: "DeepSeek V4.1 Flash",
        hint: "DeepSeek V4.1 Flash · Tinfoil verified enclave",
        context_limit: 1_000_000
      },
      %{
        provider: "tinfoil",
        model: "gpt-oss-120b",
        display_name: "GPT-OSS 120B",
        hint: "GPT-OSS 120B · Tinfoil verified enclave",
        context_limit: 131_072
      }
    ]
  end

  defp model_context_limit(model) when is_binary(model) do
    case Map.get(@known_models, model) do
      %{context_limit: limit} when is_integer(limit) -> limit
      _ -> @default_context_limit
    end
  end

  defp model_context_limit(_), do: @default_context_limit

  defp format_reason(reason) when is_binary(reason), do: reason

  defp format_reason(reason), do: inspect(reason)

  defp credential, do: Credentials.resolve("tinfoil")
end
