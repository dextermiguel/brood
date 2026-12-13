defmodule Brood.Server.ProjectFiles do
  @moduledoc false

  alias Brood.Server.{Grep, Mentions}

  # Source preview/edit, not mention inlining. Typical Elixir modules in this
  # repo already exceed 64KB; keep a hard cap so a multi-MB dump cannot stall the UI.
  @max_file_bytes 1 * 1024 * 1024

  # Clear conflicting pathspec env vars and force C locale so `git` never
  # expands glob metacharacters or localizes diagnostic strings.
  @git_pathspec_env [
    {"LC_ALL", "C"},
    {"GIT_GLOB_PATHSPECS", nil},
    {"GIT_NOGLOB_PATHSPECS", nil},
    {"GIT_LITERAL_PATHSPECS", nil}
  ]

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

  # Single-path O(1) equivalent of checking membership in `list(root)` without
  # enumerating and sorting the whole repository on every read/write.
  defp listed_file(root, relative_path) do
    base = Path.expand(root)

    with true <- normalized_relative_path?(relative_path),
         false <- git_metadata_path?(relative_path) do
      case inspect_project_target(base, relative_path) do
        :not_listed ->
          {:error, :file_not_listed}

        :symlink_ancestor ->
          if git_repo?(base) or Grep.junk_path?(relative_path) do
            {:error, :file_not_listed}
          else
            {:error, :symlink_not_allowed}
          end

        kind when kind in [:regular, :symlink_to_regular] ->
          case check_git_membership(base, relative_path) do
            {:git, true} ->
              :ok

            {:git, false} ->
              {:error, :file_not_listed}

            :not_git ->
              if Grep.junk_path?(relative_path), do: {:error, :file_not_listed}, else: :ok
          end
      end
    else
      _ -> {:error, :file_not_listed}
    end
  end

  defp normalized_relative_path?(relative_path) do
    cond do
      String.contains?(relative_path, <<0>>) ->
        false

      Path.type(relative_path) == :absolute ->
        false

      true ->
        segments = Path.split(relative_path)

        segments != [] and
          not Enum.any?(segments, &(&1 in [".", ".."])) and
          Path.join(segments) == relative_path
    end
  end

  defp git_metadata_path?(relative_path) do
    ".git" in Path.split(relative_path)
  end

  # Classifies the target using O(depth) `lstat` calls (never walking
  # directories). Distinguishes symlinked ancestor directories from missing
  # paths so non-git callers get `:symlink_not_allowed` while git repos match
  # `git ls-files` (`:file_not_listed`), and direct symlinks to regular files
  # flow through to `safe_path/2` (`:symlink_not_allowed`).
  defp inspect_project_target(base, relative_path) do
    segments = Path.split(relative_path)
    {parents, [leaf]} = Enum.split(segments, -1)

    case inspect_parent_dirs(base, parents) do
      {:ok, parent_dir} ->
        path = Path.join(parent_dir, leaf)

        case File.lstat(path) do
          {:ok, %File.Stat{type: :regular}} ->
            :regular

          {:ok, %File.Stat{type: :symlink}} ->
            if match?({:ok, %File.Stat{type: :regular}}, File.stat(path)),
              do: :symlink_to_regular,
              else: :not_listed

          _ ->
            :not_listed
        end

      :symlink_ancestor ->
        :symlink_ancestor

      :not_listed ->
        :not_listed
    end
  end

  defp inspect_parent_dirs(base, parents) do
    Enum.reduce_while(parents, {:ok, base}, fn segment, {:ok, dir} ->
      next = Path.join(dir, segment)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, next}}
        {:ok, %File.Stat{type: :symlink}} -> {:halt, :symlink_ancestor}
        _ -> {:halt, :not_listed}
      end
    end)
  end

  defp check_git_membership(base, relative_path) do
    case System.find_executable("git") do
      nil ->
        :not_git

      git ->
        if maybe_in_git_repo?(base) do
          case System.cmd(
                 git,
                 [
                   "--literal-pathspecs",
                   "-C",
                   base,
                   "ls-files",
                   "-z",
                   "--cached",
                   "--others",
                   "--exclude-standard",
                   "--",
                   relative_path
                 ],
                 env: @git_pathspec_env
               ) do
            {out, 0} ->
              listed? =
                out
                |> String.split("\0", trim: true)
                |> Enum.any?(&(&1 == relative_path))

              {:git, listed?}

            {_out, _status} ->
              # Only fall back to non-git rules when git explicitly confirms
              # there is no repository (e.g. GIT_CEILING_DIRECTORIES). Any
              # other git failure inside a repo fails closed.
              if git_not_a_repo?(git, base), do: :not_git, else: {:git, false}
          end
        else
          :not_git
        end
    end
  rescue
    _ -> {:git, false}
  end

  defp git_repo?(base) do
    case System.find_executable("git") do
      nil ->
        false

      git ->
        if maybe_in_git_repo?(base) do
          not git_not_a_repo?(git, base)
        else
          false
        end
    end
  rescue
    _ -> false
  end

  defp git_not_a_repo?(git, base) do
    case System.cmd(git, ["-C", base, "rev-parse", "--is-inside-work-tree"],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {"true\n", 0} -> false
      {out, _status} -> String.contains?(out, "not a git repository")
    end
  rescue
    _ -> false
  end

  defp maybe_in_git_repo?(base) do
    System.get_env("GIT_DIR") != nil or has_git_ancestor?(resolve_root(base))
  end

  defp has_git_ancestor?(dir) do
    if match?({:ok, _}, File.lstat(Path.join(dir, ".git"))) do
      true
    else
      parent = Path.dirname(dir)
      if parent == dir, do: false, else: has_git_ancestor?(parent)
    end
  end

  # Follow symlinks on `root` itself (never on relative paths inside `root`) so
  # a symlinked workspace pointing into a git repository still discovers `.git`.
  defp resolve_root(path), do: do_resolve_root(Path.expand(path), 40)

  defp do_resolve_root(path, 0), do: path

  defp do_resolve_root(path, remaining) do
    [root | segments] = Path.split(path)
    walk_resolve(segments, root, remaining)
  end

  defp walk_resolve([], acc, _remaining), do: acc

  defp walk_resolve([segment | rest], acc, remaining) do
    next = Path.join(acc, segment)

    case File.read_link(next) do
      {:ok, target} when remaining > 0 ->
        resolved = Path.expand(target, acc)
        do_resolve_root(Path.join([resolved | rest]), remaining - 1)

      _ ->
        walk_resolve(rest, next, remaining)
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
