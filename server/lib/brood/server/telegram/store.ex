defmodule Brood.Server.Telegram.Store do
  @moduledoc false

  defstruct [:path]

  def new(path), do: %__MODULE__{path: path}

  def load(%__MODULE__{path: path}, key, default) do
    case File.read(path) do
      {:ok, contents} ->
        with {:ok, value} <- Jason.decode(contents) do
          {:ok, Map.get(value, key, default)}
        end

      {:error, :enoent} ->
        {:ok, default}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def save(%__MODULE__{path: path}, value) when is_map(value) do
    directory = Path.dirname(path)

    temporary =
      Path.join(directory, ".#{Path.basename(path)}-#{System.unique_integer([:positive])}")

    result =
      with :ok <- File.mkdir_p(directory),
           :ok <- File.write(temporary, Jason.encode!(value) <> "\n", [:write, :binary]),
           :ok <- File.chmod(temporary, 0o600),
           :ok <- File.rename(temporary, path) do
        :ok
      end

    if result != :ok, do: File.rm(temporary)
    result
  end
end
