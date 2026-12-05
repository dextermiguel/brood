defmodule Brood.Server.Meta do
  @moduledoc """
  Minimal direct adapter for the Meta Model API Responses endpoint.

  Credentials are resolved from the Brood Agent credential store or META_API_KEY.
  The shared Responses engine drives the request/tool loop; this module only
  contributes Meta's wire identity and model catalog.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Responses

  @endpoint "https://api.meta.ai/v1/responses"
  @model "muse-spark-1.3"
  @default_context_limit 1_048_576

  @models_url "https://api.meta.ai/v1/models"

  @catalog [
    %{
      provider: "meta",
      model: "muse-spark-1.3",
      display_name: "Muse Spark 1.3",
      hint: "Meta Muse Spark 1.3 · Meta API",
      context_limit: 1_048_576
    },
    %{
      provider: "meta",
      model: "muse-spark-1.3-contributor",
      display_name: "Muse Spark 1.3 Contributor",
      hint: "Meta Muse Spark 1.3 Contributor · Meta API",
      context_limit: 1_048_576
    },
    %{
      provider: "meta",
      model: "muse-spark-1.2",
      display_name: "Muse Spark 1.2",
      hint: "Meta Muse Spark 1.2 · Meta API",
      context_limit: 1_048_576
    },
    %{
      provider: "meta",
      model: "muse-spark-1.2-contributor",
      display_name: "Muse Spark 1.2 Contributor",
      hint: "Meta Muse Spark 1.2 Contributor · Meta API",
      context_limit: 1_048_576
    }
  ]

  @doc false
  def list_models(opts \\ []) do
    with {:ok, credential} <- credential_result() do
      headers = [
        {"authorization", "Bearer #{credential.key}"},
        {"user-agent", "brood/0.1"}
      ]

      case Brood.Server.Provider.HTTP.get_json(@models_url, headers, opts) do
        {:ok, body} ->
          api_models =
            body
            |> Map.get("data", [])
            |> Enum.map(fn entry ->
              id = entry["id"]

              %{
                provider: "meta",
                model: id,
                hint: "#{id} · Meta API",
                context_limit:
                  entry["context_length"] || entry["max_context_length"] || @default_context_limit
              }
            end)
            |> Enum.filter(&(is_binary(&1.model) and String.contains?(&1.model, "muse")))
            |> Enum.sort_by(& &1.model)

          models =
            if api_models == [] do
              @catalog
            else
              api_models
            end

          {:ok, %{models: models, source: credential.source}}

        {:error, _reason} ->
          {:ok, %{models: @catalog, source: credential.source}}
      end
    end
  end

  def context_limit(model) when is_binary(model) do
    case Enum.find(@catalog, &(&1.model == model)) do
      %{context_limit: limit} -> limit
      nil -> @default_context_limit
    end
  end

  def context_limit(_), do: @default_context_limit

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
      name: "Meta",
      provider_id: "meta",
      endpoint: @endpoint,
      default_model: @model,
      credential: &credential/0,
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key}"},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: fn _opts -> %{} end
    }
  end

  defp credential, do: Credentials.resolve("meta")
end
