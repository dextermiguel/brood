defmodule Brood.Server.Grep do
  @moduledoc false

  # Directories a non-git sweep never descends into: the same junk the normal
  # build produces and .gitignore would exclude in a real work tree.
  @junk_dirs ~w(.git _build deps node_modules dist release-dist tmp .elixir_ls)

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
  tree a recursive walk skips the common build/vendor directories.

  Matches are `%{path, line, text}` with `path` relative to `base`.
  """
  def list_files(project_root) when is_binary(project_root) and project_root != "" do
    base = Path.expand(project_root)

    enumerate(base)
    |> Enum.filter(&regular_file?/1)
    |> Enum.map(&Path.relative_to(&1, base))
    |> Enum.reject(&(&1 == "" or ".." in Path.split(&1)))
    |> Enum.sort()
  end

  def list_files(_), do: []

  def run(pattern, opts, project_root) when is_list(opts) and is_binary(project_root) do
    base = resolve_base(Keyword.get(opts, :cd, project_root), project_root)

    with {:ok, regex} <- compile(pattern, Keyword.get(opts, :i, false)),
         files <- enumerate(base),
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

  defp enumerate(base) do
    case git_files(base) do
      {:ok, files} -> files
      :error -> walk(base)
    end
  end

  defp git_files(base) do
    with {_root, 0} <-
           System.cmd("git", ["-C", base, "rev-parse", "--show-toplevel"], stderr_to_stdout: true),
         {out, 0} <-
           System.cmd("git", [
             "-C",
             base,
             "ls-files",
             "-z",
             "--cached",
             "--others",
             "--exclude-standard"
           ]) do
      # `git -C base ls-files` emits paths relative to `base` (not the repo
      # toplevel), so joining against `base` works for both repo roots and
      # subdirectories (and symlinked mount prefixes).
      files =
        out
        |> String.split("\0", trim: true)
        |> Enum.map(&Path.join(base, &1))
        |> Enum.filter(&under?(&1, base))

      {:ok, files}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp under?(path, base) do
    rel = Path.relative_to(path, base)
    rel != path and ".." not in Path.split(rel)
  end

  defp walk(base) do
    Path.join(base, "**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&regular_file?/1)
    |> Enum.reject(&junk_dir?(&1, base))
    |> Enum.sort()
  end

  # Junk filtering must only consider directory segments *inside* the swept
  # base. Judging absolute ancestors made every sweep under /tmp (or any base
  # with a "tmp"/"deps"/"dist" segment above it) reject every file.
  defp junk_dir?(path, base) do
    path
    |> Path.relative_to(base)
    |> junk_path?()
  end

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
  defp regular_file?(path) do
    case :prim_file.read_file_info(path) do
      {:ok, file_info} -> elem(file_info, 2) == :regular
      _ -> false
    end
  end

  defp scannable_file?(path) do
    case :prim_file.read_file_info(path) do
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
