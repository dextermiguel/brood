defmodule Brood.Server.Google do
  @moduledoc """
  Direct adapter for Google AI Studio (Gemini Developer API).

  Credentials are resolved from the Brood Agent credential store or GEMINI_API_KEY.
  The shared `Brood.Server.Provider.Gemini` engine drives the native
  `streamGenerateContent?alt=sse` request/tool loop; this module supplies the
  Google AI Studio wire identity and model catalog.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Gemini

  @base_url "https://generativelanguage.googleapis.com/v1beta"
  @default_model "gemini-4-hydrogen"

  @doc false
  def list_models(opts \\ []) do
    with {:ok, credential} <- credential_result() do
      headers = [
        {"x-goog-api-key", credential.key},
        {"user-agent", "brood/0.1"}
      ]

      case fetch_models(headers, opts) do
        {:ok, models} -> {:ok, %{models: models, source: credential.source}}
        {:error, reason} -> {:error, {:fetch, reason}}
      end
    end
  end

  defp fetch_models(headers, opts, page_token \\ nil, acc \\ []) do
    query =
      [{"pageSize", "100"}] ++
        if is_binary(page_token) and page_token != "",
          do: [{"pageToken", page_token}],
          else: []

    url = "#{@base_url}/models?" <> URI.encode_query(query)

    case Brood.Server.Provider.HTTP.get_json(url, headers, opts) do
      {:ok, body} ->
        page =
          body
          |> Map.get("models", [])
          |> Enum.filter(fn entry ->
            methods = entry["supportedGenerationMethods"] || []
            "generateContent" in methods
          end)
          |> Enum.map(fn entry ->
            id =
              entry["name"]
              |> to_string()
              |> String.replace_prefix("models/", "")

            %{
              provider: "google",
              model: id,
              display_name: entry["displayName"],
              hint: entry["displayName"] || "Google AI Studio",
              context_limit: entry["inputTokenLimit"] || 1_000_000
            }
          end)
          |> Enum.reject(&(&1.model == ""))

        models = acc ++ page

        case body["nextPageToken"] do
          next when is_binary(next) and next != "" ->
            fetch_models(headers, opts, next, models)

          _ ->
            {:ok, Enum.sort_by(models, & &1.model)}
        end

      {:error, reason} ->
        {:error, reason}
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
    Gemini.complete(config(), messages, repl, on_delta, on_tool, on_inbox, opts)
  end

  defp config do
    %{
      name: "Google AI Studio",
      provider_id: "google",
      default_model: @default_model,
      credential: &credential/0,
      endpoint: fn model, _credential, _opts ->
        "#{@base_url}/models/#{URI.encode(model)}:streamGenerateContent?alt=sse"
      end,
      headers: fn credential ->
        [
          {"x-goog-api-key", credential.key},
          {"user-agent", "brood/0.1"}
        ]
      end
    }
  end

  defp credential, do: Credentials.resolve("google")
end
