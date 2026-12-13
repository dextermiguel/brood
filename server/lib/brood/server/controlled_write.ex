defmodule Brood.Server.ControlledWrite do
  @moduledoc """
  Direct per-path mutation tracking for REPL evals whose AST contains only
  read-only operations and controlled file writes (`Brood.edit/3,4`,
  `File.write/2,3`, `File.write!/2,3`, `File.rm/1`, `File.rm!/1`,
  `File.mkdir_p/1`, `File.mkdir_p!/1`).

  Captures pre-images right before the first mutation of each touched path and
  computes unified diffs directly via `WorktreeDiff.diff_contents/3`, avoiding
  repo-wide `git status` scans on controlled edits.
  """

  require Logger

  alias Brood.Server.{Paths, ProjectFiles, WorktreeDiff, WorktreeStats}

  @tracker_key :brood_controlled_write_tracker
  @max_text_bytes 262_144
  @binary_probe_bytes 8_192

  @doc """
  Run `fun` with controlled-write tracking active for `root`, returning
  `{result, stats}` where `stats` matches `WorktreeStats.changes/2`.
  """
  def track(root, fun) when is_binary(root) and is_function(fun, 0) do
    norm_root = Paths.normalize_root(root) || Path.expand(root)
    Process.put(@tracker_key, %{root: root, norm_root: norm_root, touched: %{}})

    try do
      result = fun.()
      stats = build_stats(Process.get(@tracker_key))
      {result, stats}
    after
      Process.delete(@tracker_key)
    end
  end

  @doc """
  Record the pre-image of `path` if controlled-write tracking is active in the
  current process and `path` lies inside the tracked worktree root.
  """
  def record_preimage(path, opts \\ []) do
    case Process.get(@tracker_key) do
      nil ->
        :ok

      tracker ->
        follow_leaf? = Keyword.get(opts, :follow_leaf, true)
        known_bytes = Keyword.get(opts, :known_bytes)

        with {:ok, path_str} <- path_to_string(path),
             {:ok, rel_path, disk_path} <- resolve_tracked_path(path_str, tracker, follow_leaf?) do
          cond do
            Map.has_key?(tracker.touched, rel_path) ->
              :ok

            ProjectFiles.cached_git_membership(tracker.root, rel_path) == {:hit, {:git, false}} ->
              :ok

            true ->
              pre_state =
                if is_binary(known_bytes) do
                  classify_bytes(known_bytes)
                else
                  WorktreeStats.read_path_state(disk_path)
                end

              Process.put(@tracker_key, %{
                tracker
                | touched: Map.put(tracker.touched, rel_path, pre_state)
              })

              :ok
          end
        else
          _ -> :ok
        end
    end
  end

  def brood_edit(path, needle, replacement, opts \\ []) do
    Brood.edit(path, needle, replacement, opts)
  end

  def file_write(path, content, modes \\ []) do
    record_preimage(path, follow_leaf: true)
    File.write(path, content, modes)
  end

  def file_write!(path, content, modes \\ []) do
    record_preimage(path, follow_leaf: true)
    File.write!(path, content, modes)
  end

  def file_rm(path) do
    record_preimage(path, follow_leaf: false)
    File.rm(path)
  end

  def file_rm!(path) do
    record_preimage(path, follow_leaf: false)
    File.rm!(path)
  end

  def file_mkdir_p(path), do: File.mkdir_p(path)
  def file_mkdir_p!(path), do: File.mkdir_p!(path)

  defp build_stats(%{touched: touched}) when map_size(touched) == 0 do
    %{files_changed: 0, lines_changed: 0, diff: []}
  end

  defp build_stats(%{root: root, touched: touched}) do
    {kept_paths, incomplete?, timed_out?} = filter_ignored_paths(root, Map.keys(touched))

    diff =
      kept_paths
      |> Enum.sort()
      |> Enum.flat_map(fn rel_path ->
        pre_state = Map.fetch!(touched, rel_path)
        post_state = WorktreeStats.read_path_state(Path.join(root, rel_path))

        case WorktreeDiff.diff_contents(rel_path, pre_state, post_state) do
          nil -> []
          entry -> [entry]
        end
      end)
      |> WorktreeDiff.cap_diff()

    lines_changed = Enum.reduce(diff, 0, fn entry, acc -> acc + entry.added + entry.removed end)
    stats = %{files_changed: length(diff), lines_changed: lines_changed, diff: diff}

    cond do
      timed_out? -> Map.merge(stats, %{incomplete: true, timed_out: true})
      incomplete? -> Map.put(stats, :incomplete, true)
      true -> stats
    end
  end

  defp build_stats(_), do: %{files_changed: 0, lines_changed: 0, diff: []}

  # Filter out gitignored untracked paths before diffing or recording to
  # `mutations.db` so ignored secrets (e.g. `.env`) and build artifacts never
  # leak into diffs or attribution history. Tracked files matching `.gitignore`
  # remain tracked (standard `git check-ignore` without `--no-index`).
  defp filter_ignored_paths(root, paths) do
    {kept, uncached} =
      Enum.reduce(paths, {[], []}, fn rel_path, {keep_acc, miss_acc} ->
        case ProjectFiles.cached_git_membership(root, rel_path) do
          :not_git -> {[rel_path | keep_acc], miss_acc}
          {:hit, :not_git} -> {[rel_path | keep_acc], miss_acc}
          {:hit, {:git, true}} -> {[rel_path | keep_acc], miss_acc}
          {:hit, {:git, false}} -> {keep_acc, miss_acc}
          :miss -> {keep_acc, [rel_path | miss_acc]}
        end
      end)

    case uncached do
      [] ->
        {kept, false, false}

      to_check ->
        case WorktreeStats.git_check_ignore(root, Enum.reverse(to_check)) do
          {:ok, ignored_set} ->
            unignored = Enum.reject(to_check, &MapSet.member?(ignored_set, &1))
            {kept ++ unignored, false, false}

          {:partial, ignored_set, errored_set} ->
            Logger.warning(
              "ControlledWrite git check-ignore failed for #{MapSet.size(errored_set)} path(s) in #{inspect(root)}; excluding uncertain paths from diff/attribution"
            )

            unignored =
              Enum.reject(to_check, fn p ->
                MapSet.member?(ignored_set, p) or MapSet.member?(errored_set, p)
              end)

            {kept ++ unignored, true, false}

          :not_git ->
            {kept ++ to_check, false, false}

          :timeout ->
            Logger.warning(
              "ControlledWrite git check-ignore timed out for #{inspect(root)}; skipping uncertain paths from diff/attribution"
            )

            {kept, true, true}

          :error ->
            Logger.warning(
              "ControlledWrite git check-ignore failed for #{inspect(root)}; skipping uncertain paths from diff/attribution"
            )

            {kept, true, false}
        end
    end
  end

  defp path_to_string(path) when is_binary(path), do: {:ok, path}

  defp path_to_string(path) do
    {:ok, IO.chardata_to_string(path)}
  rescue
    _ -> :error
  end

  defp resolve_tracked_path(path_str, %{norm_root: norm_root}, follow_leaf?) do
    expanded = Path.expand(path_str)

    normalized =
      if follow_leaf? do
        Paths.normalize_root(expanded)
      else
        parent_norm = Paths.normalize_root(Path.dirname(expanded))
        if is_binary(parent_norm), do: Path.join(parent_norm, Path.basename(expanded)), else: nil
      end

    with true <- is_binary(normalized),
         {:ok, rel_path} <- relative_inside(normalized, norm_root),
         false <- git_metadata_path?(rel_path) do
      {:ok, rel_path, normalized}
    else
      _ -> :outside
    end
  end

  defp relative_inside(path, "/"), do: {:ok, String.trim_leading(path, "/")}

  defp relative_inside(path, base) do
    prefix = base <> "/"

    if String.starts_with?(path, prefix) do
      {:ok, String.replace_prefix(path, prefix, "")}
    else
      :outside
    end
  end

  defp git_metadata_path?(rel_path) do
    ".git" in Path.split(rel_path)
  end

  defp classify_bytes(bin) when byte_size(bin) > @max_text_bytes, do: :binary

  defp classify_bytes(bin) do
    probe = binary_part(bin, 0, min(byte_size(bin), @binary_probe_bytes))
    if :binary.match(probe, <<0>>) != :nomatch, do: :binary, else: {:text, bin}
  end
end
