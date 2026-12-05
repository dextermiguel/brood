defmodule Brood.Server.Prompt.Files do
  @moduledoc """
  Loads static prompt sections from `priv/prompts/*.md`.

  Files are read at compile time and registered as `@external_resource`s so
  an edit recompiles this module, and so a `mix release` still contains the
  text after docs are stripped from the beam.
  """

  @dir Path.expand("../../../../priv/prompts", __DIR__)
  @external_resource @dir
  @paths Path.wildcard(Path.join(@dir, "*.md"))

  for path <- @paths do
    @external_resource path
  end

  @contents Map.new(@paths, fn path ->
              body = path |> File.read!() |> String.trim_trailing() |> Kernel.<>("\n")
              {Path.basename(path), body}
            end)

  @doc "Absolute directory of compiled-in prompt markdown."
  def dir, do: @dir

  @doc "Basenames of compiled-in prompt files, sorted."
  def names, do: @contents |> Map.keys() |> Enum.sort()

  @doc """
  Returns the compiled-in body of `name` (a basename such as `"system.md"`).

  Raises `ArgumentError` when the file was not present at compile time.
  """
  def read(name) when is_binary(name) do
    case Map.fetch(@contents, name) do
      {:ok, body} -> body
      :error -> raise ArgumentError, "unknown prompt file: #{name}"
    end
  end
end
