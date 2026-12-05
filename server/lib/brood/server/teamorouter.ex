defmodule Brood.Server.TeamoRouter do
  @moduledoc """
  Official TeamoRouter adapter for the OpenAI-compatible Chat Completions API.

  Credentials resolve from the Brood Agent store or TEAMOROUTER_API_KEY. Chat
  Completions is the wire that accepts every TeamoRouter family; `/v1/responses`
  is GPT-only and is not the default here.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.ChatCompletions

  @endpoint "https://api.teamorouter.com/v1/chat/completions"
  @models_url "https://api.teamorouter.com/v1/models"
  @model "gpt-5.6-sol"
  @context_limit 200_000

  @context_limits %{
    "gpt-5.6-sol" => 1_050_000,
    "gpt-5.6-terra" => 1_050_000,
    "gpt-5.6-luna" => 1_050_000,
    "claude-fable-5" => 200_000,
    "claude-opus-5" => 200_000,
    "claude-sonnet-5" => 200_000,
    "kimi-k3" => 1_048_576,
    "deepseek-v4-flash" => 1_048_576,
    "glm-5.2" => 1_000_000,
    "grok-4.6" => 500_000
  }

  @doc false
  def list_models(opts \\ []) do
    with {:ok, credential} <- credential_result() do
      headers = [
        {"authorization", "Bearer #{credential.key}"},
        {"user-agent", "brood/0.1"}
      ]

      case Brood.Server.Provider.HTTP.get_json(@models_url, headers, opts) do
        {:ok, body} ->
          models =
            body
            |> Map.get("data", [])
            |> Enum.map(&catalog_entry/1)
            |> Enum.reject(&is_nil/1)
            |> Enum.sort_by(& &1.model)

          {:ok, %{models: models, source: credential.source}}

        {:error, reason} ->
          {:error, {:fetch, reason}}
      end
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
    ChatCompletions.complete(config(), messages, repl, on_delta, on_tool, on_inbox, opts)
  end

  defp config do
    %{
      name: "TeamoRouter",
      provider_id: "teamorouter",
      endpoint: @endpoint,
      default_model: @model,
      context_limit: @context_limit,
      credential: &credential/0,
      cache_header: "x-session-id",
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key}"},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: fn opts ->
        if Keyword.get(opts, :fast_mode, false) do
          %{"service_tier" => "fast"}
        else
          %{}
        end
      end
    }
  end

  defp catalog_entry(entry) when is_map(entry) do
    id = entry["id"] || entry["name"]

    if chat_model?(id) do
      %{
        provider: "teamorouter",
        model: id,
        display_name: id,
        hint: "#{id} · TeamoRouter",
        context_limit: context_limit(entry, id)
      }
    end
  end

  defp catalog_entry(_), do: nil

  defp chat_model?(id) when is_binary(id) and id != "" do
    down = String.downcase(id)

    not Enum.any?(
      ["image", "embed", "whisper", "tts", "audio", "moderation", "realtime"],
      &String.contains?(down, &1)
    )
  end

  defp chat_model?(_), do: false

  defp context_limit(entry, id) do
    meta = entry["meta"] || entry["metadata"] || %{}

    cond do
      is_integer(entry["context_length"]) -> entry["context_length"]
      is_integer(entry["context_limit"]) -> entry["context_limit"]
      is_integer(meta["n_ctx_train"]) -> meta["n_ctx_train"]
      is_integer(meta["n_ctx"]) -> meta["n_ctx"]
      true -> Map.get(@context_limits, id, @context_limit)
    end
  end

  defp credential_result do
    case credential() do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, {:credentials, reason}}
    end
  end

  defp credential, do: Credentials.resolve("teamorouter")
end
