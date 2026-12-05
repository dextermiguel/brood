defmodule Brood.Server.ToolDescription do
  @moduledoc false

  @max_length 96

  def normalize(description, code) when is_binary(description) and is_binary(code) do
    case String.trim(description) do
      "" -> infer(code)
      text -> truncate(text)
    end
  end

  def normalize(_description, code) when is_binary(code), do: infer(code)

  # Provider argument deltas are partial JSON. Prefer the model-authored
  # description as soon as enough of its string has streamed; fall back to
  # code inference only until that field arrives.
  def streaming(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, %{"description" => description}} when is_binary(description) and description != "" ->
        truncate(description)

      _ ->
        partial_description(arguments) || infer(arguments)
    end
  end

  defp partial_description(arguments) do
    case Regex.run(~r/"description"\s*:\s*"((?:\\.|[^"\\])*)/u, arguments,
           capture: :all_but_first
         ) do
      [encoded] ->
        case Jason.decode(~s("#{encoded}")) do
          {:ok, description} when is_binary(description) and description != "" ->
            truncate(description)

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp infer(code) do
    cond do
      Regex.match?(~r/mix\s+test|\["test"\]/i, code) ->
        "Running server tests"

      Regex.match?(~r/go\s+test/i, code) ->
        "Running client tests"

      Regex.match?(~r/mix\s+format|\["format"/i, code) ->
        "Formatting Elixir code"

      Regex.match?(~r/File\.write|File\.rm|String\.replace/, code) ->
        "Updating project files"

      Regex.match?(~r/File\.read|Path\.wildcard|git[^\n]*(show|diff|grep|status)/i, code) ->
        "Inspecting the project"

      Regex.match?(~r/Brood\.spawn|Brood\.create/, code) ->
        "Delegating work"

      Regex.match?(~r/Brood\.send/, code) ->
        "Messaging another agent"

      Regex.match?(~r/Brood\.mcp/, code) ->
        "Using an external service"

      Regex.match?(~r/Supervisor\.|Process\.whereis/, code) ->
        "Managing a supervised process"

      true ->
        "Running Elixir code"
    end
  end

  defp truncate(text) do
    if String.length(text) <= @max_length,
      do: text,
      else: String.slice(text, 0, @max_length - 1) <> "…"
  end
end
