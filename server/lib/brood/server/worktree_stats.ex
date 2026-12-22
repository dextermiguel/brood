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
  @default_git_timeout_ms 15_000
  @git_env [
    {~c"LC_ALL", ~c"C"},
    {~c"GIT_OPTIONAL_LOCKS", ~c"0"},
    {~c"GIT_TERMINAL_PROMPT", ~c"0"},
    {~c"GIT_LFS_SKIP_SMUDGE", ~c"1"},
    {~c"GIT_GLOB_PATHSPECS", false},
    {~c"GIT_NOGLOB_PATHSPECS", false},
    {~c"GIT_LITERAL_PATHSPECS", false}
  ]

  @doc false
  def git_timeout_ms do
    case Application.get_env(:brood_server, :worktree_git_timeout_ms, @default_git_timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_git_timeout_ms
    end
  end

  @doc """
  Capture a lightweight worktree snapshot without running `git add -A` or
  writing objects into `.git/objects`.

  Uses one deadline-bounded `git status --porcelain=v1 -z -uall` scan plus
  `File.lstat` fingerprints, reading small text pre-images only for dirty
  tracked files and small/recent untracked files so large untracked binaries
  are never hashed.
  """
  def capture(root \\ Paths.agent_project_root(), opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, git_timeout_ms())
    previous = Keyword.get(opts, :previous)
    captured_at = System.os_time(:second)

    case git_status_porcelain(root, timeout_ms) do
      {:ok, raw_entries} ->
        case fast_git_head(root, timeout_ms) do
          {:ok, head} ->
            {entries, pre_images} = build_capture_state(root, raw_entries, previous)

            %{
              root: root,
              mode: :porcelain,
              head: head,
              captured_at: captured_at,
              entries: entries,
              pre_images: pre_images,
              files: %{},
              tree: :porcelain
            }

          :timeout ->
            %{root: root, mode: :timeout, timed_out: true, files: %{}, tree: nil}
        end

      :timeout ->
        %{root: root, mode: :timeout, timed_out: true, files: %{}, tree: nil}

      :error ->
        %{root: root, files: %{}, tree: nil}
    end
  end

  @doc """
  Summarize and diff the worktree changes between two `capture/1` results.

  Counts always survive; the diff degrades to `[]` when git is unavailable, so a
  non-git project keeps behaving exactly as it did before. When either capture
  timed out, returns an explicit incomplete/timed-out summary instead of
  silently claiming zero changes.
  """
  def changes(%{mode: :timeout, root: root}, _current), do: timed_out_stats(root)
  def changes(_before, %{mode: :timeout, root: root}), do: timed_out_stats(root)
  def changes(%{mode: :timeout}, _current), do: timed_out_stats(nil)
  def changes(_before, %{mode: :timeout}), do: timed_out_stats(nil)

  def changes(%{mode: :porcelain} = before, %{mode: :porcelain} = current) do
    if before.head == current.head and before.entries == current.entries do
      %{files_changed: 0, lines_changed: 0, diff: []}
    else
      {diff, timed_out?} = compute_porcelain_diff(before, current)
      lines_changed = Enum.reduce(diff, 0, fn entry, acc -> acc + entry.added + entry.removed end)

      base = %{files_changed: length(diff), lines_changed: lines_changed, diff: diff}

      if timed_out? do
        Logger.warning(
          "WorktreeStats diff timed out for #{inspect(current.root)}; diff and mutation attribution are incomplete"
        )

        Map.merge(base, %{incomplete: true, timed_out: true})
      else
        base
      end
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
  def attribute_changes(_worktree_root, %{diff: []}, _eval_id), do: :ok

  def attribute_changes(worktree_root, %{diff: diff} = _stats, eval_id)
      when is_binary(worktree_root) and is_list(diff) and is_binary(eval_id) do
    case Process.get(:brood_agent_id) do
      nil ->
        Logger.warning("skipping mutation attribution: brood_agent_id is nil")
        :ok

      actor_id ->
        meta = AgentMetadata.load(actor_id)

        project_root =
          case meta[:project_root] do
            root when is_binary(root) and root != "" -> root
            _ -> Paths.project_root()
          end

        parent_id = meta[:parent_id]
        ts_us = System.system_time(:microsecond)

        events =
          Enum.map(diff, fn entry ->
            %{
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
            }
          end)

        Mutations.record_batch(project_root, events)
    end
  end

  def attribute_changes(_worktree_root, _stats, _eval_id), do: :ok

  defp timed_out_stats(root) do
    Logger.warning(
      "WorktreeStats capture timed out for #{inspect(root)}; worktree diff and mutation attribution were skipped"
    )

    %{files_changed: 0, lines_changed: 0, diff: [], incomplete: true, timed_out: true}
  end

  @doc false
  # Batched, deadline-controlled `git check-ignore -z --stdin` for ControlledWrite.
  # Uses NUL-delimited I/O so paths containing quotes, backslashes, tabs, or
  # newlines are never C-quoted by git. Standard `git check-ignore` (without
  # `--no-index`) reports only untracked ignored paths and keeps tracked files
  # matching `.gitignore`. On a batch error, falls back to per-path checks so
  # one bad/submodule path never drops unrelated paths in the same batch.
  def git_check_ignore(_root, []), do: {:ok, MapSet.new()}

  def git_check_ignore(root, paths) when is_binary(root) and is_list(paths) do
    result =
      paths
      |> Enum.chunk_every(200)
      |> Enum.reduce_while({:ok, MapSet.new(), MapSet.new()}, fn chunk,
                                                                 {:ok, ignored_acc, errored_acc} ->
        case run_check_ignore_batch(root, chunk) do
          {:ok, ignored} ->
            {:cont, {:ok, MapSet.union(ignored_acc, ignored), errored_acc}}

          :not_git ->
            {:halt, :not_git}

          :timeout ->
            {:halt, :timeout}

          :error ->
            case fallback_check_ignore_individually(root, chunk, ignored_acc, errored_acc) do
              {:ok, next_ignored, next_errored} ->
                {:cont, {:ok, next_ignored, next_errored}}

              other ->
                {:halt, other}
            end
        end
      end)

    case result do
      {:ok, ignored, errored} ->
        if MapSet.size(errored) == 0 do
          {:ok, ignored}
        else
          {:partial, ignored, errored}
        end

      other ->
        other
    end
  end

  defp fallback_check_ignore_individually(_root, [single], ignored_acc, errored_acc) do
    {:ok, ignored_acc, MapSet.put(errored_acc, single)}
  end

  defp fallback_check_ignore_individually(root, paths, ignored_acc, errored_acc) do
    Enum.reduce_while(paths, {:ok, ignored_acc, errored_acc}, fn path, {:ok, i_acc, e_acc} ->
      case run_check_ignore_batch(root, [path]) do
        {:ok, ignored} -> {:cont, {:ok, MapSet.union(i_acc, ignored), e_acc}}
        :not_git -> {:halt, :not_git}
        :timeout -> {:halt, :timeout}
        :error -> {:cont, {:ok, i_acc, MapSet.put(e_acc, path)}}
      end
    end)
  end

  defp run_check_ignore_batch(root, paths) do
    payload = Enum.join(paths, <<0>>) <> <<0>>

    case git_cmd_with_stdin(root, ["check-ignore", "-z", "--stdin"], payload) do
      {:ok, output, 0} ->
        ignored =
          output
          |> :binary.split(<<0>>, [:global, :trim_all])
          |> MapSet.new()

        {:ok, ignored}

      {:ok, _output, 1} ->
        {:ok, MapSet.new()}

      {:ok, output, _code} ->
        if String.contains?(output, "not a git repository") do
          :not_git
        else
          :error
        end

      :timeout ->
        :timeout

      :error ->
        :error
    end
  end

  # --- Lightweight porcelain capture & targeted diffing ---

  defp git_status_porcelain(root, timeout_ms) do
    case git_cmd(root, ["status", "--porcelain=v1", "-z", "-uall"], timeout_ms) do
      {:ok, output, 0} -> {:ok, parse_porcelain_z(String.split(output, <<0>>), [])}
      :timeout -> :timeout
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

  # Resolve HEAD directly from `.git/HEAD` + loose/packed refs (~0.05ms) to
  # avoid spawning a second `git rev-parse` subprocess on every capture.
  # Falls back to `git rev-parse` for repo subdirs, reftables, or unusual setups.
  defp fast_git_head(root, timeout_ms) do
    case resolve_git_dirs(root) do
      {:ok, git_dir, common_dir} ->
        if File.dir?(Path.join(common_dir, "reftable")) do
          git_head_cmd(root, timeout_ms)
        else
          case read_head_oid(git_dir, common_dir) do
            {:ok, oid} -> {:ok, oid}
            :fallback -> git_head_cmd(root, timeout_ms)
          end
        end

      :fallback ->
        git_head_cmd(root, timeout_ms)
    end
  end

  defp resolve_git_dirs(root) do
    dot_git = Path.join(root, ".git")

    case File.lstat(dot_git) do
      {:ok, %{type: :directory}} ->
        {:ok, dot_git, dot_git}

      {:ok, %{type: :regular}} ->
        with {:ok, content} <- File.read(dot_git),
             "gitdir:" <> rest <- String.trim(content) do
          git_dir = Path.expand(String.trim(rest), root)

          common_dir =
            case File.read(Path.join(git_dir, "commondir")) do
              {:ok, common} -> Path.expand(String.trim(common), git_dir)
              _ -> git_dir
            end

          {:ok, git_dir, common_dir}
        else
          _ -> :fallback
        end

      _ ->
        :fallback
    end
  end

  defp read_head_oid(git_dir, common_dir) do
    case File.read(Path.join(git_dir, "HEAD")) do
      {:ok, raw} ->
        trimmed = String.trim(raw)

        case trimmed do
          "ref: " <> ref ->
            read_ref_oid(git_dir, common_dir, String.trim(ref))

          oid ->
            if hex_oid?(oid), do: {:ok, oid}, else: :fallback
        end

      _ ->
        :fallback
    end
  end

  defp read_ref_oid(git_dir, common_dir, ref) do
    case read_loose_ref(Path.join(git_dir, ref)) do
      {:ok, oid} ->
        {:ok, oid}

      :miss ->
        if common_dir != git_dir do
          case read_loose_ref(Path.join(common_dir, ref)) do
            {:ok, oid} -> {:ok, oid}
            :miss -> read_packed_ref(Path.join(common_dir, "packed-refs"), ref)
          end
        else
          read_packed_ref(Path.join(common_dir, "packed-refs"), ref)
        end
    end
  end

  defp read_loose_ref(path) do
    case File.read(path) do
      {:ok, raw} ->
        oid = String.trim(raw)
        if hex_oid?(oid), do: {:ok, oid}, else: :miss

      _ ->
        :miss
    end
  end

  defp read_packed_ref(path, ref) do
    case File.read(path) do
      {:ok, content} ->
        found =
          content
          |> String.split("\n", trim: true)
          |> Enum.find_value(fn line ->
            cond do
              String.starts_with?(line, "#") or String.starts_with?(line, "^") ->
                nil

              true ->
                case String.split(line, " ", parts: 2) do
                  [oid, ^ref] -> if hex_oid?(oid), do: oid, else: nil
                  _ -> nil
                end
            end
          end)

        {:ok, found}

      {:error, :enoent} ->
        {:ok, nil}

      _ ->
        :fallback
    end
  end

  defp hex_oid?(oid) when is_binary(oid) do
    len = byte_size(oid)
    len in [40, 64] and match?({_, ""}, Integer.parse(oid, 16))
  end

  defp git_head_cmd(root, timeout_ms) do
    case git_cmd(root, ["rev-parse", "--verify", "--quiet", "HEAD"], timeout_ms) do
      {:ok, oid, 0} ->
        case String.trim(oid) do
          "" -> {:ok, nil}
          trimmed -> {:ok, trimmed}
        end

      :timeout ->
        :timeout

      _ ->
        {:ok, nil}
    end
  end

  defp build_capture_state(_root, [], _previous), do: {%{}, %{}}

  defp build_capture_state(root, raw_entries, previous) do
    now = System.os_time(:second)
    untracked_count = Enum.count(raw_entries, fn {_path, xy} -> xy == "??" end)
    eager_untracked? = untracked_count <= @untracked_eager_threshold

    {prev_at, prev_entries, prev_images} =
      case previous do
        %{mode: :porcelain, captured_at: at, entries: pe, pre_images: pi}
        when is_integer(at) ->
          {at, pe, pi}

        _ ->
          {nil, %{}, %{}}
      end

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
                # Racy-clean reuse: if the previous capture already hashed this
                # exact file and both mtime & ctime predate the previous capture
                # by >1s, the file could not have been modified during the eval.
                reused =
                  if is_integer(prev_at) and mtime < prev_at - 1 and ctime < prev_at - 1 do
                    case {Map.get(prev_entries, path), Map.fetch(prev_images, path)} do
                      {%{
                         xy: ^xy,
                         type: ^type,
                         size: ^size,
                         mtime: ^mtime,
                         ctime: ^ctime,
                         inode: ^inode
                       } = prev_fp, {:ok, prev_state}} ->
                        {prev_fp, prev_state}

                      _ ->
                        nil
                    end
                  else
                    nil
                  end

                case reused do
                  {prev_fp, prev_state} ->
                    next_budgets =
                      case prev_state do
                        {:text, bin} ->
                          if untracked?,
                            do: {d_cnt, d_bytes, u_cnt + 1, u_bytes + byte_size(bin)},
                            else: {d_cnt + 1, d_bytes + byte_size(bin), u_cnt, u_bytes}

                        _ ->
                          budgets
                      end

                    {Map.put(entries_acc, path, prev_fp), Map.put(pre_acc, path, prev_state),
                     next_budgets}

                  nil ->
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
                end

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

    {head_paths, head_timed_out?} = head_changed_paths(root, before.head, current.head)

    candidates =
      (changed_status_paths ++ head_paths)
      |> Enum.uniq()
      |> Enum.sort()

    {raw_entries, text_blobs, blob_timed_out?} =
      Enum.reduce(candidates, {[], %{deleted: [], added: []}, false}, fn path,
                                                                         {acc, blobs, t_out?} ->
        {before_state, this_timed_out?} = resolve_before_state(root, before, path)
        t_out? = t_out? or this_timed_out?

        if before_state == :uncaptured and
             disk_fingerprint_unchanged?(root, before, current, path) do
          {acc, blobs, t_out?}
        else
          after_state = resolve_after_state(root, current, path)

          case WorktreeDiff.diff_contents(path, before_state, after_state) do
            nil ->
              {acc, blobs, t_out?}

            %{status: "deleted"} = entry ->
              next_blobs =
                case before_state do
                  {:text, bin} -> %{blobs | deleted: [{path, bin} | blobs.deleted]}
                  _ -> blobs
                end

              {[entry | acc], next_blobs, t_out?}

            %{status: "added"} = entry ->
              next_blobs =
                case after_state do
                  {:text, bin} -> %{blobs | added: [{path, bin} | blobs.added]}
                  _ -> blobs
                end

              {[entry | acc], next_blobs, t_out?}

            entry ->
              {[entry | acc], blobs, t_out?}
          end
        end
      end)

    diff =
      raw_entries
      |> Enum.reverse()
      |> fold_exact_renames(text_blobs)
      |> Enum.sort_by(& &1.path)
      |> WorktreeDiff.cap_diff()

    {diff, head_timed_out? or blob_timed_out?}
  end

  defp head_changed_paths(_root, same, same), do: {[], false}

  defp head_changed_paths(root, nil, after_head) when is_binary(after_head) do
    case git_cmd(root, ["ls-tree", "-r", "--name-only", "-z", after_head]) do
      {:ok, out, 0} -> {String.split(out, <<0>>, trim: true), false}
      :timeout -> {[], true}
      _ -> {[], false}
    end
  end

  defp head_changed_paths(root, before_head, nil) when is_binary(before_head) do
    case git_cmd(root, ["ls-tree", "-r", "--name-only", "-z", before_head]) do
      {:ok, out, 0} -> {String.split(out, <<0>>, trim: true), false}
      :timeout -> {[], true}
      _ -> {[], false}
    end
  end

  defp head_changed_paths(root, before_head, after_head) do
    case git_cmd(root, ["diff", "--name-only", "-z", before_head, after_head]) do
      {:ok, out, 0} -> {String.split(out, <<0>>, trim: true), false}
      :timeout -> {[], true}
      _ -> {[], false}
    end
  end

  defp resolve_before_state(root, before, path) do
    case Map.fetch(before.entries, path) do
      {:ok, %{type: :missing}} ->
        {:missing, false}

      {:ok, _} ->
        {Map.get(before.pre_images, path, :uncaptured), false}

      :error ->
        if is_binary(before.head) do
          read_git_blob(root, before.head, path)
        else
          {:missing, false}
        end
    end
  end

  @doc false
  def read_path_state(full_path) when is_binary(full_path) do
    case File.lstat(full_path, time: :posix) do
      {:ok, %{type: :regular, size: size}} ->
        if size > @max_text_bytes, do: :binary, else: read_disk_state(full_path, size)

      {:ok, %{type: :symlink}} ->
        case File.read_link(full_path) do
          {:ok, target} -> {:text, target}
          _ -> :binary
        end

      _ ->
        :missing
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
      {:ok, size_str, 0} ->
        case Integer.parse(String.trim(size_str)) do
          {size, ""} when size > @max_text_bytes ->
            {:binary, false}

          {_, ""} ->
            case git_cmd(root, ["cat-file", "blob", "#{head}:#{path}"]) do
              {:ok, bin, 0} -> {if(binary_content?(bin), do: :binary, else: {:text, bin}), false}
              :timeout -> {:uncaptured, true}
              _ -> {:missing, false}
            end

          _ ->
            {:missing, false}
        end

      :timeout ->
        {:uncaptured, true}

      _ ->
        {:missing, false}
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
      {:ok, output, 0} ->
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
      {:ok, output, 0} -> String.split(output, <<0>>, trim: true)
      _ -> []
    end
  end

  # Deadline-controlled git subprocess so a wedged `.git/index.lock` or slow
  # LFS/smudge filter can never stall an eval indefinitely. Kills the OS
  # process cleanly on timeout and returns `:timeout`.
  defp git_cmd(root, args, timeout_ms \\ git_timeout_ms()) do
    case git_executable() do
      nil -> :error
      git_bin -> run_port(git_bin, root, args, timeout_ms, args)
    end
  rescue
    _ -> :error
  end

  # Feed NUL-delimited stdin cleanly with deterministic EOF using a private
  # 0o600 temp file and positional argv (`exec "$1" ... < "$2"`), avoiding
  # shell interpolation and ensuring `os_pid` is the git process itself.
  defp git_cmd_with_stdin(root, args, stdin_data, timeout_ms \\ git_timeout_ms())
       when is_binary(stdin_data) do
    case {git_executable(), System.find_executable("sh")} do
      {git_bin, sh_bin} when is_binary(git_bin) and is_binary(sh_bin) ->
        token = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
        tmp_stdin = Path.join(System.tmp_dir!(), "brood-git-stdin-#{token}")

        try do
          {:ok, fd} = :file.open(tmp_stdin, [:write, :binary, :raw, :exclusive])

          try do
            :ok = File.chmod(tmp_stdin, 0o600)
            :ok = :file.write(fd, stdin_data)
          after
            :file.close(fd)
          end

          sh_args = [
            "-c",
            ~S|stdin="$1"; git_bin="$2"; shift 2; exec "$git_bin" "$@" < "$stdin"|,
            "_",
            tmp_stdin,
            git_bin
            | args
          ]

          run_port(sh_bin, root, sh_args, timeout_ms, args)
        after
          _ = File.rm(tmp_stdin)
        end

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp run_port(executable, root, args, timeout_ms, log_args) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        :eof,
        args: args,
        cd: root,
        env: @git_env
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    # With `:eof` set, Erlang leaves the port open after the process exits, so
    # every path out of here has to close it or it leaks until the caller dies.
    try do
      collect_port(port, os_pid, deadline, [], nil, false, log_args)
    after
      close_port_quietly(port)
      flush_port(port)
    end
  end

  defp git_executable do
    case Application.get_env(:brood_server, :worktree_git_executable) do
      path when is_binary(path) and path != "" -> path
      _ -> System.find_executable("git")
    end
  end

  defp collect_port(_port, _os_pid, _deadline, chunks, status, true, _args)
       when is_integer(status) do
    {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
  end

  defp collect_port(port, os_pid, deadline, chunks, status, eof?, args) do
    remaining =
      if is_integer(status) do
        min(50, max(deadline - System.monotonic_time(:millisecond), 0))
      else
        max(deadline - System.monotonic_time(:millisecond), 0)
      end

    receive do
      {^port, {:data, chunk}} ->
        collect_port(port, os_pid, deadline, [chunk | chunks], status, eof?, args)

      {^port, :eof} ->
        collect_port(port, os_pid, deadline, chunks, status, true, args)

      {^port, {:exit_status, code}} ->
        collect_port(port, os_pid, deadline, chunks, code, eof?, args)
    after
      remaining ->
        if is_integer(status) do
          {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
        else
          kill_process(os_pid)

          Logger.warning(
            "WorktreeStats git subprocess timed out and was killed (args=#{inspect(args)})"
          )

          :timeout
        end
    end
  end

  defp kill_process(os_pid) do
    if is_integer(os_pid) do
      try do
        System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  defp close_port_quietly(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  # Closing a port also sends an exit message to a caller that traps exits.
  defp flush_port(port) do
    receive do
      {^port, _} -> flush_port(port)
      {:EXIT, ^port, _} -> flush_port(port)
    after
      0 -> :ok
    end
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
