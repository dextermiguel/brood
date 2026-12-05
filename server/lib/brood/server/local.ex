defmodule Brood.Server.Local do
  @moduledoc """
  Shared adapter for local OpenAI-compatible servers (Ollama, llama.cpp).

  They need no API key — only a host the daemon can reach. Login stores
  that host after a live probe so a Docker daemon cannot silently aim at
  its own loopback.
  """

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.Responses

  @providers %{
    "ollama" => %{
      name: "Ollama",
      provider_id: "ollama",
      default_host: "http://127.0.0.1:11434",
      default_model: "llama3.2",
      models_path: "/api/tags",
      catalog: :ollama_tags
    },
    "llamacpp" => %{
      name: "llama.cpp",
      provider_id: "llamacpp",
      default_host: "http://127.0.0.1:8080",
      default_model: "local",
      models_path: "/v1/models",
      catalog: :openai_models
    }
  }

  def known?(id), do: Map.has_key?(@providers, id)

  def spec(id) when is_binary(id), do: Map.get(@providers, id)

  def list_models(provider, opts \\ []) do
    with {:ok, spec} <- fetch_spec(provider),
         {:ok, credential} <- credential_result(provider) do
      case fetch_models(spec, credential.host, opts) do
        {:ok, models} ->
          {:ok, %{models: models, source: credential.source}}

        {:error, reason} ->
          {:error, {:fetch, reason}}
      end
    end
  end

  def configure(provider, host, opts \\ []) do
    with {:ok, spec} <- fetch_spec(provider),
         {:ok, host} <- Credentials.normalize_local_host(host, spec.default_host) do
      case fetch_models(spec, host, opts) do
        {:ok, []} ->
          {:error, "#{spec.name} at #{host} has no models loaded"}

        {:ok, [%{model: default} | _] = models} ->
          :ok = Brood.Server.Provider.Router.remember_context_limits(models)

          case Credentials.put_local_host(provider, host, %{default_model: default}) do
            :ok ->
              {:ok,
               %{
                 provider: provider,
                 host: host,
                 models: models,
                 default_model: default
               }}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, format_configure_error(spec, host, reason)}
      end
    end
  end

  def complete(provider, messages, repl),
    do: complete(provider, messages, repl, fn _delta -> :ok end, fn _event -> :ok end)

  def complete(provider, messages, repl, on_delta),
    do: complete(provider, messages, repl, on_delta, fn _event -> :ok end)

  def complete(provider, messages, repl, on_delta, on_tool),
    do: complete(provider, messages, repl, on_delta, on_tool, fn -> [] end)

  def complete(provider, messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    Responses.complete(config(provider), messages, repl, on_delta, on_tool, on_inbox, opts)
  end

  def default_selection(provider) do
    case Credentials.resolve(provider) do
      {:ok, %{default_model: model}} when is_binary(model) and model != "" ->
        %{provider: provider, model: model}

      _ ->
        nil
    end
  end

  defp config(provider) do
    spec = spec(provider) || spec("ollama")

    {host, model} =
      case Credentials.resolve(provider) do
        {:ok, %{host: host} = cred} ->
          {host, cred[:default_model] || spec.default_model}

        {:error, _} ->
          {spec.default_host, spec.default_model}
      end

    %{
      name: spec.name,
      provider_id: spec.provider_id,
      endpoint: host <> "/v1/responses",
      default_model: model,
      # First-token wait, not a total budget. Flash-Next prefills thousands of
      # Brood system-prompt tokens on CPU-offloaded experts with no SSE until
      # the first token; 180s is not enough and retrying the timeout is worse.
      receive_timeout: 2_700_000,
      retry_timeout: false,
      credential: fn -> Credentials.resolve(provider) end,
      headers: fn credential ->
        [
          {"authorization", "Bearer #{credential.key || provider}"},
          {"user-agent", "brood/0.1"}
        ]
      end,
      payload_extras: &thinking_payload/1,
      payload_drop: [:include]
    }
  end

  defp fetch_models(spec, host, opts) do
    url = host <> spec.models_path
    headers = [{"user-agent", "brood/0.1"}]

    case Brood.Server.Provider.HTTP.get_json(url, headers, opts) do
      {:ok, body} -> {:ok, parse_models(spec, body)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_models(%{catalog: :ollama_tags, provider_id: provider}, body) do
    body
    |> Map.get("models", [])
    |> Enum.map(fn entry ->
      name = entry["name"] || entry["model"]

      if is_binary(name) and name != "" do
        %{
          provider: provider,
          model: name,
          hint: "#{name} · local Ollama",
          context_limit: entry["context_length"]
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.model)
  end

  defp parse_models(%{catalog: :openai_models, provider_id: provider, name: name}, body) do
    body
    |> Map.get("data", [])
    |> Enum.map(fn entry ->
      id = entry["id"] || entry["name"]

      if is_binary(id) and id != "" do
        %{
          provider: provider,
          model: id,
          hint: "#{short_name(id)} · #{name}",
          context_limit: openai_context_limit(entry)
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.model)
  end

  defp openai_context_limit(entry) when is_map(entry) do
    meta = entry["meta"] || entry["metadata"] || %{}

    cond do
      is_integer(entry["context_length"]) -> entry["context_length"]
      is_integer(meta["n_ctx"]) -> meta["n_ctx"]
      is_integer(meta["n_ctx_train"]) -> meta["n_ctx_train"]
      true -> nil
    end
  end

  defp short_name(id) when is_binary(id), do: id |> String.split("/") |> List.last()

  defp fetch_spec(provider) do
    case spec(provider) do
      nil -> {:error, "unknown local provider: #{provider}"}
      spec -> {:ok, spec}
    end
  end

  defp credential_result(provider) do
    case Credentials.resolve(provider) do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, {:credentials, reason}}
    end
  end

  defp format_configure_error(spec, host, reason) when is_binary(reason) do
    hint =
      " If the Brood Agent daemon is in Docker, localhost is the container — " <>
        "use http://host.docker.internal:<port> for a server on the host, " <>
        "or the LAN/container address the daemon can actually reach."

    "could not reach #{spec.name} at #{host}: #{reason}.#{hint}"
  end

  defp format_configure_error(spec, host, reason),
    do: format_configure_error(spec, host, inspect(reason))

  # Brood Agent /effort is an OpenAI-style label. llama.cpp / Ollama Qwen hybrids
  # ignore `reasoning.effort` and think until the template closes unless a
  # token budget (or enable_thinking: false) is on the request.
  def thinking_payload(opts) when is_list(opts) do
    effort = effort_name(Keyword.get(opts, :effort, "medium"))
    budget = thinking_budget(effort)

    %{
      reasoning: %{
        effort: effort,
        summary: "auto",
        budget: budget
      },
      chat_template_kwargs: %{
        enable_thinking: budget != 0
      }
    }
  end

  def thinking_budget(effort) do
    case effort_name(effort) do
      "low" -> 256
      "medium" -> 1024
      "high" -> 2048
      "xhigh" -> 4096
      _ -> 1024
    end
  end

  defp effort_name(effort) when effort in ["low", "medium", "high", "xhigh", "max"], do: effort
  defp effort_name(_), do: "medium"
end
