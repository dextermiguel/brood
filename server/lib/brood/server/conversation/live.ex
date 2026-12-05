defmodule Brood.Server.Conversation.Live do
  @moduledoc """
  Pure live-turn buffer transforms: tool call rows, draft/reasoning stamping,
  and cancelled-tool tombstones.

  Conversation owns store writes and broadcasts; this module only reshapes the
  in-memory live buffers.
  """

  @doc """
  Start (or adopt) a live tool row for `call_id`. Returns `{live_tools, live_seq}`.

  Handles provider id-churn: if a forming (pending) row exists for the same
  tool under a placeholder id, re-key it rather than opening a duplicate.
  """
  def start_tool(live_tools, live_seq, call_id, event)
      when is_list(live_tools) and is_integer(live_seq) do
    update = fn live ->
      %{live | code: event[:code] || live.code, status: "running"}
    end

    cond do
      Enum.any?(live_tools, &(&1.call_id == call_id)) ->
        upsert_tool(live_tools, live_seq, call_id, event, update)

      index = forming_index(live_tools, event[:tool]) ->
        live_tools =
          List.update_at(live_tools, index, fn live ->
            live
            |> Map.put(:call_id, call_id)
            |> Map.put(:description, event[:description] || live.description)
            |> update.()
          end)

        {live_tools, live_seq + 1}

      true ->
        upsert_tool(live_tools, live_seq, call_id, event, update)
    end
  end

  @doc "Insert or update a live tool row. Returns `{live_tools, live_seq}`."
  def upsert_tool(live_tools, live_seq, call_id, event, update)
      when is_list(live_tools) and is_integer(live_seq) and is_function(update, 1) do
    live_tools =
      case Enum.find_index(live_tools, &(&1.call_id == call_id)) do
        nil ->
          seed = %{
            call_id: call_id,
            tool: event[:tool] || "elixir_repl",
            description: event[:description],
            code: "",
            output: "",
            status: "pending",
            seq: live_seq
          }

          live_tools ++ [update.(seed)]

        index ->
          List.update_at(live_tools, index, fn live ->
            live
            |> Map.put(:description, event[:description] || live.description)
            |> update.()
          end)
      end

    {live_tools, live_seq + 1}
  end

  @doc "Drop the live tool row with `call_id`, if any."
  def drop_tool(live_tools, call_id) when is_list(live_tools),
    do: Enum.reject(live_tools, &(&1.call_id == call_id))

  @doc """
  Stamp a live buffer's sequence on the empty → non-empty transition.
  Returns `{buffer_seq, live_seq}` (buffer_seq may be unchanged).
  """
  def stamp_start(buffer, buffer_seq, live_seq) when is_binary(buffer) and is_integer(live_seq) do
    if buffer == "" do
      {live_seq, live_seq + 1}
    else
      {buffer_seq, live_seq}
    end
  end

  @doc "Index of the oldest still-forming (pending) row for `tool`, or nil."
  def forming_index(live_tools, tool) when is_list(live_tools) do
    tool = tool || "elixir_repl"
    Enum.find_index(live_tools, &(&1.status == "pending" and &1.tool == tool))
  end

  @doc """
  Whether an incoming `message.completed` only re-reports prose already
  committed at a tool boundary.
  """
  def settled_at_boundary?(settled, text) when is_binary(settled) and is_binary(text),
    do: String.trim(settled) == String.trim(text)

  def settled_at_boundary?(_settled, _text), do: false

  @doc """
  Drop the exact committed draft prefix from a final run text so boundary prose
  is not stored twice.
  """
  def strip_committed(text, "") when is_binary(text), do: text

  def strip_committed(text, committed) when is_binary(text) and is_binary(committed) do
    if String.starts_with?(text, committed) do
      text
      |> binary_part(byte_size(committed), byte_size(text) - byte_size(committed))
      |> String.trim_leading()
    else
      text
    end
  end

  def strip_committed(text, _committed), do: text

  @doc "Build a cancelled tool tombstone message from a live row."
  def cancelled_tool_message(live) when is_map(live) do
    output =
      case live.output do
        output when is_binary(output) and output != "" -> output
        _ -> "cancelled"
      end

    %{
      role: "tool",
      tool: live.tool,
      call_id: live.call_id,
      code: live.code,
      description: live.description,
      status: "cancelled",
      output: output
    }
  end

  @doc "Assistant message from a non-blank draft buffer, or nil."
  def draft_message(draft) when is_binary(draft) do
    if String.trim(draft) == "", do: nil, else: %{role: "assistant", text: draft}
  end

  def draft_message(_), do: nil

  @doc "Reasoning message from a non-blank buffer, or nil."
  def reasoning_message(buffer) when is_binary(buffer) do
    if String.trim(buffer) == "", do: nil, else: %{role: "reasoning", text: buffer}
  end

  def reasoning_message(_), do: nil
end
