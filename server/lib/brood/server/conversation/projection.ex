defmodule Brood.Server.Conversation.Projection do
  @moduledoc """
  Persisted exclusions layered over the immutable conversation transcript.

  Tool calls are addressed by stable `call_id`; pruning changes only future
  provider input. The canonical JSONL transcript remains untouched.
  """

  alias Brood.Server.{Attachments, Paths}

  @provider_roles ["user", "assistant", "tool"]
  @default_keep_tail 2
  @trim_threshold_chars 400
  @code_trim_threshold_chars 600
  @preview_lines 3
  @user_clip_threshold_bytes 32_768
  @user_clip_preview_chars 2_048

  def provider_roles, do: @provider_roles
  def empty, do: %{pruned_tool_calls: []}
  def default_keep_tail, do: @default_keep_tail
  def trim_threshold_chars, do: @trim_threshold_chars
  def code_trim_threshold_chars, do: @code_trim_threshold_chars
  def user_clip_threshold_bytes, do: @user_clip_threshold_bytes
  def user_clip_preview_chars, do: @user_clip_preview_chars

  def projected_context(messages, projection, opts \\ []) when is_list(messages) do
    pruned = normalize(projection).pruned_tool_calls

    projected =
      messages
      |> Enum.reject(fn
        %{role: "tool", call_id: call_id} -> call_id in pruned
        %{role: role} -> role not in @provider_roles
        _ -> true
      end)
      |> Enum.map(&sanitize_tool_output/1)

    if Keyword.get(opts, :trim?, true) do
      projected
      |> trim_older_tool_outputs(Keyword.get(opts, :keep_tail, @default_keep_tail))
      |> collapse_older_attachments()
      |> spill_large_user_clips(opts)
    else
      projected
    end
  end

  @doc """
  Collapses image attachments from completed prior turns into compact text
  handles so base64 payloads never accumulate across turns. Images in the
  active turn (the trailing user message and any tool calls after it) stay
  inline.
  """
  def collapse_older_attachments(messages) when is_list(messages) do
    active_start = active_turn_start(messages)

    messages
    |> Enum.with_index()
    |> Enum.map(fn {msg, idx} ->
      if idx < active_start do
        collapse_message_attachments(msg)
      else
        msg
      end
    end)
  end

  defp active_turn_start([]), do: 0

  defp active_turn_start(messages) do
    case List.last(messages) do
      %{role: "assistant"} ->
        length(messages)

      _ ->
        messages
        |> Enum.with_index()
        |> Enum.reverse()
        |> Enum.find_value(0, fn
          {%{role: "user"}, idx} -> idx
          _ -> nil
        end)
    end
  end

  defp collapse_message_attachments(msg) when is_map(msg) do
    case Attachments.from_message(msg) do
      [] ->
        msg

      attachments ->
        notes = Enum.map_join(attachments, "\n", &Attachments.handle_note/1)

        msg
        |> Map.delete(:attachments)
        |> Map.delete("attachments")
        |> append_attachment_notes(notes)
    end
  end

  defp append_attachment_notes(%{role: "tool", output: output} = msg, notes)
       when is_binary(output) do
    joined = if String.trim(output) == "", do: notes, else: output <> "\n" <> notes
    %{msg | output: joined}
  end

  defp append_attachment_notes(%{text: text} = msg, notes) when is_binary(text) do
    joined = if String.trim(text) == "", do: notes, else: text <> "\n" <> notes
    %{msg | text: joined}
  end

  defp append_attachment_notes(msg, _notes), do: msg

  @doc """
  Spills oversized user text clips (> 32 KB by default) to a deterministic
  per-agent file on disk and projects a short head preview plus path handle
  to the model. The durable transcript retains the full user text.
  """
  def spill_large_user_clips(messages, opts \\ []) when is_list(messages) do
    threshold = Keyword.get(opts, :user_clip_threshold_bytes, @user_clip_threshold_bytes)
    preview_chars = Keyword.get(opts, :user_clip_preview_chars, @user_clip_preview_chars)
    agent_id = Keyword.get(opts, :agent_id)

    Enum.map(messages, fn
      %{role: "user", text: text} = msg when is_binary(text) and byte_size(text) > threshold ->
        path = persist_user_clip(text, agent_id)
        line_count = text |> String.split("\n") |> length()
        preview = String.slice(text, 0, preview_chars)

        marker =
          "\n[... large clip saved to #{path} (#{byte_size(text)} bytes, #{line_count} lines) — inspect with File.read!/1 or grep]"

        # The end of a mechanical handoff contains the current todos, active
        # request, latest steering and next-action instruction. A modest tail
        # preview keeps those available even when the model wrote a huge body.
        tail =
          if msg[:kind] == "summary",
            do: "\n" <> String.slice(text, -7_000, 7_000),
            else: ""

        %{msg | text: preview <> marker <> tail}

      msg ->
        msg
    end)
  end

  defp persist_user_clip(text, agent_id) do
    sha12 = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 12)

    path =
      Path.join([
        Paths.state_dir(),
        "agents",
        agent_id || "agent",
        "outputs",
        "clip-#{sha12}.txt"
      ])

    unless File.regular?(path) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    path
  end

  def trim_older_tool_outputs(messages, keep_tail \\ @default_keep_tail) when is_list(messages) do
    tool_indices =
      messages
      |> Enum.with_index()
      |> Enum.filter(fn {msg, _idx} -> msg[:role] == "tool" end)
      |> Enum.map(&elem(&1, 1))

    total = length(tool_indices)

    if total > keep_tail do
      trim_set = tool_indices |> Enum.take(total - keep_tail) |> MapSet.new()

      messages
      |> Enum.with_index()
      |> Enum.map(fn {msg, idx} ->
        if MapSet.member?(trim_set, idx) do
          trim_tool_message(msg)
        else
          msg
        end
      end)
    else
      messages
    end
  end

  defp trim_tool_message(%{role: "tool"} = tool) do
    tool
    |> maybe_trim_output()
    |> maybe_trim_code()
  end

  defp trim_tool_message(tool), do: tool

  defp maybe_trim_output(%{output: output} = tool) when is_binary(output) do
    if String.length(output) > @trim_threshold_chars do
      %{tool | output: trim_output_text(output)}
    else
      tool
    end
  end

  defp maybe_trim_output(tool), do: tool

  defp maybe_trim_code(%{code: code} = tool) when is_binary(code) do
    len = String.length(code)

    if len > @code_trim_threshold_chars do
      %{tool | code: trim_code_text(len, tool[:description], tool[:call_id])}
    else
      tool
    end
  end

  defp maybe_trim_code(tool), do: tool

  defp trim_code_text(len, description, call_id) do
    call_label = if is_binary(call_id) and call_id != "", do: call_id, else: "unknown"
    summary = "# [code trimmed: #{len} chars; call_id=#{call_label}]"

    if is_binary(description) and String.trim(description) != "" do
      clean_desc = description |> String.trim() |> String.replace(~r/\s+/, " ")
      "# #{clean_desc}\n#{summary}"
    else
      summary
    end
  end

  def trim_output_text(text) when is_binary(text) do
    if String.length(text) > @trim_threshold_chars do
      context_tag =
        case Regex.run(~r/<tool-context[^>]+>/, text) do
          [tag] -> "\n\n" <> tag
          _ -> ""
        end

      lines = String.split(text, "\n")

      preview =
        lines
        |> Enum.take(@preview_lines)
        |> Enum.join("\n")
        |> String.slice(0, @trim_threshold_chars)

      preview <> "\n\n[output trimmed; result bound in REPL]" <> context_tag
    else
      text
    end
  end

  def trim_output_text(text), do: text

  @doc false
  def sanitize_tool_output(%{role: "tool", output: output} = tool) when is_binary(output) do
    case strip_inline_mcp_images(output) do
      {:stripped, cleaned} -> %{tool | output: cleaned}
      :unchanged -> tool
    end
  end

  def sanitize_tool_output(msg), do: msg

  defp strip_inline_mcp_images(output) when is_binary(output) do
    case Brood.Server.McpImages.sanitize(output, "\n") do
      {:stripped, cleaned, _stats} -> {:stripped, cleaned}
      :unchanged -> :unchanged
    end
  end

  def normalize(nil), do: empty()

  def normalize(raw) when is_map(raw) do
    pruned = Map.get(raw, :pruned_tool_calls, Map.get(raw, "pruned_tool_calls", []))
    %{pruned_tool_calls: normalize_call_ids(pruned)}
  end

  def normalize(_), do: empty()

  def prune_tool_calls(projection, messages, call_ids) when is_list(messages) do
    projection = normalize(projection)

    with {:ok, call_ids} <- validate_call_ids(call_ids),
         :ok <- ensure_calls_exist(messages, call_ids) do
      {:ok, %{pruned_tool_calls: Enum.uniq(projection.pruned_tool_calls ++ call_ids)}}
    end
  end

  def prune_keep_last(projection, messages, keep_last)
      when is_list(messages) and is_integer(keep_last) and keep_last >= 0 do
    projection = normalize(projection)

    settled_ids =
      messages
      |> Enum.filter(
        &(&1[:role] == "tool" and is_binary(&1[:call_id]) and String.trim(&1[:call_id]) != "")
      )
      |> Enum.map(& &1.call_id)

    total = length(settled_ids)

    if total <= keep_last do
      {:ok, projection}
    else
      to_prune = Enum.take(settled_ids, total - keep_last)
      {:ok, %{pruned_tool_calls: Enum.uniq(projection.pruned_tool_calls ++ to_prune)}}
    end
  end

  def prune_keep_last(_projection, messages, _keep_last) when is_list(messages),
    do: {:error, :invalid_keep_last}

  def restore_tool_calls(projection, call_ids) do
    projection = normalize(projection)

    with {:ok, call_ids} <- validate_call_ids(call_ids) do
      {:ok, %{pruned_tool_calls: Enum.reject(projection.pruned_tool_calls, &(&1 in call_ids))}}
    end
  end

  defp validate_call_ids(call_ids) when is_list(call_ids) do
    normalized = normalize_call_ids(call_ids)

    cond do
      call_ids == [] -> {:error, :tool_calls_required}
      length(normalized) != length(call_ids) -> {:error, :invalid_tool_call_id}
      true -> {:ok, normalized}
    end
  end

  defp validate_call_ids(_), do: {:error, :tool_calls_required}

  defp ensure_calls_exist(messages, call_ids) do
    settled =
      messages
      |> Enum.filter(&(&1[:role] == "tool" and is_binary(&1[:call_id])))
      |> MapSet.new(& &1.call_id)

    case Enum.reject(call_ids, &MapSet.member?(settled, &1)) do
      [] -> :ok
      missing -> {:error, {:unknown_tool_calls, missing}}
    end
  end

  defp normalize_call_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
  end

  defp normalize_call_ids(_), do: []
end
