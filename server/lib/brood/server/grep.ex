defmodule Brood.Server.Grep do
  @moduledoc false

  # Directories a non-git sweep never descends into: the same junk the normal
  # build produces and .gitignore would exclude in a real work tree.
  @junk_dirs ~w(.git _build deps node_modules dist release-dist tmp .elixir_ls)

  # Default budgets for non-Git fallback traversal so pathological trees cannot
  # exhaust memory or run away on unindexed roots.
  @max_walk_files 20_000
  @max_walk_dirs 4_096
  @max_walk_entries 100_000
  @max_walk_depth 32

  @git_env [
    {"LC_ALL", "C"},
    {"GIT_OPTIONAL_LOCKS", "0"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_LITERAL_PATHSPECS", "1"},
    {"GIT_GLOB_PATHSPECS", nil},
    {"GIT_NOGLOB_PATHSPECS", nil}
  ]

  def junk_dirs, do: @junk_dirs

  def junk_path?(relative_path) when is_binary(relative_path) do
    relative_path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.any?(&(&1 in @junk_dirs))
  end

  # Skip obvious binary/media/archive extensions before touching the filesystem.
  @binary_extensions MapSet.new([
                       ".png",
                       ".jpg",
                       ".jpeg",
                       ".gif",
                       ".webp",
                       ".bmp",
                       ".tga",
                       ".psd",
                       ".ico",
                       ".tif",
                       ".tiff",
                       ".mp3",
                       ".wav",
                       ".ogg",
                       ".flac",
                       ".mp4",
                       ".mov",
                       ".avi",
                       ".mkv",
                       ".webm",
                       ".zip",
                       ".tar",
                       ".gz",
                       ".bz2",
                       ".xz",
                       ".7z",
                       ".rar",
                       ".pdf",
                       ".woff",
                       ".woff2",
                       ".ttf",
                       ".otf",
                       ".eot",
                       ".exe",
                       ".dll",
                       ".so",
                       ".dylib",
                       ".a",
                       ".o",
                       ".obj",
                       ".pdb",
                       ".beam",
                       ".pyc",
                       ".pyo",
                       ".class",
                       ".jar",
                       ".wasm",
                       ".fbx",
                       ".blend",
                       ".unitypackage",
                       ".sqlite",
                       ".sqlite3",
                       ".db"
                     ])

  # Avoid loading multi-megabyte generated/data blobs into BEAM heap during grep.
  @max_file_bytes 2 * 1024 * 1024

  # Cap concurrent file reads so a sweep over a large repo never saturates CPU.
  @max_concurrency 8

  @doc """
  Sweeps `base` for the pattern, skipping ignored files. In a git work tree
  the file set is exactly `git ls-files --cached --others --exclude-standard`
  (tracked plus untracked-not-ignored), so .gitignore rules at any depth,
  .git/info/exclude, and global excludes all apply for free. Outside a git
  tree a bounded BFS walk skips symlinks and the common build/vendor directories.

  Matches are `%{path, line, text}` with `path` relative to `base`.
  """
  def list_files(project_root, opts \\ [])

  def list_files(project_root, opts)
      when is_binary(project_root) and project_root != "" and is_list(opts) do
    base = Path.expand(project_root)

    enumerate(base, opts)
    |> Enum.map(&Path.relative_to(&1, base))
    |> Enum.reject(&(&1 == "" or ".." in Path.split(&1)))
    |> Enum.sort()
  end

  def list_files(_, _), do: []

  @doc """
  Lists eligible regular files under `relative_dir` within `project_root`,
  returning sorted project-relative paths.
  """
  def list_files_in(project_root, relative_dir, opts \\ [])

  def list_files_in(project_root, relative_dir, opts)
      when is_binary(project_root) and project_root != "" and is_binary(relative_dir) and
             is_list(opts) do
    base = Path.expand(project_root)

    with {:ok, rel} <- normalize_relative_dir(relative_dir) do
      case git_files(base, rel) do
        {:ok, files} ->
          prefix = if rel == "", do: "", else: rel <> "/"

          files
          |> Enum.map(&Path.relative_to(&1, base))
          |> Enum.reject(&(&1 == "" or ".." in Path.split(&1)))
          |> Enum.filter(&(prefix == "" or String.starts_with?(&1, prefix)))
          |> Enum.sort()

        :error ->
          list_files_in_nongit(base, rel, opts)
      end
    else
      :error -> []
    end
  end

  def list_files_in(_, _, _), do: []

  def run(pattern, opts, project_root) when is_list(opts) and is_binary(project_root) do
    base = resolve_base(Keyword.get(opts, :cd, project_root), project_root)

    with {:ok, regex} <- compile(pattern, Keyword.get(opts, :i, false)),
         files <- enumerate(base, opts),
         matches <- scan(files, regex, base, opts) do
      {:ok, maybe_limit(matches, Keyword.get(opts, :limit))}
    end
  end

  defp resolve_base(nil, project_root), do: project_root

  defp resolve_base(path, project_root) when is_binary(path) do
    Path.expand(path, project_root)
  end

  defp compile(%Regex{} = regex, insensitive?) do
    opts = Regex.opts(regex)
    opts = if insensitive? and not String.contains?(opts, "i"), do: opts <> "i", else: opts
    {:ok, Regex.compile!(Regex.source(regex), opts)}
  rescue
    error -> {:error, {:invalid_pattern, Exception.message(error)}}
  end

  defp compile(pattern, insensitive?) when is_binary(pattern) do
    source = if insensitive?, do: "(?i)" <> pattern, else: pattern

    case Regex.compile(source) do
      {:ok, regex} -> {:ok, regex}
      {:error, reason} -> {:error, {:invalid_pattern, reason}}
    end
  end

  defp enumerate(base, opts) do
    case git_files(base) do
      {:ok, files} -> files
      :error -> walk(base, opts)
    end
  end

  defp git_files(base, rel \\ "") do
    ls_args =
      ["-C", base, "ls-files", "-z", "--cached", "--others", "--exclude-standard"] ++
        if(rel == "", do: [], else: ["--", rel])

    with {_root, 0} <-
           System.cmd("git", ["-C", base, "rev-parse", "--show-toplevel"],
             stderr_to_stdout: true,
             env: @git_env
           ),
         {out, 0} <- System.cmd("git", ls_args, env: @git_env) do
      # `git -C base ls-files` emits paths relative to `base` (not the repo
      # toplevel), so joining against `base` works for both repo roots and
      # subdirectories (and symlinked mount prefixes).
      {files, _dir_cache} =
        out
        |> String.split("\0", trim: true)
        |> Enum.reduce({[], %{}}, fn rel, {acc, cache} ->
          if String.valid?(rel) do
            path = Path.join(base, rel)

            if under?(path, base) do
              {valid_parents?, cache} = valid_git_parents?(base, rel, cache)

              if valid_parents? and regular_no_symlink?(path) do
                {[path | acc], cache}
              else
                {acc, cache}
              end
            else
              {acc, cache}
            end
          else
            {acc, cache}
          end
        end)

      {:ok, Enum.reverse(files)}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp valid_git_parents?(base, rel, cache) do
    dirs =
      rel
      |> Path.split()
      |> Enum.drop(-1)

    Enum.reduce_while(dirs, {true, base, cache}, fn segment, {_ok, current, acc_cache} ->
      next = Path.join(current, segment)

      case Map.fetch(acc_cache, next) do
        {:ok, true} ->
          {:cont, {true, next, acc_cache}}

        {:ok, false} ->
          {:halt, {false, next, acc_cache}}

        :error ->
          valid? = directory_no_symlink?(next)
          updated_cache = Map.put(acc_cache, next, valid?)

          if valid? do
            {:cont, {true, next, updated_cache}}
          else
            {:halt, {false, next, updated_cache}}
          end
      end
    end)
    |> then(fn {valid?, _last, updated_cache} -> {valid?, updated_cache} end)
  end

  defp normalize_relative_dir(relative_dir) do
    cond do
      String.contains?(relative_dir, <<0>>) or not String.valid?(relative_dir) ->
        :error

      String.starts_with?(relative_dir, "/") ->
        :error

      true ->
        segments =
          relative_dir
          |> String.split("/")
          |> Enum.reject(&(&1 in ["", "."]))

        if Enum.any?(segments, &(&1 in ["..", "~"])) do
          :error
        else
          {:ok, Enum.join(segments, "/")}
        end
    end
  end

  defp list_files_in_nongit(base, "", opts) do
    base
    |> walk(opts)
    |> Enum.map(&Path.relative_to(&1, base))
    |> Enum.reject(&(&1 == "" or ".." in Path.split(&1)))
    |> Enum.sort()
  end

  defp list_files_in_nongit(base, rel, opts) do
    segments = Path.split(rel)

    if valid_nongit_dir_segments?(base, segments) do
      target = Path.join(base, rel)

      target
      |> walk(opts)
      |> Enum.map(&Path.relative_to(&1, base))
      |> Enum.reject(&(&1 == "" or ".." in Path.split(&1)))
      |> Enum.sort()
    else
      []
    end
  end

  defp valid_nongit_dir_segments?(base, segments) do
    segments
    |> Enum.reduce_while({true, base}, fn segment, {_ok, current} ->
      if segment in @junk_dirs do
        {:halt, {false, current}}
      else
        next = Path.join(current, segment)

        if directory_no_symlink?(next) do
          {:cont, {true, next}}
        else
          {:halt, {false, next}}
        end
      end
    end)
    |> elem(0)
  end

  defp under?(path, base) do
    rel = Path.relative_to(path, base)
    rel != path and ".." not in Path.split(rel)
  end

  defp walk_limits(opts) do
    %{
      max_files: positive_opt(opts, :max_files, @max_walk_files),
      max_dirs: positive_opt(opts, :max_dirs, @max_walk_dirs),
      max_entries: positive_opt(opts, :max_entries, @max_walk_entries),
      max_depth: non_negative_opt(opts, :max_depth, @max_walk_depth)
    }
  end

  defp positive_opt(opts, key, default) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value > 0 -> value
      _ -> default
    end
  end

  defp non_negative_opt(opts, key, default) do
    case Keyword.get(opts, key) do
      value when is_integer(value) and value >= 0 -> value
      _ -> default
    end
  end

  defp walk(base, opts) do
    limits = walk_limits(opts)
    queue = :queue.from_list([{base, 0}])

    do_walk(queue, 0, 1, 0, [], limits)
    |> Enum.sort()
  end

  defp do_walk(queue, files_count, dirs_count, entries_count, files, limits) do
    if files_count >= limits.max_files or entries_count >= limits.max_entries do
      files
    else
      case :queue.out(queue) do
        {:empty, _} ->
          files

        {{:value, {dir, depth}}, rest} ->
          case :prim_file.list_dir(dir) do
            {:ok, raw_names} ->
              {names, invalid_count} = sort_dir_entries(raw_names)

              {next_queue, next_files_count, next_dirs_count, next_entries_count, next_files} =
                process_dir_entries(
                  names,
                  dir,
                  depth,
                  rest,
                  files_count,
                  dirs_count,
                  entries_count + invalid_count,
                  files,
                  limits
                )

              do_walk(
                next_queue,
                next_files_count,
                next_dirs_count,
                next_entries_count,
                next_files,
                limits
              )

            {:error, _} ->
              do_walk(rest, files_count, dirs_count, entries_count, files, limits)
          end
      end
    end
  end

  defp process_dir_entries(
         [],
         _dir,
         _depth,
         queue,
         files_count,
         dirs_count,
         entries_count,
         files,
         _limits
       ) do
    {queue, files_count, dirs_count, entries_count, files}
  end

  defp process_dir_entries(
         [name | rest],
         dir,
         depth,
         queue,
         files_count,
         dirs_count,
         entries_count,
         files,
         limits
       ) do
    if files_count >= limits.max_files or entries_count >= limits.max_entries do
      {queue, files_count, dirs_count, entries_count, files}
    else
      entries_count = entries_count + 1
      path = Path.join(dir, name)

      case :prim_file.read_link_info(path) do
        {:ok, info} ->
          case elem(info, 2) do
            :regular ->
              process_dir_entries(
                rest,
                dir,
                depth,
                queue,
                files_count + 1,
                dirs_count,
                entries_count,
                [path | files],
                limits
              )

            :directory ->
              {next_queue, next_dirs_count} =
                if name not in @junk_dirs and depth < limits.max_depth and
                     dirs_count < limits.max_dirs do
                  {:queue.in({path, depth + 1}, queue), dirs_count + 1}
                else
                  {queue, dirs_count}
                end

              process_dir_entries(
                rest,
                dir,
                depth,
                next_queue,
                files_count,
                next_dirs_count,
                entries_count,
                files,
                limits
              )

            _ ->
              process_dir_entries(
                rest,
                dir,
                depth,
                queue,
                files_count,
                dirs_count,
                entries_count,
                files,
                limits
              )
          end

        {:error, _} ->
          process_dir_entries(
            rest,
            dir,
            depth,
            queue,
            files_count,
            dirs_count,
            entries_count,
            files,
            limits
          )
      end
    end
  end

  defp sort_dir_entries(raw_names) do
    {valid, invalid_count} =
      Enum.reduce(raw_names, {[], 0}, fn raw_name, {acc, bad} ->
        case decode_entry_name(raw_name) do
          {:ok, name} -> {[name | acc], bad}
          :error -> {acc, bad + 1}
        end
      end)

    {Enum.sort(valid), invalid_count}
  end

  defp decode_entry_name(name) when is_binary(name) do
    if String.valid?(name), do: {:ok, name}, else: :error
  end

  defp decode_entry_name(name) when is_list(name) do
    case :unicode.characters_to_binary(name) do
      bin when is_binary(bin) ->
        if String.valid?(bin), do: {:ok, bin}, else: :error

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp decode_entry_name(_), do: :error

  defp scan(files, regex, base, opts) do
    include = glob_list(Keyword.get(opts, :include))
    exclude = glob_list(Keyword.get(opts, :exclude))

    # Pre-filter by glob and known binary extensions in pure Elixir before
    # touching the filesystem at all.
    candidates =
      Enum.filter(files, fn path ->
        included?(path, base, include, exclude) and not binary_extension?(path)
      end)

    candidates
    |> Task.async_stream(
      fn path ->
        if scannable_file?(path) do
          scan_file(path, regex, base)
        else
          []
        end
      end,
      ordered: false,
      timeout: 30_000,
      max_concurrency: min(System.schedulers_online(), @max_concurrency)
    )
    |> Enum.flat_map(fn
      {:ok, matches} -> matches
      _ -> []
    end)
  end

  # Use `:prim_file` directly so grep runs on dirty I/O schedulers and never
  # contends with the single global `:file_server_2` GenServer used by
  # conversation transcripts, metadata, and TUI snapshots.
  defp regular_no_symlink?(path) do
    case :prim_file.read_link_info(path) do
      {:ok, file_info} -> elem(file_info, 2) == :regular
      _ -> false
    end
  end

  defp directory_no_symlink?(path) do
    case :prim_file.read_link_info(path) do
      {:ok, file_info} -> elem(file_info, 2) == :directory
      _ -> false
    end
  end

  defp scannable_file?(path) do
    case :prim_file.read_link_info(path) do
      {:ok, file_info} ->
        elem(file_info, 2) == :regular and elem(file_info, 1) <= @max_file_bytes

      _ ->
        false
    end
  end

  defp binary_extension?(path) do
    ext = path |> Path.extname() |> String.downcase()
    ext != "" and MapSet.member?(@binary_extensions, ext)
  end

  defp scan_file(path, regex, base) do
    case :prim_file.read_file(path) do
      {:ok, contents} ->
        # Binary files (base64, images, archives) are junk; a null byte is a
        # reliable cheap signal and skipping them mirrors grep -I.
        if String.contains?(contents, <<0>>) do
          []
        else
          contents
          |> String.split("\n")
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {line, number} ->
            if Regex.match?(regex, line) do
              [%{path: Path.relative_to(path, base), line: number, text: line}]
            else
              []
            end
          end)
        end

      _ ->
        []
    end
  end

  defp included?(path, base, include, exclude) do
    rel = Path.relative_to(path, base)
    included = include == [] or Enum.any?(include, &match_glob?(&1, rel))
    excluded = Enum.any?(exclude, &match_glob?(&1, rel))
    included and not excluded
  end

  # Globs with a "/" match the relative path; plain basename globs like
  # "*.ex" match the basename, so "server/lib/*.ex" and "*.go" both work.
  defp match_glob?(glob, rel) do
    text = if String.contains?(glob, "/"), do: rel, else: Path.basename(rel)
    Regex.match?(glob_regex(glob), text)
  end

  defp glob_regex(glob) do
    glob
    |> escape_glob()
    |> then(&("^" <> &1 <> "$"))
    |> Regex.compile!()
  end

  defp escape_glob(source) do
    source
    |> String.replace("\\", "\\\\")
    |> String.replace(".", "\\.")
    |> String.replace("+", "\\+")
    |> String.replace("^", "\\^")
    |> String.replace("$", "\\$")
    |> String.replace("{", "\\{")
    |> String.replace("}", "\\}")
    |> String.replace("(", "\\(")
    |> String.replace(")", "\\)")
    |> String.replace("|", "\\|")
    |> String.replace("[", "\\[")
    |> String.replace("]", "\\]")
    |> String.replace("*", ".*")
    |> String.replace("?", ".")
  end

  defp glob_list(nil), do: []
  defp glob_list(list) when is_list(list), do: Enum.map(list, &to_string/1)

  defp glob_list(str) when is_binary(str) do
    str |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp maybe_limit(matches, limit) when is_integer(limit) and limit > 0,
    do: Enum.take(matches, limit)

  defp maybe_limit(matches, _), do: matches
end
