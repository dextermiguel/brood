defmodule Brood.Server.WorktreeStats do
  @moduledoc false

  require Logger

  alias Brood.Server.{AgentMetadata, Mutations, Paths, WorktreeDiff}

  @doc """
  Capture everything needed to describe one eval's worktree changes: the cheap
  per-file line counts behind the summary, plus a git tree snapshot that later
  yields the unified diff content.
  """
  def capture(root \\ Paths.agent_project_root()) do
    %{root: root, files: snapshot(root), tree: WorktreeDiff.tree(root)}
  end

  @doc """
  Summarize and diff the worktree changes between two `capture/1` results.

  Counts always survive; the diff degrades to `[]` when git is unavailable, so a
  non-git project keeps behaving exactly as it did before.
  """
  def changes(%{tree: same}, %{tree: same}) when is_binary(same) do
    %{files_changed: 0, lines_changed: 0, diff: []}
  end

  def changes(%{tree: before_tree} = before, %{tree: current_tree})
      when is_binary(before_tree) and is_binary(current_tree) do
    diff = WorktreeDiff.between(before.root, before_tree, current_tree)
    lines_changed = Enum.reduce(diff, 0, fn entry, acc -> acc + entry.added + entry.removed end)
    %{files_changed: length(diff), lines_changed: lines_changed, diff: diff}
  end

  def changes(before, current) do
    summary = delta(before.files, current.files)
    diff = stat_diff(before.files, current.files)
    Map.put(summary, :diff, diff)
  end

  @doc "Capture the line-level state of files currently changed from HEAD."
  def snapshot(root \\ Paths.agent_project_root()) do
    tracked = git_numstat(root)

    Enum.reduce(git_untracked(root), tracked, fn path, stats ->
      Map.put(stats, path, {line_count(Path.join(root, path)), 0})
    end)
  end

  @doc "Summarize worktree changes made between two snapshots."
  def delta(before, current) do
    changed =
      Map.keys(before)
      |> Kernel.++(Map.keys(current))
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(before, &1, {0, 0}) != Map.get(current, &1, {0, 0})))

    lines_changed =
      Enum.reduce(changed, 0, fn path, total ->
        {before_added, before_removed} = Map.get(before, path, {0, 0})
        {after_added, after_removed} = Map.get(current, path, {0, 0})

        total + abs(after_added - before_added) + abs(after_removed - before_removed)
      end)

    %{files_changed: length(changed), lines_changed: lines_changed}
  end

  @doc """
  Record each file in `stats.diff` to the mutations index for the current agent.

  `eval_id` is shared by every file from one capture window. A missing
  `brood_agent_id` is a bug: log and skip rather than store a nil actor.
  """
  def attribute_changes(worktree_root, stats, eval_id)
      when is_binary(worktree_root) and is_map(stats) and is_binary(eval_id) do
    case Process.get(:brood_agent_id) do
      nil ->
        if stats.diff != [] do
          Logger.warning("skipping mutation attribution: brood_agent_id is nil")
        end

        :ok

      actor_id ->
        project_root = attribution_project_root(actor_id)
        parent_id = AgentMetadata.load(actor_id)[:parent_id]
        ts_us = System.system_time(:microsecond)

        Enum.each(stats.diff, fn entry ->
          Mutations.record(project_root, %{
            ts_us: ts_us,
            actor_kind: "agent",
            actor_id: actor_id,
            parent_id: parent_id,
            eval_id: eval_id,
            path: entry.path,
            op: op(entry),
            old_path: old_path(entry),
            lines_added: entry.added,
            lines_removed: entry.removed,
            patch: entry.patch,
            worktree_root: worktree_root
          })
        end)
    end
  end

  defp attribution_project_root(actor_id) do
    case AgentMetadata.load(actor_id)[:project_root] do
      root when is_binary(root) and root != "" -> root
      _ -> Paths.project_root()
    end
  end

  defp op(%{status: "deleted"}), do: "delete"
  defp op(%{status: "renamed"}), do: "rename"
  defp op(_entry), do: "write"

  defp old_path(%{status: "renamed", patch: patch}) when is_binary(patch) do
    patch
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, "rename from ") do
        String.replace_prefix(line, "rename from ", "")
      end
    end)
  end

  defp old_path(_entry), do: nil

  # Fallback when git tree snapshots are unavailable: derive directional +/-
  # counts so removing an untracked file or reverting added lines reports as
  # removals rather than bogus additions.
  defp stat_diff(before, current) do
    (Map.keys(before) ++ Map.keys(current))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn path ->
      {before_added, before_removed} = Map.get(before, path, {0, 0})
      {after_added, after_removed} = Map.get(current, path, {0, 0})
      added = max(after_added - before_added, 0) + max(before_removed - after_removed, 0)
      removed = max(after_removed - before_removed, 0) + max(before_added - after_added, 0)

      if added == 0 and removed == 0 do
        []
      else
        [
          %{
            path: path,
            status: "modified",
            added: added,
            removed: removed,
            patch: "",
            truncated: false
          }
        ]
      end
    end)
  end

  defp git_numstat(root) do
    case git_cmd(root, ["diff", "--numstat", "HEAD", "--"]) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.reduce(%{}, fn row, stats ->
          case String.split(row, "\t", parts: 3) do
            [added, removed, path] ->
              Map.put(stats, path, {parse_count(added), parse_count(removed)})

            _ ->
              stats
          end
        end)

      _ ->
        %{}
    end
  end

  defp git_untracked(root) do
    case git_cmd(root, ["ls-files", "--others", "--exclude-standard", "-z"]) do
      {output, 0} -> String.split(output, <<0>>, trim: true)
      _ -> []
    end
  end

  # Mirror WorktreeDiff.git/3: a missing git binary raises :enoent from
  # System.cmd, and Harbor/TB task images often ship without git. Stats must
  # degrade rather than abort the eval before user code runs.
  defp git_cmd(root, args) do
    System.cmd("git", args, cd: root, stderr_to_stdout: true)
  rescue
    _ -> {"", 1}
  end

  defp parse_count("-"), do: 0
  defp parse_count(value), do: String.to_integer(value)

  defp line_count(path) do
    case File.read(path) do
      {:ok, ""} ->
        0

      {:ok, contents} ->
        newline_count = length(:binary.matches(contents, "\n"))
        newline_count + if(String.ends_with?(contents, "\n"), do: 0, else: 1)

      _ ->
        0
    end
  end
end
