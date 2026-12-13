defmodule Brood.Server.ProjectFiles do
  @moduledoc false

  alias Brood.Server.{Grep, Mentions}

  # Source preview/edit, not mention inlining. Typical Elixir modules in this
  # repo already exceed 64KB; keep a hard cap so a multi-MB dump cannot stall the UI.
  @max_file_bytes 1 * 1024 * 1024

  @cache_table :brood_project_files_cache
  @cache_ttl_ms 5_000
  @max_cache_entries 10_000
  @batch_chunk_size 200
  @max_gitignore_hash_bytes 65_536

  # Clear conflicting pathspec env vars, disable optional locks/prompts, and
  # force C locale so `git` never expands glob metacharacters or stalls.
  @git_pathspec_env [
    {"LC_ALL", "C"},
    {"GIT_GLOB_PATHSPECS", nil},
    {"GIT_NOGLOB_PATHSPECS", nil},
    {"GIT_LITERAL_PATHSPECS", nil},
    {"GIT_OPTIONAL_LOCKS", "0"},
    {"GIT_TERMINAL_PROMPT", "0"}
  ]

  def list(root) when is_binary(root) and root != "", do: Mentions.list(root)
  def list(_root), do: []

  @doc false
  # Batch git membership lookups for multiple relative paths under `root` in a
  # single `git ls-files` invocation (used by `Brood.gather/1`).
  def warm_read_cache(root, relative_paths)
      when is_binary(root) and root != "" and is_list(relative_paths) do
    if cache_available?() and System.get_env("GIT_DIR") == nil do
      base = Path.expand(root)

      case {System.find_executable("git"), find_git_context(base)} do
        {git, {:git, repo_root, git_dir, common_dir, resolved_base}} when is_binary(git) ->
          candidates =
            relative_paths
            |> Enum.uniq()
            |> Enum.filter(fn rel ->
              is_binary(rel) and rel != "" and normalized_relative_path?(rel) and
                not git_metadata_path?(rel) and
                match?(
                  kind when kind in [:symlink_to_regular] or elem(kind, 0) == :regular,
                  inspect_project_target(base, rel)
                )
            end)

          now_ms = System.monotonic_time(:millisecond)

          {uncached, stamps} =
            Enum.reduce(candidates, {[], %{}}, fn rel, {missing, stamp_acc} ->
              stamp = validation_stamp(repo_root, git_dir, common_dir, resolved_base, rel)

              case cache_get({:path, base, rel}, stamp, now_ms) do
                {:hit, _} -> {missing, stamp_acc}
                :miss -> {[rel | missing], Map.put(stamp_acc, rel, stamp)}
              end
            end)

          uncached
          |> Enum.reverse()
          |> Enum.chunk_every(@batch_chunk_size)
          |> Enum.each(fn chunk ->
            results = query_git_membership_batch(git, base, chunk)
            expires_at = System.monotonic_time(:millisecond) + @cache_ttl_ms

            Enum.each(chunk, fn rel ->
              cache_put(
                {:path, base, rel},
                Map.fetch!(stamps, rel),
                expires_at,
                Map.fetch!(results, rel)
              )
            end)
          end)

        _ ->
          :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  def warm_read_cache(_root, _relative_paths), do: :ok

  @doc false
  # Pure ETS + stat-stamp lookup for git membership (never spawns `git`).
  # Returns `:not_git`, `{:hit, {:git, boolean()} | :not_git}`, or `:miss`.
  def cached_git_membership(root, relative_path)
      when is_binary(root) and root != "" and is_binary(relative_path) and relative_path != "" do
    if System.get_env("GIT_DIR") != nil do
      :miss
    else
      base = Path.expand(root)

      case find_git_context(base) do
        :not_git ->
          :not_git

        {:git, repo_root, git_dir, common_dir, resolved_base} ->
          if cache_available?() do
            now_ms = System.monotonic_time(:millisecond)
            stamp = validation_stamp(repo_root, git_dir, common_dir, resolved_base, relative_path)
            cache_get({:path, base, relative_path}, stamp, now_ms)
          else
            :miss
          end
      end
    end
  rescue
    _ -> :miss
  end

  def cached_git_membership(_root, _relative_path), do: :miss

  def read(root, relative_path)
      when is_binary(root) and root != "" and is_binary(relative_path) and relative_path != "" do
    with {:ok, path, size} <- resolve_readable_file(root, relative_path),
         :ok <- within_limit(size),
         {:ok, content} <- File.read(path),
         :ok <- text_file(content) do
      {:ok, %{path: relative_path, content: content, bytes: size}}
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

  # Single-pass validation for `read/2`: verifies normalized path, symlink
  # absence, regular file type, size, and git/junk listing without repeating
  # ancestor `lstat` walks.
  defp resolve_readable_file(root, relative_path) do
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

        {:regular, full_path, size} ->
          case check_listed_membership(base, relative_path) do
            :ok -> {:ok, full_path, size}
            error -> error
          end

        :symlink_to_regular ->
          case check_listed_membership(base, relative_path) do
            :ok -> {:error, :symlink_not_allowed}
            error -> error
          end
      end
    else
      _ -> {:error, :file_not_listed}
    end
  end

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

        {:regular, _full_path, _size} ->
          check_listed_membership(base, relative_path)

        :symlink_to_regular ->
          check_listed_membership(base, relative_path)
      end
    else
      _ -> {:error, :file_not_listed}
    end
  end

  defp check_listed_membership(base, relative_path) do
    case check_git_membership(base, relative_path) do
      {:git, true} ->
        :ok

      {:git, false} ->
        {:error, :file_not_listed}

      :not_git ->
        if Grep.junk_path?(relative_path), do: {:error, :file_not_listed}, else: :ok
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
          {:ok, %File.Stat{type: :regular, size: size}} ->
            {:regular, path, size}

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
        cond do
          System.get_env("GIT_DIR") != nil ->
            query_git_membership_single(git, base, relative_path)

          true ->
            case find_git_context(base) do
              :not_git ->
                :not_git

              {:git, repo_root, git_dir, common_dir, resolved_base} ->
                if cache_available?() do
                  now_ms = System.monotonic_time(:millisecond)

                  stamp =
                    validation_stamp(repo_root, git_dir, common_dir, resolved_base, relative_path)

                  key = {:path, base, relative_path}

                  case cache_get(key, stamp, now_ms) do
                    {:hit, result} ->
                      result

                    :miss ->
                      result = query_git_membership_single(git, base, relative_path)
                      expires_at = System.monotonic_time(:millisecond) + @cache_ttl_ms
                      cache_put(key, stamp, expires_at, result)
                      result
                  end
                else
                  query_git_membership_single(git, base, relative_path)
                end
            end
        end
    end
  rescue
    _ -> {:git, false}
  end

  defp query_git_membership_single(git, base, relative_path) do
    query_git_membership_batch(git, base, [relative_path])
    |> Map.fetch!(relative_path)
  end

  defp query_git_membership_batch(git, base, relative_paths) do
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
             "--"
             | relative_paths
           ],
           env: @git_pathspec_env
         ) do
      {out, 0} ->
        listed_set =
          out
          |> String.split("\0", trim: true)
          |> MapSet.new()

        Map.new(relative_paths, fn rel -> {rel, {:git, MapSet.member?(listed_set, rel)}} end)

      {_out, _status} ->
        # Only fall back to non-git rules when git explicitly confirms
        # there is no repository (e.g. GIT_CEILING_DIRECTORIES). Any
        # other git failure inside a repo fails closed.
        verdict = if git_not_a_repo?(git, base), do: :not_git, else: {:git, false}
        Map.new(relative_paths, fn rel -> {rel, verdict} end)
    end
  rescue
    _ -> Map.new(relative_paths, fn rel -> {rel, {:git, false}} end)
  end

  defp find_git_context(base) do
    resolved_base = resolve_root(base)

    case find_git_root(resolved_base) do
      nil ->
        :not_git

      {repo_root, git_dir, common_dir} ->
        {:git, repo_root, git_dir, common_dir, resolved_base}
    end
  end

  defp find_git_root(dir) do
    dot_git = Path.join(dir, ".git")

    case File.lstat(dot_git) do
      {:ok, %File.Stat{type: :directory}} ->
        {dir, dot_git, dot_git}

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(dot_git) do
          {:ok, content} ->
            case String.trim(content) do
              "gitdir:" <> rest ->
                git_dir = Path.expand(String.trim(rest), dir)

                common_dir =
                  case File.read(Path.join(git_dir, "commondir")) do
                    {:ok, common} -> Path.expand(String.trim(common), git_dir)
                    _ -> git_dir
                  end

                {dir, git_dir, common_dir}

              _ ->
                {dir, dot_git, dot_git}
            end

          _ ->
            {dir, dot_git, dot_git}
        end

      _ ->
        parent = Path.dirname(dir)
        if parent == dir, do: nil, else: find_git_root(parent)
    end
  end

  # Live invalidation stamp: captures `.git/index` stat + trailing 20-byte
  # checksum, `.git/info/exclude`, every ancestor `.gitignore` from `repo_root`
  # down to the file's directory, and git env overrides. Any change to gitignore
  # or the git index invalidates immediately (even within the same second).
  defp validation_stamp(repo_root, git_dir, common_dir, resolved_base, relative_path) do
    target_dir = Path.dirname(Path.join(resolved_base, relative_path))
    gitignore_sigs = ancestor_gitignore_sigs(repo_root, target_dir)

    {
      index_sig(Path.join(git_dir, "index")),
      gitignore_sig(Path.join(common_dir, "info/exclude")),
      gitignore_sigs,
      System.get_env("GIT_CEILING_DIRECTORIES"),
      System.get_env("GIT_INDEX_FILE"),
      System.get_env("GIT_WORK_TREE")
    }
  end

  defp ancestor_gitignore_sigs(repo_root, target_dir) do
    dirs =
      if target_dir == repo_root do
        [repo_root]
      else
        rel = Path.relative_to(target_dir, repo_root)

        if rel == target_dir or String.starts_with?(rel, "..") do
          [repo_root]
        else
          rel
          |> Path.split()
          |> Enum.scan(repo_root, fn seg, acc -> Path.join(acc, seg) end)
          |> then(&[repo_root | &1])
        end
      end

    Enum.map(dirs, fn dir -> gitignore_sig(Path.join(dir, ".gitignore")) end)
  end

  defp index_sig(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{size: size, mtime: mtime, ctime: ctime, inode: inode}} ->
        tail = read_file_tail(path, size, 20)
        {size, mtime, ctime, inode, tail}

      _ ->
        :missing
    end
  end

  defp read_file_tail(path, size, bytes) when size >= bytes do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          case :file.pread(fd, size - bytes, bytes) do
            {:ok, data} -> data
            _ -> nil
          end
        after
          :file.close(fd)
        end

      _ ->
        nil
    end
  end

  defp read_file_tail(_path, _size, _bytes), do: nil

  defp gitignore_sig(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{size: size, mtime: mtime, ctime: ctime, inode: inode}} ->
        hash =
          if size <= @max_gitignore_hash_bytes do
            case File.read(path) do
              {:ok, bin} -> :erlang.phash2(bin)
              _ -> nil
            end
          else
            nil
          end

        {size, mtime, ctime, inode, hash}

      _ ->
        :missing
    end
  end

  defp cache_available?, do: :ets.whereis(@cache_table) != :undefined

  defp cache_get(key, stamp, now_ms) do
    case :ets.lookup(@cache_table, key) do
      [{^key, ^stamp, expires_at, result}] when now_ms < expires_at -> {:hit, result}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp cache_put(key, stamp, expires_at, result) do
    case :ets.info(@cache_table, :size) do
      size when is_integer(size) and size >= @max_cache_entries ->
        :ets.delete_all_objects(@cache_table)

      _ ->
        :ok
    end

    :ets.insert(@cache_table, {key, stamp, expires_at, result})
    :ok
  rescue
    ArgumentError -> :ok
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
