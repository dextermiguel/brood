defmodule Brood.Server.SecretRequest do
  @moduledoc """
  Validation and rendering for `Brood.ask_secret/1`.

  The payload never carries a secret value — only the name the user will
  fill in and the prompt shown on the masked form.
  """

  @max_prompt 200
  @max_hint 240

  @doc """
  Normalizes a secret request.

  Accepts a name binary or a map with `:name`, optional `:prompt` / `:hint`.
  Returns `{:ok, %{name, prompt, hint}}` or `{:error, reason}`.
  """
  def normalize(name) when is_binary(name), do: normalize(%{name: name})

  def normalize(%{} = request) do
    name = field(request, :name)
    prompt = field(request, :prompt)
    hint = field(request, :hint)

    cond do
      not Brood.Server.Secrets.valid_name?(name) ->
        {:error, "ask_secret needs an env-style :name (e.g. EXA_API_KEY)"}

      not is_nil(prompt) and (not is_binary(prompt) or String.trim(prompt) == "") ->
        {:error, "ask_secret :prompt must be nonblank when provided"}

      is_binary(prompt) and String.length(String.trim(prompt)) > @max_prompt ->
        {:error, "ask_secret :prompt must be at most #{@max_prompt} characters"}

      not is_nil(hint) and not is_binary(hint) ->
        {:error, "ask_secret :hint must be a string"}

      is_binary(hint) and String.length(String.trim(hint)) > @max_hint ->
        {:error, "ask_secret :hint must be at most #{@max_hint} characters"}

      true ->
        {:ok,
         %{
           name: name,
           prompt: trim_or_nil(prompt) || default_prompt(name),
           hint: trim_or_nil(hint)
         }}
    end
  end

  def normalize(_other), do: {:error, "ask_secret takes a name or a request map"}

  @doc "Transcript prose. Contains the name and prompt, never a value."
  def render(%{name: name, prompt: prompt} = payload) do
    hint = payload[:hint] || payload["hint"]

    [
      "🔑 #{name}",
      prompt,
      hint,
      "The value is stored locally and never shown to the agent."
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  def render(_), do: "🔑 Secret request"

  def render_stored(name) when is_binary(name),
    do: "[secret stored] #{name} is available as ${#{name}}"

  def render_declined(name) when is_binary(name),
    do: "[secret declined] #{name} was not stored"

  @doc "Restores a metadata-loaded payload (string keys) to the atom-keyed shape."
  def restore(%{} = payload) do
    case normalize(payload) do
      {:ok, normalized} -> normalized
      {:error, _} -> nil
    end
  end

  def restore(_other), do: nil

  defp default_prompt(name), do: "Enter #{name}"

  defp trim_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_or_nil(_), do: nil

  defp field(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end
end
