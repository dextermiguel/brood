defmodule Brood.Server.ZAI do
  @moduledoc """
  Native Z.ai pay-as-you-go adapter for the OpenAI-compatible Chat
  Completions API.

  This intentionally uses the general API endpoint rather than a Coding Plan
  endpoint. Z.ai does not document a model-list endpoint for this contract, so
  the catalog is seeded after credential resolution.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.ChatCompletions
  alias Brood.Server.Provider.HTTP

  @endpoint "https://api.z.ai/api/paas/v4/chat/completions"
  @models_url "https://api.z.ai/api/paas/v4/models"
  @model "glm-5.2"
  @context_limit 1_000_000
  @models_timeout_ms 5_000

  @doc false
  def list_models(opts \\ []) do
    with {:ok, credential} <- credential_result() do
      headers = [
        {"authorization", "Bearer #{credential.key}"},
        {"user-agent", "brood/0.1"}
      ]

      models =
        case fetch_models(headers, opts) do
          {:ok, %{"data" => data}} when is_list(data) ->
            parsed =
              data
              |> Enum.filter(&is_map/1)
              |> Enum.filter(&zai_chat_model?(&1["id"]))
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

  defp fetch_models(headers, opts) do
    http_opts = Keyword.put_new(opts, :receive_timeout, @models_timeout_ms)

    case Keyword.get(opts, :http_get) do
      fun when is_function(fun, 3) ->
        normalize_fetch_result(fun.(@models_url, headers, http_opts))

      fun when is_function(fun, 2) ->
        normalize_fetch_result(fun.(@models_url, headers))

      fun when is_function(fun, 1) ->
        normalize_fetch_result(fun.(@models_url))

      _ ->
        request_opts =
          case Keyword.get(opts, :transport) do
            fun when is_function(fun, 1) -> Keyword.put(http_opts, :request, fun)
            _ -> http_opts
          end

        HTTP.get_json(@models_url, headers, request_opts)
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

  defp zai_chat_model?(id) when is_binary(id) do
    trimmed = String.trim(id)
    down = String.downcase(trimmed)

    trimmed != "" and
      not Enum.any?(
        [
          "embed",
          "cogview",
          "cogvideo",
          "image",
          "video",
          "audio",
          "tts",
          "asr",
          "whisper",
          "rerank"
        ],
        &String.contains?(down, &1)
      )
  end

  defp zai_chat_model?(_), do: false

  defp normalize_model_entry(entry) do
    id = String.trim(entry["id"])

    display_name =
      case entry["display_name"] || entry["name"] do
        name when is_binary(name) and name != "" -> name
        _ -> Regex.replace(~r/^glm/i, id, "GLM")
      end

    context_limit =
      case entry["context_length"] || entry["context_limit"] || entry["max_context_length"] do
        limit when is_integer(limit) and limit > 0 -> limit
        _ when id == @model -> @context_limit
        _ -> nil
      end

    %{
      provider: "zai",
      model: id,
      display_name: display_name,
      hint: "Z.ai general API",
      context_limit: context_limit
    }
  end

  defp fallback_models do
    [
      %{
        provider: "zai",
        model: @model,
        display_name: "GLM-5.2",
        hint: "Z.ai general API",
        context_limit: @context_limit
      }
    ]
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
    ChatCompletions.complete(config(), messages, repl, on_delta, on_tool, on_inbox, opts)
  end

  defp config do
    %{
      name: "Z.ai",
      provider_id: "zai",
      endpoint: @endpoint,
      default_model: @model,
      context_limit: @context_limit,
      include_stream_options: false,
      credential: &credential/0,
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key}"},
          {"user-agent", "brood/0.1"}
        ]
      end
    }
  end

  defp credential_result do
    case credential() do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, {:credentials, reason}}
    end
  end

  defp credential, do: Credentials.resolve("zai")
end
