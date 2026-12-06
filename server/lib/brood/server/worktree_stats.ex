defmodule Brood.Server.WorktreeStats do
  @moduledoc false

  require Logger

  alias Brood.Server.{AgentMetadata, Mutations, Paths, WorktreeDiff}

  # Cap per-file and total pre-image reads so large binaries (videos, game
  # assets, build artifacts) never get read into RAM or hashed into .git/objects.
  @max_text_bytes 262_144
  @binary_probe_bytes 8_192
  @max_dirty_preimage_files 256
  @max_dirty_preimage_bytes 8_388_608
  @untracked_eager_threshold 200
  @recent_untracked_window_s 600
  @max_untracked_preimage_files 100
  @max_untracked_preimage_bytes 4_194_304

  @doc """
  Capture a lightweight worktree snapshot without running `git add -A` or
  writing objects into `.git/objects`.

  Uses one `git status --porcelain=v1 -z -uall` scan plus `File.lstat`
  fingerprints, reading small text pre-images only for dirty tracked files and
  small/recent untracked files so large untracked binaries are never hashed.
  """
  def capture(root \\ Paths.agent_project_root()) do
    case git_status_porcelain(root) do
      {:ok, raw_entries} ->
        head = git_head(root)
        {entries, pre_images} = build_capture_state(root, raw_entries)

        %{
          root: root,
          mode: :porcelain,
          head: head,
          entries: entries,
          pre_images: pre_images,
          files: %{},
          tree: :porcelain
        }

      :error ->
        %{root: root, files: %{}, tree: nil}
    end
  end

  @doc """
  Summarize and diff the worktree changes between two `capture/1` results.

  Counts always survive; the diff degrades to `[]` when git is unavailable, so a
  non-git project keeps behaving exactly as it did before.
  """
  def changes(%{mode: :porcelain} = before, %{mode: :porcelain} = current) do
    if before.head == current.head and before.entries == current.entries do
      %{files_changed: 0, lines_changed: 0, diff: []}
    else
      diff = compute_porcelain_diff(before, current)
      lines_changed = Enum.reduce(diff, 0, fn entry, acc -> acc + entry.added + entry.removed end)
      %{files_changed: length(diff), lines_changed: lines_changed, diff: diff}
    end
  end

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

  # --- Lightweight porcelain capture & targeted diffing ---

  defp git_status_porcelain(root) do
    case git_cmd(root, ["status", "--porcelain=v1", "-z", "-uall"]) do
      {output, 0} -> {:ok, parse_porcelain_z(String.split(output, <<0>>), [])}
      _ -> :error
    end
  end

  defp parse_porcelain_z([], acc), do: Enum.reverse(acc)
  defp parse_porcelain_z(["" | rest], acc), do: parse_porcelain_z(rest, acc)

  defp parse_porcelain_z([entry | rest], acc) when byte_size(entry) >= 4 do
    <<x::binary-size(1), y::binary-size(1), " ", path::binary>> = entry
    xy = x <> y

    if x in ["R", "C"] do
      case rest do
        [orig_path | tail] ->
          parse_porcelain_z(tail, [{path, xy}, {orig_path, "D "} | acc])

        [] ->
          parse_porcelain_z([], [{path, xy} | acc])
      end
    else
      parse_porcelain_z(rest, [{path, xy} | acc])
    end
  end

  defp parse_porcelain_z([_ | rest], acc), do: parse_porcelain_z(rest, acc)

  defp git_head(root) do
    case git_cmd(root, ["rev-parse", "--verify", "--quiet", "HEAD"]) do
      {oid, 0} ->
        case String.trim(oid) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp build_capture_state(root, raw_entries) do
    now = System.os_time(:second)
    untracked_count = Enum.count(raw_entries, fn {_path, xy} -> xy == "??" end)
    eager_untracked? = untracked_count <= @untracked_eager_threshold

    {entries, pre_images, _budgets} =
      Enum.reduce(
        raw_entries,
        {%{}, %{}, {0, 0, 0, 0}},
        fn {path, xy}, {entries_acc, pre_acc, {d_cnt, d_bytes, u_cnt, u_bytes} = budgets} ->
          if String.ends_with?(path, "/") do
            {entries_acc, pre_acc, budgets}
          else
            full = Path.join(root, path)
            untracked? = xy == "??"

            case File.lstat(full, time: :posix) do
              {:ok, %{type: :directory}} ->
                {entries_acc, pre_acc, budgets}

              {:ok, %{type: type, size: size, mtime: mtime, ctime: ctime, inode: inode}} ->
                should_read? =
                  type == :regular and size <= @max_text_bytes and
                    if untracked? do
                      (eager_untracked? or now - mtime <= @recent_untracked_window_s) and
                        u_cnt < @max_untracked_preimage_files and
                        u_bytes + size <= @max_untracked_preimage_bytes
                    else
                      d_cnt < @max_dirty_preimage_files and
                        d_bytes + size <= @max_dirty_preimage_bytes
                    end

                {pre_state, content_hash, new_budgets} =
                  if should_read? do
                    case read_disk_state(full, size) do
                      {:text, bin} = state ->
                        hash = :crypto.hash(:sha256, bin)

                        next_budgets =
                          if untracked?,
                            do: {d_cnt, d_bytes, u_cnt + 1, u_bytes + byte_size(bin)},
                            else: {d_cnt + 1, d_bytes + byte_size(bin), u_cnt, u_bytes}

                        {state, hash, next_budgets}

                      other ->
                        {other, nil, budgets}
                    end
                  else
                    {if(size > @max_text_bytes, do: :binary, else: :uncaptured), nil, budgets}
                  end

                fingerprint = %{
                  xy: xy,
                  type: type,
                  size: size,
                  mtime: mtime,
                  ctime: ctime,
                  inode: inode,
                  hash: content_hash
                }

                {Map.put(entries_acc, path, fingerprint), Map.put(pre_acc, path, pre_state),
                 new_budgets}

              {:error, :enoent} ->
                fingerprint = %{xy: xy, type: :missing}

                {Map.put(entries_acc, path, fingerprint), Map.put(pre_acc, path, :missing),
                 budgets}

              {:error, _} ->
                {entries_acc, pre_acc, budgets}
            end
          end
        end
      )

    {entries, pre_images}
  end

  defp compute_porcelain_diff(before, current) do
    root = current.root

    changed_status_paths =
      (Map.keys(before.entries) ++ Map.keys(current.entries))
      |> Enum.uniq()
      |> Enum.filter(fn path ->
        Map.get(before.entries, path) != Map.get(current.entries, path)
      end)

    head_paths = head_changed_paths(root, before.head, current.head)

    candidates =
      (changed_status_paths ++ head_paths)
      |> Enum.uniq()
      |> Enum.sort()

    {raw_entries, text_blobs} =
      Enum.reduce(candidates, {[], %{deleted: [], added: []}}, fn path, {acc, blobs} ->
        before_state = resolve_before_state(root, before, path)

        if before_state == :uncaptured and
             disk_fingerprint_unchanged?(root, before, current, path) do
          {acc, blobs}
        else
          after_state = resolve_after_state(root, current, path)

          case WorktreeDiff.diff_contents(path, before_state, after_state) do
            nil ->
              {acc, blobs}

            %{status: "deleted"} = entry ->
              next_blobs =
                case before_state do
                  {:text, bin} -> %{blobs | deleted: [{path, bin} | blobs.deleted]}
                  _ -> blobs
                end

              {[entry | acc], next_blobs}

            %{status: "added"} = entry ->
              next_blobs =
                case after_state do
                  {:text, bin} -> %{blobs | added: [{path, bin} | blobs.added]}
                  _ -> blobs
                end

              {[entry | acc], next_blobs}

            entry ->
              {[entry | acc], blobs}
          end
        end
      end)

    raw_entries
    |> Enum.reverse()
    |> fold_exact_renames(text_blobs)
    |> Enum.sort_by(& &1.path)
    |> WorktreeDiff.cap_diff()
  end

  defp head_changed_paths(_root, same, same), do: []

  defp head_changed_paths(root, nil, after_head) when is_binary(after_head) do
    case git_cmd(root, ["ls-tree", "-r", "--name-only", "-z", after_head]) do
      {out, 0} -> String.split(out, <<0>>, trim: true)
      _ -> []
    end
  end

  defp head_changed_paths(root, before_head, nil) when is_binary(before_head) do
    case git_cmd(root, ["ls-tree", "-r", "--name-only", "-z", before_head]) do
      {out, 0} -> String.split(out, <<0>>, trim: true)
      _ -> []
    end
  end

  defp head_changed_paths(root, before_head, after_head) do
    case git_cmd(root, ["diff", "--name-only", "-z", before_head, after_head]) do
      {out, 0} -> String.split(out, <<0>>, trim: true)
      _ -> []
    end
  end

  defp resolve_before_state(root, before, path) do
    case Map.fetch(before.entries, path) do
      {:ok, %{type: :missing}} ->
        :missing

      {:ok, _} ->
        Map.get(before.pre_images, path, :uncaptured)

      :error ->
        if is_binary(before.head) do
          read_git_blob(root, before.head, path)
        else
          :missing
        end
    end
  end

  defp resolve_after_state(root, current, path) do
    case Map.fetch(current.pre_images, path) do
      {:ok, {:text, _} = cached} ->
        cached

      {:ok, :missing} ->
        :missing

      {:ok, :binary} ->
        :binary

      _ ->
        full = Path.join(root, path)

        case File.lstat(full, time: :posix) do
          {:ok, %{type: :regular, size: size}} ->
            if size > @max_text_bytes, do: :binary, else: read_disk_state(full, size)

          {:ok, %{type: :symlink}} ->
            case File.read_link(full) do
              {:ok, target} -> {:text, target}
              _ -> :binary
            end

          _ ->
            :missing
        end
    end
  end

  defp read_disk_state(_full_path, size) when size > @max_text_bytes, do: :binary

  defp read_disk_state(full_path, _size) do
    case File.read(full_path) do
      {:ok, bin} ->
        if binary_content?(bin), do: :binary, else: {:text, bin}

      {:error, :enoent} ->
        :missing

      _ ->
        :binary
    end
  end

  defp disk_fingerprint_unchanged?(root, before, current, path) do
    case Map.get(before.entries, path) do
      %{type: type, size: size, mtime: mtime, ctime: ctime, inode: inode} ->
        case Map.get(current.entries, path) do
          %{type: ^type, size: ^size, mtime: ^mtime, ctime: ^ctime, inode: ^inode} ->
            true

          nil ->
            case File.lstat(Path.join(root, path), time: :posix) do
              {:ok, %{type: ^type, size: ^size, mtime: ^mtime, ctime: ^ctime, inode: ^inode}} ->
                true

              _ ->
                false
            end

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp read_git_blob(root, head, path) do
    case git_cmd(root, ["cat-file", "-s", "#{head}:#{path}"]) do
      {size_str, 0} ->
        case Integer.parse(String.trim(size_str)) do
          {size, ""} when size > @max_text_bytes ->
            :binary

          {_, ""} ->
            case git_cmd(root, ["cat-file", "blob", "#{head}:#{path}"]) do
              {bin, 0} -> if binary_content?(bin), do: :binary, else: {:text, bin}
              _ -> :missing
            end

          _ ->
            :missing
        end

      _ ->
        :missing
    end
  end

  defp binary_content?(bin) when is_binary(bin) do
    probe = binary_part(bin, 0, min(byte_size(bin), @binary_probe_bytes))
    :binary.match(probe, <<0>>) != :nomatch
  end

  defp fold_exact_renames(entries, %{deleted: [], added: _}), do: entries
  defp fold_exact_renames(entries, %{deleted: _, added: []}), do: entries

  defp fold_exact_renames(entries, %{deleted: deleted, added: added}) do
    by_deleted =
      Enum.reduce(deleted, %{}, fn {path, bin}, acc ->
        Map.update(acc, bin, [path], &[path | &1])
      end)

    {renames, consumed_deleted, consumed_added, _remaining} =
      Enum.reduce(added, {[], MapSet.new(), MapSet.new(), by_deleted}, fn {new_path, bin},
                                                                          {r_acc, d_set, a_set,
                                                                           pool} ->
        case Map.get(pool, bin) do
          [old_path | rest] when byte_size(bin) > 0 ->
            rename_entry = %{
              path: new_path,
              status: "renamed",
              added: 0,
              removed: 0,
              patch:
                "diff --git a/#{old_path} b/#{new_path}\nrename from #{old_path}\nrename to #{new_path}",
              truncated: false
            }

            next_pool = if rest == [], do: Map.delete(pool, bin), else: Map.put(pool, bin, rest)

            {[rename_entry | r_acc], MapSet.put(d_set, old_path), MapSet.put(a_set, new_path),
             next_pool}

          _ ->
            {r_acc, d_set, a_set, pool}
        end
      end)

    kept =
      Enum.reject(entries, fn entry ->
        (entry.status == "deleted" and MapSet.member?(consumed_deleted, entry.path)) or
          (entry.status == "added" and MapSet.member?(consumed_added, entry.path))
      end)

    kept ++ renames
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
    System.cmd("git", args,
      cd: root,
      env: [{"GIT_OPTIONAL_LOCKS", "0"}],
      stderr_to_stdout: true
    )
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
