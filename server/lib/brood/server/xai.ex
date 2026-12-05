defmodule Brood.Server.XAI do
  @moduledoc """
  Minimal direct adapter for the xAI Responses endpoint.

  Credentials are resolved from the Brood Agent credential store or XAI_API_KEY.
  The shared Responses engine drives the request/tool loop; this module only
  contributes xAI's wire identity and model catalog.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Responses

  @endpoint "https://api.x.ai/v1/responses"
  @model "grok-4.6"

  @models_url "https://api.x.ai/v1/models"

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
            |> Enum.map(fn entry ->
              id = entry["id"]

              %{
                provider: "xai",
                model: id,
                hint: "xAI",
                context_limit: entry["context_length"] || 272_000
              }
            end)
            |> Enum.filter(&(is_binary(&1.model) and String.starts_with?(&1.model, "grok")))
            |> Enum.sort_by(& &1.model)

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
      name: "xAI",
      provider_id: "xai",
      endpoint: @endpoint,
      default_model: @model,
      credential: &credential/0,
      cache_header: "x-grok-conv-id",
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key}"},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: fn opts -> %{service_tier: Responses.service_tier(opts, @model)} end
    }
  end

  defp credential, do: Credentials.resolve("xai")
end
