defmodule Brood.Server.WorktreeDiff do
  @moduledoc """
  Content-level diffs for the changes an eval made to the project worktree.

  Brood has no structured edit tool: files change through `Brood.edit/3`,
  `File.write!/2`, shell commands and formatters alike. The only vantage point
  that sees all of them is git, so a capture writes the whole worktree into a
  *temporary* index (`GIT_INDEX_FILE`, never `.git/index`) and records the
  resulting tree object. Diffing two such trees yields a unified patch for
  everything that happened in between, whatever its origin.

  Every entry point degrades to `nil`/`[]` instead of raising: a missing git,
  a non-git root or a broken repository must never fail an eval.
  """

  # Patch budgets are enforced here rather than in the client so an oversized
  # eval cannot inflate an event, the JSONL transcript, or the socket frame.
  # Byte caps sit alongside line caps because a minified JSON/asset file can
  # put tens of megabytes on a handful of lines.
  @per_file_line_cap 200
  @total_line_cap 2000
  @per_file_byte_cap 32_768
  @total_byte_cap 262_144

  @doc "Snapshot the worktree as a git tree object id, or `nil` when unavailable."
  def tree(root) do
    index = temp_index_path()

    try do
      seed_index(root, index)

      with {_, 0} <- git(root, ["add", "-A"], index),
           {output, 0} <- git(root, ["write-tree"], index),
           oid when byte_size(oid) > 0 <- String.trim(output) do
        oid
      else
        _ -> nil
      end
    after
      File.rm(index)
      File.rm(index <> ".lock")
    end
  end

  @doc """
  Unified diff between two tree snapshots, as a list of per-file entries.

  Each entry is `%{path:, status:, added:, removed:, patch:, truncated:}` where
  status is one of `"added"`, `"modified"`, `"deleted"`, `"renamed"` or
  `"binary"`.
  """
  def between(_root, before_tree, after_tree)
      when is_nil(before_tree) or is_nil(after_tree),
      do: []

  def between(_root, same, same), do: []

  def between(root, before_tree, after_tree) do
    counts = numstat(root, before_tree, after_tree)

    case git(root, ["diff", "-M", "--unified=3", "--no-color", before_tree, after_tree], nil) do
      {output, 0} -> output |> split_files() |> Enum.map(&entry(&1, counts)) |> apply_budget()
      _ -> []
    end
  end

  defp temp_index_path do
    Path.join(
      System.tmp_dir!(),
      "brood-index-#{System.unique_integer([:positive, :monotonic])}-#{:erlang.phash2(self())}"
    )
  end

  # Copying the real index is a read-only borrow that hands git its stat cache,
  # so `add -A` re-hashes only files that actually changed. An absent or
  # unreadable index simply means git starts from empty and hashes everything.
  defp seed_index(root, index) do
    File.rm(index)
    File.cp(Path.join([root, ".git", "index"]), index)
    :ok
  end

  defp git(root, args, index) do
    env =
      [{"GIT_OPTIONAL_LOCKS", "0"}] ++
        if(index, do: [{"GIT_INDEX_FILE", index}], else: [])

    System.cmd("git", args, cd: root, env: env, stderr_to_stdout: true)
  rescue
    _ -> {"", 1}
  end

  defp numstat(root, before_tree, after_tree) do
    case git(root, ["diff", "-M", "--numstat", "-z", before_tree, after_tree], nil) do
      {output, 0} -> parse_numstat(String.split(output, <<0>>), %{})
      _ -> %{}
    end
  end

  # `--numstat -z` emits "added\tremoved\tpath\0" for ordinary changes and
  # "added\tremoved\t\0old\0new\0" for renames.
  defp parse_numstat([""], acc), do: acc
  defp parse_numstat([], acc), do: acc

  defp parse_numstat([row | rest], acc) do
    case String.split(row, "\t") do
      [added, removed, ""] ->
        case rest do
          [_old, new | tail] -> parse_numstat(tail, put_counts(acc, new, added, removed))
          _ -> acc
        end

      [added, removed, path] ->
        parse_numstat(rest, put_counts(acc, path, added, removed))

      _ ->
        parse_numstat(rest, acc)
    end
  end

  defp put_counts(acc, path, added, removed),
    do: Map.put(acc, path, {parse_count(added), parse_count(removed)})

  defp parse_count("-"), do: 0

  defp parse_count(value) do
    case Integer.parse(value) do
      {number, _} -> number
      :error -> 0
    end
  end

  defp split_files(output) do
    output
    |> String.split("\n")
    |> Enum.chunk_while(
      nil,
      fn line, acc ->
        cond do
          String.starts_with?(line, "diff --git ") and is_nil(acc) -> {:cont, [line]}
          String.starts_with?(line, "diff --git ") -> {:cont, Enum.reverse(acc), [line]}
          is_nil(acc) -> {:cont, nil}
          true -> {:cont, [line | acc]}
        end
      end,
      fn
        nil -> {:cont, nil}
        acc -> {:cont, Enum.reverse(acc), nil}
      end
    )
    |> Enum.reject(&is_nil/1)
  end

  defp entry(lines, counts) do
    path = file_path(lines)
    {added, removed} = Map.get(counts, path, count_lines(lines))

    %{
      path: path,
      status: status(lines),
      added: added,
      removed: removed,
      patch: Enum.join(lines, "\n"),
      truncated: false
    }
  end

  defp status(lines) do
    cond do
      Enum.any?(lines, &String.starts_with?(&1, "Binary files")) -> "binary"
      Enum.any?(lines, &String.starts_with?(&1, "new file mode")) -> "added"
      Enum.any?(lines, &String.starts_with?(&1, "deleted file mode")) -> "deleted"
      Enum.any?(lines, &String.starts_with?(&1, "rename to ")) -> "renamed"
      true -> "modified"
    end
  end

  # The post-image path is what a reader cares about; deletions only have a
  # pre-image, and `/dev/null` marks which side is missing.
  defp file_path(lines) do
    plus = Enum.find(lines, &String.starts_with?(&1, "+++ "))
    minus = Enum.find(lines, &String.starts_with?(&1, "--- "))

    cond do
      is_binary(plus) and plus != "+++ /dev/null" -> strip_prefix(plus, "+++ ")
      is_binary(minus) and minus != "--- /dev/null" -> strip_prefix(minus, "--- ")
      true -> header_path(lines)
    end
  end

  defp strip_prefix(line, prefix) do
    line
    |> String.replace_prefix(prefix, "")
    |> String.replace_prefix("a/", "")
    |> String.replace_prefix("b/", "")
  end

  defp header_path([header | _]) do
    header
    |> String.replace_prefix("diff --git ", "")
    |> String.split(" b/", parts: 2)
    |> List.last()
    |> String.replace_prefix("a/", "")
  end

  defp count_lines(lines) do
    Enum.reduce(lines, {0, 0}, fn line, {added, removed} ->
      cond do
        String.starts_with?(line, "+++ ") or String.starts_with?(line, "--- ") -> {added, removed}
        String.starts_with?(line, "+") -> {added + 1, removed}
        String.starts_with?(line, "-") -> {added, removed + 1}
        true -> {added, removed}
      end
    end)
  end

  @doc """
  Produces a unified diff entry between two in-memory file states (`:missing`,
  `:binary`, or `{:text, binary}`) without touching `.git/index` or writing
  objects into `.git/objects`.

  Returns `nil` when both sides are identical.
  """
  def diff_contents(_path, same, same), do: nil

  def diff_contents(path, :missing, {:text, after_bin}) when is_binary(after_bin) do
    diff_text_pair(path, :missing, after_bin)
  end

  def diff_contents(path, {:text, before_bin}, :missing) when is_binary(before_bin) do
    diff_text_pair(path, before_bin, :missing)
  end

  def diff_contents(path, {:text, before_bin}, {:text, after_bin})
      when is_binary(before_bin) and is_binary(after_bin) do
    diff_text_pair(path, before_bin, after_bin)
  end

  def diff_contents(path, _before_state, :missing) when is_binary(path) do
    # Deletion of a binary or uncaptured file has no text hunks.
    %{
      path: path,
      status: "deleted",
      added: 0,
      removed: 0,
      patch:
        "diff --git a/#{path} b/#{path}\ndeleted file mode 100644\n--- a/#{path}\n+++ /dev/null",
      truncated: false
    }
  end

  def diff_contents(path, :binary, _after_state), do: binary_entry(path)
  def diff_contents(path, :uncaptured, _after_state), do: binary_entry(path)
  def diff_contents(path, _before_state, :binary), do: binary_entry(path)
  def diff_contents(path, _before_state, :uncaptured), do: binary_entry(path)

  defp binary_entry(path) do
    %{
      path: path,
      status: "binary",
      added: 0,
      removed: 0,
      patch: "",
      truncated: false
    }
  end

  defp diff_text_pair(path, before_bin, after_bin) do
    tmp_dir = private_diff_tmp_dir()
    uniq = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    tmp_before =
      if before_bin == :missing, do: "/dev/null", else: Path.join(tmp_dir, "a-#{uniq}")

    tmp_after =
      if after_bin == :missing, do: "/dev/null", else: Path.join(tmp_dir, "b-#{uniq}")

    try do
      if is_binary(before_bin), do: write_private_exclusive!(tmp_before, before_bin)
      if is_binary(after_bin), do: write_private_exclusive!(tmp_after, after_bin)

      case System.cmd(
             "git",
             [
               "-c",
               "core.quotePath=false",
               "diff",
               "--no-index",
               "--no-ext-diff",
               "--no-textconv",
               "--unified=3",
               "--no-color",
               "--",
               tmp_before,
               tmp_after
             ],
             cd: tmp_dir,
             env: [{"GIT_OPTIONAL_LOCKS", "0"}, {"GIT_EXTERNAL_DIFF", nil}],
             stderr_to_stdout: true
           ) do
        {"", 0} ->
          nil

        {output, status} when status in [0, 1] ->
          build_text_entry(path, before_bin, after_bin, output)

        _ ->
          nil
      end
    rescue
      _ -> nil
    after
      if is_binary(before_bin), do: File.rm(tmp_before)
      if is_binary(after_bin), do: File.rm(tmp_after)
    end
  end

  defp private_diff_tmp_dir do
    dir = Path.join(Brood.Server.Paths.state_dir(), "tmp/diff")
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    dir
  rescue
    _ -> System.tmp_dir!()
  end

  defp write_private_exclusive!(file_path, content) do
    {:ok, fd} = File.open(file_path, [:write, :binary, :exclusive])

    try do
      :ok = IO.binwrite(fd, content)
    after
      File.close(fd)
    end

    _ = File.chmod(file_path, 0o600)
    :ok
  end

  defp build_text_entry(path, before_bin, after_bin, output) do
    raw_lines = String.split(output, "\n")

    if Enum.any?(raw_lines, &String.starts_with?(&1, "Binary files")) do
      binary_entry(path)
    else
      hunk_lines =
        raw_lines
        |> Enum.drop_while(&(not String.starts_with?(&1, "@@ ")))
        |> drop_trailing_empty()

      {status, header_lines} =
        cond do
          before_bin == :missing ->
            {"added",
             [
               "diff --git a/#{path} b/#{path}",
               "new file mode 100644",
               "--- /dev/null",
               "+++ b/#{path}"
             ]}

          after_bin == :missing ->
            {"deleted",
             [
               "diff --git a/#{path} b/#{path}",
               "deleted file mode 100644",
               "--- a/#{path}",
               "+++ /dev/null"
             ]}

          true ->
            {"modified",
             [
               "diff --git a/#{path} b/#{path}",
               "--- a/#{path}",
               "+++ b/#{path}"
             ]}
        end

      all_lines = header_lines ++ hunk_lines
      {added, removed} = count_lines(hunk_lines)

      %{
        path: path,
        status: status,
        added: added,
        removed: removed,
        patch: Enum.join(all_lines, "\n"),
        truncated: false
      }
    end
  end

  defp drop_trailing_empty([]), do: []

  defp drop_trailing_empty(lines) do
    if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
  end

  @doc """
  Applies per-file and total line + byte budgets to a list of diff entries.


  Used both on capture and when windowing persisted conversations so older
  transcripts with oversized single-line diffs cannot exceed wire frame limits.
  """
  def cap_diff(entries) when is_list(entries), do: apply_budget(entries)
  def cap_diff(other), do: other

  # Budgets are applied after the fact so counts stay honest even when the
  # patch body is clipped: the header still reports the true +/- totals.
  defp apply_budget(entries) do
    {clipped, _remaining} =
      Enum.map_reduce(entries, {@total_line_cap, @total_byte_cap}, fn entry,
                                                                      {rem_lines, rem_bytes} ->
        patch = entry_patch(entry)
        line_cap = min(@per_file_line_cap, rem_lines)
        byte_cap = min(@per_file_byte_cap, rem_bytes)

        {line_clipped, line_trunc?, used_lines} = clip_lines(patch, line_cap)
        {final_patch, byte_trunc?} = clip_bytes(line_clipped, byte_cap)
        truncated? = entry_truncated?(entry) or line_trunc? or byte_trunc?

        updated = put_patch(entry, final_patch, truncated?)
        {updated, {max(rem_lines - used_lines, 0), max(rem_bytes - byte_size(final_patch), 0)}}
      end)

    clipped
  end

  defp clip_lines(patch, cap) when cap <= 0 do
    if patch == "", do: {"", false, 0}, else: {"", true, 0}
  end

  defp clip_lines(patch, cap) do
    lines = String.split(patch, "\n")

    if length(lines) > cap do
      {lines |> Enum.take(cap) |> Enum.join("\n"), true, cap}
    else
      {patch, false, length(lines)}
    end
  end

  defp clip_bytes(patch, cap) when byte_size(patch) <= cap, do: {patch, false}
  defp clip_bytes(_patch, cap) when cap <= 0, do: {"", true}

  defp clip_bytes(patch, cap) do
    {utf8_prefix(patch, cap), true}
  end

  defp utf8_prefix(bin, max_bytes) do
    prefix = binary_part(bin, 0, max_bytes)
    trim_invalid_utf8_tail(prefix)
  end

  defp trim_invalid_utf8_tail(<<>>), do: ""

  defp trim_invalid_utf8_tail(bin) do
    if String.valid?(bin) do
      bin
    else
      trim_invalid_utf8_tail(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end

  defp entry_patch(%{patch: patch}) when is_binary(patch), do: patch
  defp entry_patch(%{"patch" => patch}) when is_binary(patch), do: patch
  defp entry_patch(_), do: ""

  defp entry_truncated?(%{truncated: true}), do: true
  defp entry_truncated?(%{"truncated" => true}), do: true
  defp entry_truncated?(_), do: false

  defp put_patch(%{patch: _} = entry, patch, truncated?),
    do: %{entry | patch: patch, truncated: truncated?}

  defp put_patch(%{"patch" => _} = entry, patch, truncated?),
    do: %{entry | "patch" => patch, "truncated" => truncated?}

  defp put_patch(entry, _patch, _truncated?), do: entry
end
