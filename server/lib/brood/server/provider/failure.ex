defmodule Brood.Server.Provider.Failure do
  @moduledoc false

  alias Brood.Server.Credentials

  @names %{
    "openai" => "OpenAI",
    "anthropic" => "Anthropic",
    "google" => "Google AI Studio",
    "vertex" => "Google Vertex AI",
    "xai" => "xAI",
    "zai" => "Z.ai",
    "codex" => "Codex",
    "claude_code" => "Claude Code",
    "muse_code" => "Muse Code",
    "antigravity" => "Antigravity",
    "openrouter" => "OpenRouter",
    "fireworks" => "Fireworks",
    "tinfoil" => "Tinfoil",
    "teamorouter" => "TeamoRouter",
    "meta" => "Meta",
    "ollama" => "Ollama",
    "llamacpp" => "llama.cpp"
  }

  def credential(provider_id, reason) when is_binary(provider_id) and is_binary(reason) do
    "#{display_name(provider_id)} authentication failed. #{remediation(provider_id)}#{quoted_detail(reason)}"
  end

  def http(provider_id, provider_name, status, detail)
      when is_binary(provider_id) and is_binary(provider_name) and is_integer(status) and
             is_binary(detail) do
    if status in [401, 403] do
      "#{provider_name} returned HTTP #{status}. #{remediation(provider_id)}#{quoted_detail(detail)}"
    else
      "#{provider_name} returned HTTP #{status}#{quoted_detail(detail)}"
    end
  end

  defp display_name(provider_id), do: Map.get(@names, provider_id, provider_id)

  defp remediation(provider_id) do
    case Credentials.external_login(provider_id) do
      %{command: command} when is_binary(command) and command != "" ->
        "Run `#{command}`."

      _ ->
        env_remediation(provider_id)
    end
  end

  defp env_remediation(provider_id) do
    login = "`brood login #{provider_id}`"

    case {Credentials.env_variable(provider_id), Credentials.console(provider_id)} do
      {env, console} when is_binary(env) and is_binary(console) ->
        "Run #{login} or set #{env} (#{console})."

      {env, _} when is_binary(env) ->
        "Run #{login} or set #{env}."

      _ ->
        "Run #{login}."
    end
  end

  defp quoted_detail(detail) do
    case String.trim(detail) do
      "" -> ""
      trimmed -> " (#{trimmed})"
    end
  end
end
