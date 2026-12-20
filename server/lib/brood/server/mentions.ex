defmodule Brood.Server.Mentions do
  @moduledoc false

  # @-file mentions: the user points at a project path and this turn includes
  # it, matching Claude Code / Gemini / Codex. The typed `@path` stays on the
  # stored user message (so the TUI does not grow a second You-row); the
  # inlined body rides `mention_context` into provider input.

  alias Brood.Server.{Attachments, Grep}

  # Same cap the terminal uses for inlined text chips.
  @max_inline_bytes 64 * 1024
  @max_dir_entries 80
  @max_context_bytes 256 * 1024
  @max_list_entries 20_000

  @doc """
  Project files and their ancestor directories, relative to `project_root`.

  The file set is Grep's: git-tracked plus untracked-not-ignored, or a
  junk-skipping walk outside git. Directories exist so `@server/` can complete.
  """
  def list(project_root, opts \\ [])

  def list(project_root, opts)
      when is_binary(project_root) and project_root != "" and is_list(opts) do
    max_entries =
      case Keyword.get(opts, :max_entries) do
        value when is_integer(value) and value > 0 -> value
        _ -> @max_list_entries
      end

    files = Grep.list_files(project_root)

    {entries, _count} =
      Enum.reduce_while(files, {%{}, 0}, fn file, {acc, count} ->
        new_dirs =
          file
          |> ancestor_dirs_for()
          |> Enum.reject(&Map.has_key?(acc, &1))

        file_delta = if Map.has_key?(acc, file), do: 0, else: 1
        delta = length(new_dirs) + file_delta

        if count + delta > max_entries do
          {:halt, {acc, count}}
        else
          acc =
            Enum.reduce(new_dirs, acc, fn dir, map ->
              Map.put(map, dir, %{path: dir, kind: "dir"})
            end)

          acc = Map.put(acc, file, %{path: file, kind: "file"})
          {:cont, {acc, count + delta}}
        end
      end)

    entries
    |> Map.values()
    |> Enum.sort_by(& &1.path)
  end

  def list(_, _), do: []

  @doc """
  Resolve `@path` tokens in `text` against `project_root`.

  Returns `{text, mention_context, attachments}`. `text` is unchanged.
  `mention_context` is a fenced/listing block (or nil). Image mentions become
  durable attachments via `Attachments.intake/3` when `agent_id` is present.
  Tokens that do not name a project path are left alone.
  """
  def resolve(text, project_root, agent_id \\ nil)

  def resolve(text, project_root, agent_id)
      when is_binary(text) and is_binary(project_root) and project_root != "" do
    text
    |> tokens()
    |> Enum.uniq()
    |> Enum.reduce({[], [], 0}, fn token, {chunks, attachments, used} ->
      case read_mention(project_root, token, agent_id, used) do
        {:context, chunk, bytes} ->
          {[chunk | chunks], attachments, used + bytes}

        {:attachment, stored} ->
          {chunks, [stored | attachments], used}

        :skip ->
          {chunks, attachments, used}
      end
    end)
    |> then(fn {chunks, attachments, _used} ->
      context =
        case Enum.reverse(chunks) do
          [] -> nil
          parts -> Enum.join(parts, "\n\n")
        end

      {text, context, Enum.reverse(attachments)}
    end)
  end

  def resolve(text, _project_root, _agent_id) when is_binary(text), do: {text, nil, []}
  def resolve(text, _project_root, _agent_id), do: {to_string(text || ""), nil, []}

  @doc "Provider-facing user text: typed body plus any resolved mention bodies."
  def provider_text(%{text: text} = message) when is_binary(text) do
    case Map.get(message, :mention_context) || Map.get(message, "mention_context") do
      ctx when is_binary(ctx) and ctx != "" -> text <> "\n\n" <> ctx
      _ -> text
    end
  end

  def provider_text(_), do: ""

  @doc """
  `@path` tokens in `text`. A token starts at `@` after start-of-string or
  whitespace and runs through path characters. Trailing sentence punctuation
  is not part of the path. Mid-word `@` such as `alice@x.ai` is not a token.
  """
  def tokens(text) when is_binary(text) do
    rec = ~r/(?:^|[\s])@([A-Za-z0-9._+\-\/]+)/u

    Regex.scan(rec, text, capture: :all_but_first)
    |> Enum.map(fn [token] -> String.replace(token, ~r/[.,;:!?]+$/u, "") end)
    |> Enum.reject(&(&1 == ""))
  end

  def tokens(_), do: []

  defp read_mention(root, token, agent_id, used) do
    with {:ok, abs} <- safe_join(root, token),
         :ok <- reject_symlink_ancestors(root, token),
         {:ok, stat} <- File.lstat(abs) do
      case stat.type do
        :regular -> read_regular(abs, token, stat.size, agent_id, used)
        :directory -> dir_listing(root, token)
        _ -> :skip
      end
    else
      _ -> :skip
    end
  end

  defp reject_symlink_ancestors(root, token) do
    base = Path.expand(root)

    segments =
      token
      |> String.split("/")
      |> Enum.reject(&(&1 in ["", "."]))
      |> Enum.drop(-1)

    segments
    |> Enum.reduce_while({:ok, base}, fn segment, {:ok, current} ->
      next = Path.join(current, segment)

      case :prim_file.read_link_info(next) do
        {:ok, info} when elem(info, 2) == :directory ->
          {:cont, {:ok, next}}

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      :error -> :error
    end
  end

  defp read_regular(abs, token, size, agent_id, used) do
    cond do
      size > Attachments.max_intake_bytes() ->
        {:context, too_large(token, size), 0}

      image?(abs, size) ->
        intake_image(abs, token, agent_id)

      size > @max_inline_bytes ->
        {:context, too_large(token, size), 0}

      used + size > @max_context_bytes ->
        {:context, too_large(token, size), 0}

      true ->
        case File.read(abs) do
          {:ok, data} ->
            if text_file?(data) do
              {:context, fence(token, data), byte_size(data)}
            else
              {:context, binary_note(token), 0}
            end

          _ ->
            :skip
        end
    end
  end

  defp image?(abs, size) when size > 0 do
    cond do
      size > Attachments.max_intake_bytes() ->
        false

      true ->
        case File.open(abs, [:read, :binary], &IO.binread(&1, 16)) do
          {:ok, header} when is_binary(header) ->
            match?({:ok, _}, Attachments.detect_media_type(header))

          _ ->
            false
        end
    end
  end

  defp image?(_abs, _size), do: false

  defp intake_image(abs, token, agent_id) when is_binary(agent_id) and agent_id != "" do
    case Attachments.intake(abs, agent_id) do
      {:ok, stored} -> {:attachment, Map.take(stored, [:path, :media_type, :sha256])}
      {:error, _} -> {:context, binary_note(token), 0}
    end
  end

  defp intake_image(_abs, token, _agent_id), do: {:context, binary_note(token), 0}

  defp dir_listing(root, token) do
    normalized =
      case String.trim_trailing(token, "/") do
        "" -> "."
        dir -> dir
      end

    entries =
      root
      |> Grep.list_files_in(normalized)
      |> Enum.take(@max_dir_entries)

    if entries == [] and Enum.any?(Path.split(normalized), &(&1 in Grep.junk_dirs())) do
      :skip
    else
      listed =
        entries
        |> Enum.map(&("- " <> &1))
        |> Enum.join("\n")

      more = if length(entries) == @max_dir_entries, do: "\n- …", else: ""

      {:context, "Mentioned directory `#{token}`:\n#{listed}#{more}", 0}
    end
  end

  defp fence(path, data) do
    body = String.trim_trailing(data, "\n")
    "```#{path}\n#{body}\n```"
  end

  defp too_large(path, size) do
    "Mentioned file `#{path}` (#{size} bytes) is too large to inline; read it from the project tree."
  end

  defp binary_note(path) do
    "Mentioned file `#{path}` is not inlineable text; read it from the project tree if needed."
  end

  defp text_file?(data) do
    not String.contains?(data, <<0>>) and String.valid?(data)
  end

  defp safe_join(root, rel) do
    cond do
      rel == "" or String.starts_with?(rel, "/") ->
        :error

      Enum.any?(Path.split(rel), &(&1 == ".." or &1 == "~")) ->
        :error

      true ->
        abs = Path.expand(rel, root)
        root_abs = Path.expand(root)

        if under?(abs, root_abs) do
          {:ok, abs}
        else
          :error
        end
    end
  end

  defp under?(path, root) do
    rel = Path.relative_to(path, root)
    rel != path and ".." not in Path.split(rel)
  end

  defp ancestor_dirs_for(path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan([], fn segment, acc -> acc ++ [segment] end)
    |> Enum.map(&Path.join/1)
    |> Enum.reject(&(&1 in ["", "."]))
  end
end
