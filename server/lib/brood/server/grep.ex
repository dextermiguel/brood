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

  # Cap concurrent file work so a sweep over a large repo never saturates CPU.
  @max_concurrency 8
  @scan_chunk 64
  @stat_chunk 512

  @walk_options [:max_files, :max_dirs, :max_entries, :max_depth]
  @options [:cd, :path, :i, :include, :exclude, :limit]
  @option_aliases %{case_insensitive: :i, max_results: :limit}

  @doc """
  Lists eligible regular files under `project_root` as sorted relative paths.

  In a git work tree the file set is exactly
  `git ls-files --cached --others --exclude-standard` (tracked plus
  untracked-not-ignored), so .gitignore rules at any depth, .git/info/exclude,
  and global excludes all apply for free. Outside a git tree a bounded BFS walk
  skips symlinks and the common build/vendor directories.
  """
  def list_files(project_root, opts \\ [])

  def list_files(project_root, opts)
      when is_binary(project_root) and project_root != "" and is_list(opts) do
    base = Path.expand(project_root)

    case git_files(base) do
      {:ok, files} -> files |> reject_unreal(base) |> Enum.sort()
      :error -> walk(base, opts)
    end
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
      prefix = if rel == "", do: "", else: rel <> "/"

      case git_files(base, if(rel == "", do: [], else: [rel])) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.starts_with?(&1, prefix))
          |> reject_unreal(base)
          |> Enum.sort()

        :error ->
          if valid_nongit_dir?(base, rel) do
            base |> Path.join(rel) |> walk(opts) |> Enum.map(&(prefix <> &1))
          else
            []
          end
      end
    else
      :error -> []
    end
  end

  def list_files_in(_, _, _), do: []

  @doc """
  Sweeps the project (or `:cd`) for the pattern, over the same file set as
  `list_files/2`. `:path` narrows the sweep to files or directories.

  Matches are `%{path, line, text}` with `path` relative to the base.
  """
  def run(pattern, opts, project_root) when is_list(opts) and is_binary(project_root) do
    with {:ok, opts} <- normalize_options(opts),
         {:ok, regex} <- compile(pattern, Keyword.get(opts, :i, false)),
         base = resolve_base(Keyword.get(opts, :cd), project_root),
         {:ok, targets} <- targets(base, Keyword.get(opts, :path)) do
      {:ok, scan(targets, regex, base, opts)}
    end
  end

  # An option that is silently dropped widens the sweep to the whole repo, so
  # anything unrecognized is an error rather than a slow, wrong answer.
  defp normalize_options(opts) do
    opts = Enum.map(opts, fn {key, value} -> {Map.get(@option_aliases, key, key), value} end)

    case Enum.uniq(Keyword.keys(opts)) -- (@options ++ @walk_options) do
      [] -> {:ok, opts}
      unknown -> {:error, {:unknown_options, unknown, supported: @options}}
    end
  end

  defp resolve_base(nil, project_root), do: Path.expand(project_root)
  defp resolve_base(path, project_root), do: Path.expand(path, project_root)

  defp targets(base, path) when path in [nil, []], do: {:ok, [{:dir, base}]}

  defp targets(base, paths) do
    paths
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
      full = Path.expand(path, base)

      case file_type(:prim_file.read_file_info(full)) do
        :directory -> {:cont, {:ok, [{:dir, full} | acc]}}
        :regular -> {:cont, {:ok, [{:file, full} | acc]}}
        _ -> {:halt, {:error, {:path_not_found, path}}}
      end
    end)
    |> case do
      {:ok, targets} -> {:ok, targets |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp compile(%Regex{} = regex, insensitive?) do
    opts = Regex.opts(regex)
    opts = if insensitive?, do: Enum.uniq([:caseless | opts]), else: opts
    {:ok, Regex.compile!(Regex.source(regex), opts)}
  rescue
    error -> {:error, {:invalid_pattern, Exception.message(error)}}
  end

  defp compile(pattern, insensitive?) when is_binary(pattern) do
    case Regex.compile(pattern, if(insensitive?, do: [:caseless], else: [])) do
      {:ok, regex} -> {:ok, regex}
      {:error, reason} -> {:error, {:invalid_pattern, reason}}
    end
  end

  # Paths come back relative to `base` and unverified: the index can name files
  # that were deleted or replaced by symlinks. Callers stat what they keep, so
  # a filtered sweep never pays for the files it filtered out.
  defp git_files(base, pathspecs \\ []) do
    ls_args =
      ["-C", base, "ls-files", "-z", "--cached", "--others", "--exclude-standard"] ++
        if(pathspecs == [], do: [], else: ["--" | pathspecs])

    with {_root, 0} <-
           System.cmd("git", ["-C", base, "rev-parse", "--show-toplevel"],
             stderr_to_stdout: true,
             env: @git_env
           ),
         {out, 0} <- System.cmd("git", ls_args, env: @git_env) do
      {:ok, out |> String.split("\0", trim: true) |> Enum.filter(&String.valid?/1)}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp reject_unreal(files, base) do
    files
    |> Enum.chunk_every(@stat_chunk)
    |> parallel(fn chunk ->
      {kept, _dirs} =
        Enum.flat_map_reduce(chunk, %{"" => true}, fn rel, dirs ->
          {real?, dirs} = real_parent?(base, rel, dirs)
          {if(real? and regular_no_symlink?(Path.join(base, rel)), do: [rel], else: []), dirs}
        end)

      kept
    end)
    |> Enum.to_list()
  end

  # Whether every directory between `base` and `rel` is a real directory, so a
  # tracked directory swapped for a symlink cannot lead a sweep out of the tree.
  defp real_parent?(base, rel, dirs), do: real_dir?(base, elem(split_path(rel), 0), dirs)

  defp real_dir?(base, dir, dirs) do
    case dirs do
      %{^dir => real?} ->
        {real?, dirs}

      _ ->
        {parent_real?, dirs} = real_parent?(base, dir, dirs)
        real? = parent_real? and directory_no_symlink?(Path.join(base, dir))
        {real?, Map.put(dirs, dir, real?)}
    end
  end

  # `Path.dirname/1` and `Path.basename/1` normalize as they go, which dominates
  # a sweep over hundreds of thousands of already-normal git paths.
  defp split_path(path) do
    case :binary.matches(path, "/") do
      [] ->
        {"", path}

      slashes ->
        {at, 1} = List.last(slashes)
        {binary_part(path, 0, at), binary_part(path, at + 1, byte_size(path) - at - 1)}
    end
  end

  defp parallel(chunks, fun) do
    chunks
    |> Task.async_stream(fun,
      ordered: true,
      timeout: :infinity,
      max_concurrency: min(System.schedulers_online(), @max_concurrency)
    )
    |> Stream.flat_map(fn {:ok, results} -> results end)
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

  defp valid_nongit_dir?(base, rel) do
    segments = Path.split(rel)

    not Enum.any?(segments, &(&1 in @junk_dirs)) and
      elem(real_dir?(base, rel, %{"" => true}), 0)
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
    |> Enum.map(&Path.relative_to(&1, base))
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

  defp scan(targets, regex, base, opts) do
    include = compile_globs(Keyword.get(opts, :include))
    exclude = compile_globs(Keyword.get(opts, :exclude))
    matcher = {regex, prefilter(regex)}

    targets
    |> Enum.flat_map(&target_chunks(&1, base, include, opts))
    |> parallel(fn {root, prefix, files} ->
      {matches, _dirs} =
        Enum.flat_map_reduce(files, %{"" => true}, fn rel, dirs ->
          shown = prefix <> rel

          if included?(shown, include, exclude) and not binary_extension?(rel) do
            {real?, dirs} = real_parent?(root, rel, dirs)
            {if(real?, do: scan_file(Path.join(root, rel), shown, matcher), else: []), dirs}
          else
            {[], dirs}
          end
        end)

      matches
    end)
    |> dedupe(targets)
    |> take(Keyword.get(opts, :limit))
  end

  defp target_chunks({:file, path}, base, _include, _opts) do
    {dir, name} = split_path(path)
    [{dir, shown_prefix(dir, base), [name]}]
  end

  defp target_chunks({:dir, dir}, base, include, opts) do
    prefix = shown_prefix(dir, base)
    pathspecs = if prefix == "", do: glob_dirs(include), else: []

    files =
      case git_files(dir, pathspecs) do
        {:ok, files} -> files
        :error -> walk(dir, opts)
      end

    files |> Enum.chunk_every(@scan_chunk) |> Enum.map(&{dir, prefix, &1})
  end

  # Matches under the base are reported relative to it; a `:path` elsewhere
  # keeps its absolute path so the result can still be opened.
  defp shown_prefix(base, base), do: ""
  defp shown_prefix(dir, base), do: Path.relative_to(dir, base) <> "/"

  defp dedupe(matches, [_]), do: matches
  defp dedupe(matches, _targets), do: Stream.uniq_by(matches, &{&1.path, &1.line})

  defp take(matches, limit) when is_integer(limit) and limit > 0, do: Enum.take(matches, limit)
  defp take(matches, _limit), do: Enum.to_list(matches)

  # Use `:prim_file` directly so grep runs on dirty I/O schedulers and never
  # contends with the single global `:file_server_2` GenServer used by
  # conversation transcripts, metadata, and TUI snapshots.
  defp regular_no_symlink?(path), do: file_type(:prim_file.read_link_info(path)) == :regular
  defp directory_no_symlink?(path), do: file_type(:prim_file.read_link_info(path)) == :directory

  defp file_type({:ok, file_info}), do: elem(file_info, 2)
  defp file_type(_), do: nil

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

  defp scan_file(path, shown, {regex, prefilter}) do
    # Binary files (base64, images, archives) are junk; a null byte is a
    # reliable cheap signal and skipping them mirrors grep -I.
    with true <- scannable_file?(path),
         {:ok, contents} <- :prim_file.read_file(path),
         :nomatch <- :binary.match(contents, <<0>>),
         true <- may_match?(contents, prefilter) do
      matching_lines(contents, shown, regex)
    else
      _ -> []
    end
  end

  defp matching_lines(contents, shown, regex) do
    unicode? = :unicode in Regex.opts(regex)

    # Copies, because a slice would pin the whole file for as long as the
    # caller holds the match.
    for {line, number} <- contents |> lines() |> Enum.with_index(1),
        not unicode? or String.valid?(line),
        Regex.match?(regex, line) do
      %{path: :binary.copy(shown), line: number, text: :binary.copy(line)}
    end
  end

  defp lines(contents) do
    contents
    |> String.replace_suffix("\n", "")
    |> :binary.split("\n", [:global])
  end

  defp may_match?(_contents, nil), do: true

  # A regex that gives up (match limit) has not ruled the file out.
  defp may_match?(contents, prefilter),
    do: :re.run(contents, prefilter, [:report_errors, {:capture, :none}]) != :nomatch

  # Running the regex once over a whole file is far cheaper than splitting it
  # into lines, and almost no file matches. That is only sound when a match
  # within one line is also a match within the file, so patterns that can tell
  # the difference (lookarounds, atomic groups, absolute anchors) return nil and
  # take the per-line path, as do classes that could run across the whole file.
  defp prefilter(regex) do
    source = Regex.source(regex)
    opts = Regex.opts(regex)

    line_bound? =
      Regex.match?(
        ~r/\(\?(?!:|i\))|\(\*|[*+?}]\+|\\[AzZGRXQWDHP]|\[\^\]|\[:\^|\\s\\S|\\S\\s/,
        source
      )

    if opts -- [:caseless, :multiline, :dotall] == [] and not line_bound? do
      # Lines never contain "\n", so excluding it from negated classes changes
      # nothing except stopping them from running past the end of the line.
      source = Regex.replace(~r/\\.|\[\^/s, source, &if(&1 == "[^", do: "[^\\n", else: &1))

      case :re.compile(source, [:multiline | opts -- [:multiline, :dotall]]) do
        {:ok, compiled} -> compiled
        {:error, _} -> nil
      end
    end
  end

  defp included?(path, include, exclude) do
    (include == [] or Enum.any?(include, &glob_match?(&1, path))) and
      not Enum.any?(exclude, &glob_match?(&1, path))
  end

  defp glob_match?(%{on: :path, regex: regex}, path), do: Regex.match?(regex, path)

  defp glob_match?(%{on: :basename, regex: regex}, path),
    do: Regex.match?(regex, elem(split_path(path), 1))

  # Globs with a "/" match the relative path; plain basename globs like
  # "*.ex" match the basename, so "server/lib/*.ex" and "*.go" both work.
  defp compile_globs(globs) do
    for glob <- glob_list(globs) do
      %{
        glob: glob,
        on: if(String.contains?(glob, "/"), do: :path, else: :basename),
        regex: Regex.compile!("\\A(?:" <> glob_source(glob) <> ")\\z", "s")
      }
    end
  end

  defp glob_source(""), do: ""
  defp glob_source("**/" <> rest), do: "(?:.*/)?" <> glob_source(rest)
  defp glob_source("**" <> rest), do: ".*" <> glob_source(rest)
  defp glob_source("*" <> rest), do: ".*" <> glob_source(rest)
  defp glob_source("?" <> rest), do: "." <> glob_source(rest)

  defp glob_source("{" <> rest) do
    with [inner, rest] <- :binary.split(rest, "}"),
         false <- String.contains?(inner, "{") do
      alternatives = inner |> String.split(",") |> Enum.map_join("|", &glob_source/1)
      "(?:" <> alternatives <> ")" <> glob_source(rest)
    else
      _ -> "\\{" <> glob_source(rest)
    end
  end

  defp glob_source(<<char::utf8, rest::binary>>),
    do: Regex.escape(<<char::utf8>>) <> glob_source(rest)

  # When every include glob starts with a literal directory, git only has to
  # enumerate those directories.
  defp glob_dirs(include) do
    dirs = Enum.map(include, &literal_dir(&1.glob))
    if "" in dirs, do: [], else: Enum.uniq(dirs)
  end

  defp literal_dir(glob) do
    segments =
      glob
      |> String.split("/")
      |> Enum.drop(-1)
      |> Enum.take_while(&(not String.contains?(&1, ["*", "?", "{"])))

    if Enum.any?(segments, &(&1 in ["", ".", ".."])), do: "", else: Enum.join(segments, "/")
  end

  defp glob_list(nil), do: []
  defp glob_list(list) when is_list(list), do: Enum.map(list, &to_string/1)

  # Splits on commas, except those inside a "{a,b}" group.
  defp glob_list(str) when is_binary(str) do
    ~r/(?:\{[^{}]*\}|[^,])+/
    |> Regex.scan(str)
    |> Enum.map(fn [glob] -> String.trim(glob) end)
    |> Enum.reject(&(&1 == ""))
  end
end
