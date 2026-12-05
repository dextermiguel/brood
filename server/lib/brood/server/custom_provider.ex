defmodule Brood.Server.CustomProvider do
  @moduledoc """
  Runtime dispatcher for user-registered OpenAI/Anthropic-compatible endpoints.

  A custom provider is a stored `"openai"`-type credential entry (host, optional
  key, protocol, models_path, default_model). This module turns that entry into
  the same config map the built-in provider modules build, then hands it to the
  matching shared engine — so registering an endpoint needs no new module and no
  restart. Setup (`configure/3`) probes and stores; it never selects a model.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.{ChatCompletions, Failure, Responses}

  @doc "True when `id` is a registered custom provider (not a built-in)."
  def known?(id) when is_binary(id), do: id in Credentials.registered_providers()
  def known?(_), do: false

  @doc """
  Probe `host`, and on success persist it as a custom provider without
  selecting it as anyone's model. `opts`: `:key`, `:protocol`
  (`:chat_completions` | `:responses`), `:models_path`, `:label`,
  `:default_model`.
  """
  def configure(provider, host, opts \\ [])
      when is_binary(provider) and is_binary(host) and is_list(opts) do
    with :ok <- Credentials.validate_custom_id(provider),
         {:ok, host} <- Credentials.normalize_local_host(host, host) do
      models_path = opt_models_path(opts)
      headers = probe_headers(opts[:key])

      case fetch_models(provider, host, models_path, headers, opts) do
        {:ok, []} ->
          {:error, format_probe_error(provider, host, "no models are loaded")}

        {:ok, [_ | _] = models} ->
          default = opt_default_model(opts, models)
          models = Enum.sort_by(models, & &1.model)
          store_opts = Keyword.put_new(opts, :default_model, default)

          case Credentials.put_custom_provider(provider, host, store_opts) do
            :ok ->
              {:ok, %{provider: provider, host: host, models: models, default_model: default}}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, format_probe_error(provider, host, reason)}
      end
    end
  end

  @doc "Live model catalog for a registered custom provider."
  def list_models(provider, opts \\ []) when is_binary(provider) do
    case Credentials.resolve(provider) do
      {:ok, %{type: :openai, host: host} = cred} ->
        headers = probe_headers(cred[:key])
        path = cred[:models_path] || "/v1/models"

        case fetch_models(provider, host, path, headers, opts) do
          {:ok, models} -> {:ok, %{models: Enum.sort_by(models, & &1.model), source: cred.source}}
          {:error, reason} -> {:error, {:fetch, reason}}
        end

      {:ok, _other} ->
        {:error, {:credentials, "#{provider} is not a custom provider"}}

      {:error, reason} ->
        {:error, {:credentials, reason}}
    end
  end

  @doc "Default model selection for a registered provider, or nil when unset."
  def default_selection(provider) when is_binary(provider) do
    case Credentials.resolve(provider) do
      {:ok, %{type: :openai, default_model: model}} when is_binary(model) and model != "" ->
        %{provider: provider, model: model}

      _ ->
        nil
    end
  end

  def complete(provider, messages, repl),
    do: complete(provider, messages, repl, fn _ -> :ok end, fn _ -> :ok end)

  def complete(provider, messages, repl, on_delta),
    do: complete(provider, messages, repl, on_delta, fn _ -> :ok end)

  def complete(provider, messages, repl, on_delta, on_tool),
    do: complete(provider, messages, repl, on_delta, on_tool, fn -> [] end)

  def complete(provider, messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_binary(provider) and is_list(messages) and (is_pid(repl) or is_nil(repl)) and
             is_function(on_delta, 1) and is_function(on_tool, 1) and
             is_function(on_inbox, 0) do
    case Credentials.resolve(provider) do
      {:ok, %{type: :openai} = cred} ->
        config = config(provider, cred)

        case cred.protocol do
          :responses ->
            Responses.complete(config, messages, repl, on_delta, on_tool, on_inbox, opts)

          _ ->
            ChatCompletions.complete(config, messages, repl, on_delta, on_tool, on_inbox, opts)
        end

      {:ok, _other} ->
        {:error, {:credentials, "#{provider} is not a custom provider"}}

      {:error, reason} ->
        {:error, Failure.credential(provider, reason)}
    end
  end

  defp config(provider, cred) do
    %{
      name: cred[:label] || provider,
      provider_id: provider,
      endpoint: endpoint(cred),
      default_model: cred[:default_model] || "local",
      context_limit: nil,
      credential: fn -> Credentials.resolve(provider) end,
      headers: fn c ->
        probe_headers(c[:key])
      end
    }
  end

  defp endpoint(%{host: host, protocol: :responses}), do: host <> "/v1/responses"
  defp endpoint(%{host: host}), do: host <> "/v1/chat/completions"

  defp fetch_models(provider, host, path, headers, opts) do
    url = host <> path

    case Brood.Server.Provider.HTTP.get_json(url, headers, opts) do
      {:ok, body} -> {:ok, parse_models(provider, body)}
      {:error, reason} -> {:error, reason}
    end
  end

  # OpenAI /v1/models shape: %{"data" => [%{"id" => ...}, ...]}.
  defp parse_models(provider, body) do
    body
    |> Map.get("data", [])
    |> Enum.map(fn entry ->
      id = entry["id"] || entry["name"]

      if is_binary(id) and id != "" do
        %{
          provider: provider,
          model: id,
          hint: "#{short_name(id)} · #{provider}",
          context_limit: context_limit(entry)
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp opt_default_model(opts, models) do
    case opts[:default_model] do
      model when is_binary(model) and model != "" ->
        model

      _ ->
        case models do
          [%{model: default} | _] -> default
          _ -> "local"
        end
    end
  end

  defp context_limit(entry) when is_map(entry) do
    meta = entry["meta"] || entry["metadata"] || %{}

    cond do
      is_integer(entry["context_length"]) -> entry["context_length"]
      is_integer(meta["n_ctx_train"]) -> meta["n_ctx_train"]
      is_integer(meta["n_ctx"]) -> meta["n_ctx"]
      true -> nil
    end
  end

  defp short_name(id) when is_binary(id), do: id |> String.split("/") |> List.last()

  defp opt_models_path(opts) do
    case opts[:models_path] do
      path when is_binary(path) and path != "" -> path
      _ -> "/v1/models"
    end
  end

  defp probe_headers(key) do
    base = [{"user-agent", "brood/0.1"}]

    case key do
      key when is_binary(key) and key != "" -> [{"authorization", "Bearer #{key}"} | base]
      _ -> base
    end
  end

  defp format_probe_error(provider, host, reason) do
    reason = if is_binary(reason), do: reason, else: inspect(reason)

    "could not reach #{provider} at #{host}: #{reason}. If the Brood Agent daemon is " <>
      "in Docker, localhost is the container — use http://host.docker.internal:<port> " <>
      "or the LAN/container address the daemon can actually reach."
  end
end
