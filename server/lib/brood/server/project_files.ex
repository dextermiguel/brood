defmodule Brood.Server.ProjectFiles do
  @moduledoc false

  alias Brood.Server.Mentions

  # Source preview/edit, not mention inlining. Typical Elixir modules in this
  # repo already exceed 64KB; keep a hard cap so a multi-MB dump cannot stall the UI.
  @max_file_bytes 1 * 1024 * 1024

  def list(root) when is_binary(root) and root != "", do: Mentions.list(root)
  def list(_root), do: []

  def read(root, relative_path)
      when is_binary(root) and root != "" and is_binary(relative_path) and relative_path != "" do
    with :ok <- listed_file(root, relative_path),
         {:ok, path} <- safe_path(root, relative_path),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         :ok <- within_limit(size),
         {:ok, content} <- File.read(path),
         :ok <- text_file(content) do
      {:ok, %{path: relative_path, content: content, bytes: size}}
    else
      {:ok, %File.Stat{type: :symlink}} -> {:error, :symlink_not_allowed}
      {:ok, %File.Stat{}} -> {:error, :not_a_file}
      {:error, reason} -> {:error, reason}
    end
  end

  def read(_root, _relative_path), do: {:error, :no_project_scope}

  def write(root, relative_path, content)
      when is_binary(root) and root != "" and is_binary(relative_path) and relative_path != "" and
             is_binary(content) do
    with :ok <- listed_file(root, relative_path),
         {:ok, path} <- safe_path(root, relative_path),
         :ok <- writable_regular_file(path),
         :ok <- text_file(content),
         :ok <- within_limit(byte_size(content)),
         {:ok, previous} <- File.read(path),
         :ok <- atomic_write(path, content) do
      {:ok, %{path: relative_path, content: content, bytes: byte_size(content)}, previous}
    end
  end

  def write(_root, _relative_path, _content), do: {:error, :no_project_scope}

  defp listed_file(root, relative_path) do
    if Enum.any?(list(root), &(&1.kind == "file" and &1.path == relative_path)) do
      :ok
    else
      {:error, :file_not_listed}
    end
  end

  defp safe_path(root, relative_path) do
    segments = Path.split(relative_path)

    cond do
      Path.type(relative_path) == :absolute -> {:error, :path_outside_project}
      Enum.any?(segments, &(&1 in [".", ".."])) -> {:error, :path_outside_project}
      true -> reject_symlinks(Path.expand(root), segments)
    end
  end

  # Reject every symlink in the requested path. This is stricter than resolving
  # links and makes the project boundary independent of platform realpath tools.
  defp reject_symlinks(root, segments) do
    Enum.reduce_while(segments, {:ok, root}, fn segment, {:ok, parent} ->
      path = Path.join(parent, segment)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {:error, :symlink_not_allowed}}
        {:ok, _stat} -> {:cont, {:ok, path}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp writable_regular_file(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, %File.Stat{type: :symlink}} -> {:error, :symlink_not_allowed}
      {:ok, _stat} -> {:error, :not_a_file}
      {:error, reason} -> {:error, reason}
    end
  end

  defp atomic_write(path, content) do
    tmp = path <> ".brood-write"

    try do
      with :ok <- File.write(tmp, content),
           :ok <- writable_regular_file(path),
           :ok <- File.rename(tmp, path) do
        :ok
      else
        error ->
          _ = File.rm(tmp)
          error
      end
    after
      _ = File.rm(tmp)
    end
  end

  defp within_limit(size) when size > @max_file_bytes, do: {:error, :file_too_large}
  defp within_limit(_size), do: :ok

  defp text_file(content) do
    if String.valid?(content) and not String.contains?(content, <<0>>) do
      :ok
    else
      {:error, :binary_file}
    end
  end
end
