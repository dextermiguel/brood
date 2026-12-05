defmodule Brood.Server.Fireworks do
  @moduledoc """
  Minimal direct adapter for the Fireworks AI Responses endpoint.

  Credentials are resolved from the Brood Agent credential store or FIREWORKS_API_KEY.
  The shared Responses engine drives the request/tool loop; this module only
  contributes Fireworks' wire identity and model catalog.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Responses

  @endpoint "https://api.fireworks.ai/inference/v1/responses"
  @model "accounts/fireworks/models/kimi-k2-instruct"

  @models_url "https://api.fireworks.ai/inference/v1/models"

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
            |> Enum.filter(&fireworks_tool_model?/1)
            |> Enum.map(fn entry ->
              id = entry["id"]

              %{
                provider: "fireworks",
                model: id,
                display_name: short_name(id),
                hint: "#{short_name(id)} · Fireworks",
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

  # Every Brood Agent turn can call a tool, so a model that cannot accept them is not
  # usable here even though Fireworks will happily serve it text.
  #
  # Fireworks reports capabilities inconsistently across model families: some
  # entries carry `supports_tools`, others only a `supported_parameters` list.
  # Treat either signal as sufficient and keep chat-capable models when neither
  # is present, because excluding a working model is the worse failure — the
  # picker is the only place these ever surface.
  defp fireworks_tool_model?(entry) when is_map(entry) do
    params = entry["supported_parameters"] || []

    cond do
      entry["supports_tools"] == true -> is_binary(entry["id"])
      "tools" in params or "tool_choice" in params -> is_binary(entry["id"])
      entry["supports_chat"] == false -> false
      true -> is_binary(entry["id"])
    end
  end

  defp fireworks_tool_model?(_), do: false

  # Fireworks ids are fully qualified ("accounts/fireworks/models/kimi-k2").
  # The account prefix is identical for every first-party model and would waste
  # the width the picker needs for the name that actually distinguishes them.
  defp short_name(id) when is_binary(id), do: id |> String.split("/") |> List.last()
  defp short_name(id), do: to_string(id)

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
      name: "Fireworks",
      provider_id: "fireworks",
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

  defp credential, do: Credentials.resolve("fireworks")
end
