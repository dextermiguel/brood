defmodule Brood.Server.OpenRouter do
  @moduledoc """
  Minimal direct adapter for the OpenRouter Responses endpoint.

  Credentials are resolved from the Brood Agent credential store or OPENROUTER_API_KEY.
  The shared Responses engine drives the request/tool loop; this module only
  contributes OpenRouter's wire identity and model catalog.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Responses

  @endpoint "https://openrouter.ai/api/v1/responses"
  @model "openai/gpt-5.2"

  @models_url "https://openrouter.ai/api/v1/models"
  @app_referer "https://broodagent.com"
  @app_title "Brood Agent"
  @app_categories "cli-agent,programming-app"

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
            |> Enum.filter(&openrouter_tool_model?/1)
            |> Enum.map(fn entry ->
              %{
                provider: "openrouter",
                model: entry["id"],
                display_name: entry["name"],
                hint: entry["name"] || "OpenRouter API",
                context_limit: entry["context_length"] || 128_000
              }
            end)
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

  # Brood Agent needs function calling on every turn, so skip models that cannot
  # accept tools even if they are otherwise text-capable.
  defp openrouter_tool_model?(entry) when is_map(entry) do
    params = entry["supported_parameters"] || []
    arch = entry["architecture"] || %{}
    outputs = arch["output_modalities"] || []
    modality = to_string(arch["modality"] || "")

    tools? = "tools" in params or "tool_choice" in params
    text? = "text" in outputs or String.contains?(modality, "text")
    tools? and text? and is_binary(entry["id"])
  end

  defp openrouter_tool_model?(_), do: false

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
      name: "OpenRouter",
      provider_id: "openrouter",
      endpoint: @endpoint,
      default_model: @model,
      credential: &credential/0,
      cache_header: "x-session-id",
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key}"},
          {"user-agent", "brood/0.1"},
          {"http-referer", @app_referer},
          {"x-openrouter-title", @app_title},
          {"x-openrouter-categories", @app_categories}
        ]
      end,
      # Route to the fastest available provider for the model: provider.sort
      # disables load balancing and tries endpoints in throughput order, so
      # requests land on the highest-throughput option. (Docs: OpenRouter
      # "Provider Routing" — sort accepts "price" | "throughput" | "latency".)
      # When Fast Mode is enabled, request OpenRouter's priority service tier.
      payload_extras: fn opts ->
        payload = %{"provider" => %{"sort" => "throughput"}}

        if Keyword.get(opts, :fast_mode, false) or Keyword.get(opts, :service_tier) == "priority" do
          Map.put(payload, "service_tier", "priority")
        else
          payload
        end
      end
    }
  end

  defp credential, do: Credentials.resolve("openrouter")
end
