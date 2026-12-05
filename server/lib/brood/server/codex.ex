defmodule Brood.Server.Codex do
  @moduledoc """
  Minimal direct adapter for the ChatGPT Codex Responses endpoint.

  Credentials are read from the local Codex login file. OpenRouter is not used.
  The shared Responses engine drives the request/tool loop; this module only
  contributes Codex's wire identity and model catalog.
  """

  alias Brood.Server.Provider.Responses

  @endpoint "https://chatgpt.com/backend-api/codex/responses"
  @models_endpoint "https://chatgpt.com/backend-api/codex/models"
  @model_client_version "0.153.0"
  @model "gpt-5.6-luna"

  @doc false
  def list_models(opts \\ []), do: list_models(opts, 1)

  defp list_models(opts, attempt) do
    with {:ok, credential} <- credential() do
      headers = [
        {"authorization", "Bearer #{credential.access_token}"},
        {"chatgpt-account-id", credential.account_id},
        {"accept", "application/json"},
        {"user-agent", "codex_cli_rs/#{@model_client_version}"}
      ]

      url = @models_endpoint <> "?" <> URI.encode_query(%{client_version: @model_client_version})

      case Brood.Server.Provider.HTTP.get_json(url, headers, opts) do
        {:ok, body} ->
          {:ok, %{models: decode_model_catalog(body), source: :codex_login}}

        {:error, "HTTP 401:" <> _reason} when attempt == 1 ->
          with :ok <- Brood.Server.CodexCredentials.refresh_after_unauthorized(credential) do
            list_models(opts, attempt + 1)
          end

        {:error, reason} ->
          {:error, {:fetch, reason}}
      end
    else
      {:error, reason} -> {:error, {:credentials, reason}}
    end
  end

  # The ChatGPT-backed Codex endpoint is authoritative: do not hard-code its
  # catalog, because subscription entitlements and model availability vary.
  defp decode_model_catalog(%{"models" => models}) when is_list(models) do
    models
    |> Enum.filter(&(model_field(&1, "visibility") == "list"))
    |> Enum.map(fn entry ->
      model = model_field(entry, "slug")
      display_name = model_field(entry, "display_name")
      description = model_field(entry, "description")

      context_limit =
        model_field(entry, "max_context_window") || model_field(entry, "context_window")

      base = %{
        provider: "codex",
        model: model,
        display_name: display_name,
        hint: display_name || description || "ChatGPT subscription",
        context_limit:
          if(is_integer(context_limit) and context_limit > 0, do: context_limit, else: 272_000)
      }

      base
      |> maybe_put_codex_efforts(entry)
      |> maybe_put_codex_default_effort(entry)
    end)
    |> Enum.filter(&(is_binary(&1.model) and &1.model != ""))
    |> Enum.sort_by(& &1.model)
  end

  defp decode_model_catalog(_body), do: []

  defp model_field(entry, "visibility") when is_map(entry),
    do: Map.get(entry, "visibility") || Map.get(entry, :visibility)

  defp model_field(entry, "slug") when is_map(entry),
    do: Map.get(entry, "slug") || Map.get(entry, :slug)

  defp model_field(entry, "display_name") when is_map(entry),
    do: Map.get(entry, "display_name") || Map.get(entry, :display_name)

  defp model_field(entry, "description") when is_map(entry),
    do: Map.get(entry, "description") || Map.get(entry, :description)

  defp model_field(entry, "max_context_window") when is_map(entry),
    do: Map.get(entry, "max_context_window") || Map.get(entry, :max_context_window)

  defp model_field(entry, "context_window") when is_map(entry),
    do: Map.get(entry, "context_window") || Map.get(entry, :context_window)

  defp model_field(_entry, _field), do: nil

  defp maybe_put_codex_efforts(base, entry) do
    raw =
      Map.get(entry, "supported_reasoning_levels") || Map.get(entry, :supported_reasoning_levels)

    case raw do
      levels when is_list(levels) ->
        efforts =
          levels
          |> Enum.map(fn
            %{"effort" => e} when is_binary(e) -> e
            %{effort: e} when is_binary(e) -> e
            e when is_binary(e) -> e
            _ -> nil
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        Map.put(base, :effort_levels, efforts)

      _ ->
        base
    end
  end

  defp maybe_put_codex_default_effort(base, entry) do
    raw = Map.get(entry, "default_reasoning_level") || Map.get(entry, :default_reasoning_level)

    if is_binary(raw) and raw != "" do
      Map.put(base, :default_effort, raw)
    else
      base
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
      name: "Codex",
      provider_id: "codex",
      endpoint: @endpoint,
      default_model: @model,
      credential: &credential/0,
      refresh_credential: &Brood.Server.CodexCredentials.refresh_after_unauthorized/1,
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.access_token}"},
          {"chatgpt-account-id", credential.account_id},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: fn opts -> Responses.openai_payload(opts, @model) end
    }
  end

  # Credential resolution lives in one place so onboarding, `/login`, and doctor
  # all report the same source for every provider.
  defp credential, do: Brood.Server.Credentials.resolve("codex")
end
