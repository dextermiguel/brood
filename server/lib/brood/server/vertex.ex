defmodule Brood.Server.Vertex do
  @moduledoc """
  Direct adapter for Google Vertex AI (Gemini publisher models).

  Credentials are resolved from the Brood Agent credential store or VERTEX_API_KEY.
  Supports Vertex AI Express Mode API keys (`x-goog-api-key`) as well as OAuth
  bearer tokens (`ya29....` with optional `VERTEX_PROJECT` / `VERTEX_LOCATION`
  environment variables).
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Gemini

  @default_model "gemini-2.5-pro"

  @catalog_models [
    %{
      provider: "vertex",
      model: "gemini-2.5-pro",
      hint: "Gemini 2.5 Pro · Vertex AI",
      context_limit: 1_000_000
    },
    %{
      provider: "vertex",
      model: "gemini-2.5-flash",
      hint: "Gemini 2.5 Flash · Vertex AI",
      context_limit: 1_000_000
    },
    %{
      provider: "vertex",
      model: "gemini-4-hydrogen",
      hint: "Gemini 4 Hydrogen · Vertex AI",
      context_limit: 300_000
    },
    %{
      provider: "vertex",
      model: "gemini-4-neon",
      hint: "Gemini 4 Neon · Vertex AI",
      context_limit: 300_000
    }
  ]

  @doc false
  def list_models(_opts \\ []) do
    case credential() do
      {:ok, credential} ->
        {:ok, %{models: @catalog_models, source: credential.source}}

      {:error, reason} ->
        {:error, {:credentials, reason}}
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
    Gemini.complete(config(), messages, repl, on_delta, on_tool, on_inbox, opts)
  end

  defp config do
    %{
      name: "Google Vertex AI",
      provider_id: "vertex",
      default_model: @default_model,
      credential: &credential/0,
      endpoint: &endpoint_url/3,
      headers: &auth_headers/1
    }
  end

  defp endpoint_url(model, _credential, opts) do
    project = Keyword.get(opts, :project) || System.get_env("VERTEX_PROJECT")
    location = Keyword.get(opts, :location) || System.get_env("VERTEX_LOCATION") || "us-central1"
    encoded_model = URI.encode(model)

    if is_binary(project) and project != "" do
      host =
        if location == "global",
          do: "aiplatform.googleapis.com",
          else: "#{location}-aiplatform.googleapis.com"

      "https://#{host}/v1/projects/#{URI.encode(project)}/locations/#{URI.encode(location)}/publishers/google/models/#{encoded_model}:streamGenerateContent?alt=sse"
    else
      "https://aiplatform.googleapis.com/v1/publishers/google/models/#{encoded_model}:streamGenerateContent?alt=sse"
    end
  end

  defp auth_headers(credential) do
    auth_header =
      if String.starts_with?(credential.key, "ya29.") do
        {"authorization", "Bearer #{credential.key}"}
      else
        {"x-goog-api-key", credential.key}
      end

    [auth_header, {"user-agent", "brood/0.1"}]
  end

  defp credential, do: Credentials.resolve("vertex")
end
