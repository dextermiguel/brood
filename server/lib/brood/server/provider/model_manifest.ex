defmodule Brood.Server.Provider.ModelManifest do
  @moduledoc """
  Cached live capability manifest backed by `https://models.dev/api.json`.

  Provides context limits, reasoning capability, effort levels, and release
  dates for models not yet hardcoded in `Provider.Curated` or `Provider.Router`.
  """

  alias Brood.Server.Paths
  alias Brood.Server.Provider.HTTP

  @manifest_url "https://models.dev/api.json"
  @ttl_seconds 86_400
  @default_effort_levels ["low", "medium", "high"]
  @fetch_timeout_ms 5_000

  @provider_map %{
    "openai" => "openai",
    "anthropic" => "anthropic",
    "google" => "google",
    "vertex" => "google-vertex",
    "zai" => "zai",
    "xai" => "xai",
    "openrouter" => "openrouter",
    "fireworks" => "fireworks-ai",
    "codex" => "openai",
    "claude_code" => "anthropic",
    "antigravity" => "google"
  }

  @doc "Maps a Brood provider ID to its `models.dev` provider key, or nil."
  def provider_key(provider) when is_binary(provider) do
    Map.get(@provider_map, provider)
  end

  def provider_key(_), do: nil

  @doc """
  Looks up capability metadata for `provider` and `model`.

  Returns `nil` or:
  `%{context_limit: pos_integer() | nil, reasoning: boolean(), effort_levels: [String.t()], release_date: String.t() | nil}`
  """
  def lookup(provider, model, opts \\ [])

  def lookup(provider, model, opts) when is_binary(provider) and is_binary(model) do
    with manifest_provider when is_binary(manifest_provider) <- provider_key(provider),
         {:ok, providers} <- load_manifest(opts),
         %{} = provider_models <- Map.get(providers, manifest_provider),
         %{} = entry <- Map.get(provider_models, model) do
      entry
    else
      _ -> nil
    end
  end

  def lookup(_provider, _model, _opts), do: nil

  @doc """
  Fetches the live manifest and updates both in-memory cache and disk atomically.
  """
  def refresh(opts \\ []) do
    path = manifest_path(opts)
    now = Keyword.get(opts, :now, System.system_time(:second))

    with {:ok, raw} <- fetch_manifest(opts) do
      providers = parse_manifest(raw)
      payload = %{"fetched_at" => now, "providers" => stringify_providers(providers)}
      write_atomic!(path, Jason.encode!(payload))
      put_cache(path, %{fetched_at: now, providers: providers})
      {:ok, providers}
    end
  end

  @doc """
  Pure parser converting decoded `models.dev` JSON into normalized capability maps.
  """
  def parse_manifest(decoded) when is_map(decoded) do
    Enum.reduce(decoded, %{}, fn
      {provider_key, %{"models" => models}}, acc
      when is_binary(provider_key) and is_map(models) ->
        Map.put(acc, provider_key, parse_provider_models(models))

      _, acc ->
        acc
    end)
  end

  def parse_manifest(_), do: %{}

  @doc false
  def clear_cache(opts \\ []) do
    path = manifest_path(opts)
    :persistent_term.erase(cache_key(path))
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp parse_provider_models(models) do
    Enum.reduce(models, %{}, fn
      {model_id, model_data}, acc when is_binary(model_id) and is_map(model_data) ->
        Map.put(acc, model_id, parse_model_entry(model_data))

      _, acc ->
        acc
    end)
  end

  defp parse_model_entry(data) do
    context_limit =
      case get_in(data, ["limit", "context"]) || data["context_limit"] do
        n when is_integer(n) and n > 0 -> n
        _ -> nil
      end

    reasoning = data["reasoning"] == true

    effort_levels =
      case data["effort_levels"] do
        list when is_list(list) and list != [] ->
          Enum.filter(list, &is_binary/1)

        _ when reasoning ->
          @default_effort_levels

        _ ->
          []
      end

    release_date =
      case data["release_date"] do
        date when is_binary(date) and date != "" -> date
        _ -> nil
      end

    %{
      context_limit: context_limit,
      reasoning: reasoning,
      effort_levels: effort_levels,
      release_date: release_date
    }
  end

  defp load_manifest(opts) do
    path = manifest_path(opts)
    now = Keyword.get(opts, :now, System.system_time(:second))
    has_http_get? = Keyword.get(opts, :http_get) != nil
    allow_fetch? = Keyword.get(opts, :fetch, true)

    cached = get_cache(path) || read_disk(path)

    case cached do
      %{fetched_at: fetched_at, providers: providers}
      when is_integer(fetched_at) and now - fetched_at < @ttl_seconds ->
        put_cache(path, cached)
        {:ok, providers}

      stale ->
        if has_http_get? or (not test_env?() and allow_fetch?) do
          case refresh(opts) do
            {:ok, providers} ->
              {:ok, providers}

            {:error, _} ->
              case stale do
                %{providers: providers} -> {:ok, providers}
                _ -> {:error, :unavailable}
              end
          end
        else
          {:error, :expired_or_missing}
        end
    end
  end

  defp fetch_manifest(opts) do
    case Keyword.get(opts, :http_get) do
      fun when is_function(fun, 2) ->
        normalize_fetch_result(fun.(@manifest_url, opts))

      fun when is_function(fun, 1) ->
        normalize_fetch_result(fun.(@manifest_url))

      fun when is_function(fun, 0) ->
        normalize_fetch_result(fun.())

      _ ->
        if test_env?() do
          {:error, :network_disabled_in_test}
        else
          http_opts = Keyword.put_new(opts, :receive_timeout, @fetch_timeout_ms)
          HTTP.get_json(@manifest_url, [{"user-agent", "brood/0.1"}], http_opts)
        end
    end
  end

  defp normalize_fetch_result({:ok, %{status: status, body: body}}) when status in 200..299 do
    decode_json_map(body)
  end

  defp normalize_fetch_result({:ok, %{status: status}}), do: {:error, "HTTP #{status}"}
  defp normalize_fetch_result({:ok, body}) when is_map(body), do: {:ok, body}
  defp normalize_fetch_result({:ok, body}) when is_binary(body), do: decode_json_map(body)
  defp normalize_fetch_result({:error, _} = err), do: err
  defp normalize_fetch_result(other), do: {:error, other}

  defp decode_json_map(body) when is_map(body), do: {:ok, body}

  defp decode_json_map(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end

  defp decode_json_map(_), do: {:error, :invalid_body}

  defp read_disk(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- Jason.decode(raw) do
      case decoded do
        %{"fetched_at" => fetched_at, "providers" => providers}
        when is_integer(fetched_at) and is_map(providers) ->
          %{fetched_at: fetched_at, providers: atomize_providers(providers)}

        %{"fetched_at" => fetched_at, "data" => data}
        when is_integer(fetched_at) and is_map(data) ->
          %{fetched_at: fetched_at, providers: parse_manifest(data)}

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp atomize_providers(providers) do
    Map.new(providers, fn {provider_key, models} ->
      atomized_models =
        if is_map(models) do
          Map.new(models, fn {model_id, entry} ->
            {model_id,
             %{
               context_limit: entry["context_limit"],
               reasoning: entry["reasoning"] == true,
               effort_levels: List.wrap(entry["effort_levels"]),
               release_date: entry["release_date"]
             }}
          end)
        else
          %{}
        end

      {provider_key, atomized_models}
    end)
  end

  defp stringify_providers(providers) do
    Map.new(providers, fn {provider_key, models} ->
      stringified_models =
        Map.new(models, fn {model_id, entry} ->
          {model_id,
           %{
             "context_limit" => entry.context_limit,
             "reasoning" => entry.reasoning,
             "effort_levels" => entry.effort_levels,
             "release_date" => entry.release_date
           }}
        end)

      {provider_key, stringified_models}
    end)
  end

  defp write_atomic!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp, content)
    File.rename!(tmp, path)
  end

  defp manifest_path(opts) do
    Keyword.get(opts, :path, Path.join(Paths.state_dir(), "model-manifest.json"))
  end

  defp cache_key(path), do: {__MODULE__, path}

  defp get_cache(path), do: :persistent_term.get(cache_key(path), nil)

  defp put_cache(path, value) do
    :persistent_term.put(cache_key(path), value)
  end

  defp test_env? do
    Application.get_env(:brood_server, :test_state_dir) != nil or
      (Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :test)
  end
end
