defmodule Brood.Server.OpenAI do
  @moduledoc """
  Minimal direct adapter for the OpenAI Responses endpoint.

  Credentials are resolved from the Brood Agent credential store or OPENAI_API_KEY.
  The shared Responses engine drives the request/tool loop; this module only
  contributes OpenAI's wire identity and model catalog.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Responses

  @endpoint "https://api.openai.com/v1/responses"
  @model "gpt-5.2"

  @models_url "https://api.openai.com/v1/models"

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
            |> Enum.map(& &1["id"])
            |> Enum.filter(&openai_chat_model?/1)
            |> Enum.sort()
            |> Enum.map(fn id ->
              %{
                provider: "openai",
                model: id,
                context_limit: openai_context_limit(id),
                hint: "OpenAI API"
              }
            end)

          {:ok, %{models: models, source: credential.source}}

        {:error, reason} ->
          {:error, {:fetch, reason}}
      end
    end
  end

  defp credential_result do
    case credential() do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, {:credentials, reason}}
    end
  end

  defp openai_chat_model?(id) when is_binary(id) do
    down = String.downcase(id)

    cond do
      String.contains?(down, "embed") -> false
      String.contains?(down, "whisper") -> false
      String.contains?(down, "tts") -> false
      String.contains?(down, "dall-e") -> false
      String.contains?(down, "moderation") -> false
      String.contains?(down, "realtime") -> false
      String.contains?(down, "transcribe") -> false
      String.contains?(down, "audio") -> false
      String.contains?(down, "image") -> false
      String.contains?(down, "search") -> false
      String.contains?(down, "instruct") -> false
      String.match?(down, ~r/^(gpt-|o[1-9]|chatgpt-)/) -> true
      true -> false
    end
  end

  defp openai_chat_model?(_), do: false

  defp openai_context_limit(id) do
    down = String.downcase(id)

    cond do
      String.contains?(down, "gpt-4.1") ->
        1_047_576

      String.contains?(down, "gpt-4o") ->
        128_000

      String.contains?(down, "gpt-5") ->
        272_000

      String.contains?(down, "o1") or String.contains?(down, "o3") or String.contains?(down, "o4") ->
        200_000

      true ->
        128_000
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
    Responses.complete(config(), messages, repl, on_delta, on_tool, on_inbox, opts)
  end

  defp config do
    %{
      name: "OpenAI",
      provider_id: "openai",
      endpoint: @endpoint,
      default_model: @model,
      credential: &credential/0,
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key}"},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: fn opts -> Responses.openai_payload(opts, @model) end
    }
  end

  defp credential, do: Credentials.resolve("openai")
end
