defmodule Brood.Server.Provider.PinnedModels do
  @moduledoc """
  Persists user-explicit model pin/unpin overrides (`provider/model`) to
  `pinned-models.json` in `Paths.state_dir()`.
  """

  alias Brood.Server.Paths

  @doc """
  Loads `%{"pinned" => [...], "unpinned" => [...]}` from disk.
  Returns empty lists when the file is missing or invalid.
  """
  def load(opts \\ []) do
    path = pins_path(opts)

    with {:ok, raw} <- File.read(path),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(raw) do
      %{
        "pinned" => normalize_list(decoded["pinned"]),
        "unpinned" => normalize_list(decoded["unpinned"])
      }
    else
      _ -> %{"pinned" => [], "unpinned" => []}
    end
  end

  @doc """
  Persists an explicit pin (`true`) or unpin (`false`) for `provider` / `model`.
  """
  def set_pin(provider, model, pinned?, opts \\ [])

  def set_pin(provider, model, pinned?, opts)
      when is_binary(provider) and provider != "" and is_binary(model) and model != "" and
             is_boolean(pinned?) do
    path = pins_path(opts)
    key = model_key(provider, model)
    current = load(path: path)

    updated =
      if pinned? do
        %{
          "pinned" => normalize_list([key | current["pinned"]]),
          "unpinned" => List.delete(current["unpinned"], key)
        }
      else
        %{
          "pinned" => List.delete(current["pinned"], key),
          "unpinned" => normalize_list([key | current["unpinned"]])
        }
      end

    write_atomic!(path, Jason.encode!(updated))
    :ok
  end

  def set_pin(_provider, _model, _pinned?, _opts), do: {:error, :invalid_arguments}

  @doc """
  Returns the user's explicit override for `provider` / `model`:
  `:pinned`, `:unpinned`, or `:default`.
  """
  def override(provider, model, opts \\ [])

  def override(provider, model, opts)
      when is_binary(provider) and provider != "" and is_binary(model) and model != "" do
    key = model_key(provider, model)
    %{"pinned" => pinned, "unpinned" => unpinned} = load(opts)

    cond do
      key in pinned -> :pinned
      key in unpinned -> :unpinned
      true -> :default
    end
  end

  def override(_provider, _model, _opts), do: :default

  defp model_key(provider, model), do: "#{provider}/#{model}"

  defp normalize_list(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_list(_), do: []

  defp write_atomic!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp, content)
    File.rename!(tmp, path)
  end

  defp pins_path(opts) do
    Keyword.get(opts, :path, Path.join(Paths.state_dir(), "pinned-models.json"))
  end
end
