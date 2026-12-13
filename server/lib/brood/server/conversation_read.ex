defmodule Brood.Server.ConversationRead do
  @moduledoc false

  alias Brood.Server.{AgentMetadata, Compaction, Conversation, ConversationStore, Todo}
  alias Brood.Server.Conversation.Usage

  @registry Brood.Server.AgentRegistry

  # Only the display layer sees archived rows. In particular, keep the frequent
  # internal agent snapshots, native session cursors and usage estimates on the
  # active segment. Old journals need no migration.
  def for_display(%{agent_id: id, messages: [head | _] = messages} = snapshot) do
    if Compaction.summary_row?(head),
      do: %{snapshot | messages: ConversationStore.with_history(id, messages)},
      else: snapshot
  end

  def for_display(snapshot), do: snapshot

  # Leave room for live state and protocol envelopes below the terminal's
  # frame ceiling. Even an unwindowed request may have older pages. Count raw
  # rows, not rendered bubbles, so before/through remain exact across pages.
  @page_bytes 12 * 1024 * 1024
  def bound_page(snapshot, page, omitted, total) do
    {rows, _} =
      page
      |> Enum.reverse()
      |> Enum.reduce_while({[], @page_bytes}, fn row, {rows, remaining} = acc ->
        row = bound_message_diff(row)
        bytes = IO.iodata_length(Jason.encode_to_iodata!(row)) + 1

        cond do
          bytes <= remaining ->
            {:cont, {[row | rows], remaining - bytes}}

          rows != [] ->
            {:halt, acc}

          # A single over-budget row must not block all earlier pages.
          bytes <= 2 * @page_bytes ->
            {:halt, {[row], 0}}

          true ->
            note = "Message too large to display; original retained in the transcript."
            preview = Map.take(row, [:role, :kind, :at, :call_id, :tool, :status])
            preview = if row[:role] == "tool", do: Map.put(preview, :code, ""), else: preview
            key = if row[:role] == "tool", do: :output, else: :text
            {:halt, {[Map.put(preview, key, note)], 0}}
        end
      end)

    omitted = omitted + length(page) - length(rows)

    Map.merge(snapshot, %{
      messages: rows,
      history_omitted: omitted,
      history_total: total,
      has_more: omitted > 0
    })
  end

  def transport(%{messages: rows} = snapshot) do
    omitted = Map.get(snapshot, :history_omitted, 0)
    bound_page(snapshot, rows, omitted, omitted + length(rows))
  end

  def get(id) do
    with :ok <- valid_id(id), true <- known?(id) do
      case Registry.lookup(@registry, id) do
        [{pid, _}] -> {:ok, Conversation.snapshot(pid)}
        [] -> {:ok, dormant(id)}
      end
    else
      false -> {:error, "unknown agent"}
      {:error, reason} -> {:error, reason}
    end
  end

  def known?(id) when is_binary(id) do
    File.exists?(AgentMetadata.path(id)) and AgentMetadata.load(id)[:deleted] != true
  end

  def known?(_), do: false

  def dormant(id) do
    agent_meta = AgentMetadata.load(id)
    {:ok, restored} = ConversationStore.load_with_context(id)
    messages = restored.messages

    conv_metadata =
      agent_meta
      |> Map.merge(Map.get(restored, :metadata, %{}))
      |> Usage.metadata_with_settings(agent_meta)

    limit = conv_metadata.context_limit

    context =
      Usage.context_summary(%{
        messages: messages,
        metadata: conv_metadata,
        settings: agent_meta
      })

    conv_metadata
    |> Map.merge(%{
      agent_id: id,
      context_limit: limit,
      messages: messages,
      input: restored.input,
      status: "idle",
      draft: nil,
      reasoning: nil,
      draft_seq: nil,
      reasoning_seq: nil,
      live_tools: [],
      run_started_at: nil,
      queue_count: 0,
      queued_messages: [],
      steer_count: 0,
      steered_messages: [],
      todos: Todo.read(id),
      goal: agent_meta[:goal] || "",
      goal_status: agent_meta[:goal_status] || "none",
      goal_turns: agent_meta[:goal_turns] || 0,
      permission_mode:
        Map.get(agent_meta, :permission_mode, Brood.Server.Permission.default_mode()),
      allow_outside_workdir: Map.get(agent_meta, :allow_outside_workdir, false),
      orchestrator: Map.get(agent_meta, :orchestrator, false),
      pending_manual_approvals: [],
      claude_session_compatible: false,
      claude_session_model: nil,
      context: context
    })
  end

  defp bound_message_diff(%{diff: [_ | _] = diff} = message),
    do: %{message | diff: Brood.Server.WorktreeDiff.cap_diff(diff)}

  defp bound_message_diff(%{"diff" => [_ | _] = diff} = message),
    do: %{message | "diff" => Brood.Server.WorktreeDiff.cap_diff(diff)}

  defp bound_message_diff(message), do: message

  defp valid_id(id) when is_binary(id) do
    if String.match?(id, ~r/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/),
      do: :ok,
      else: {:error, "invalid agent id"}
  end

  defp valid_id(_), do: {:error, "invalid agent id"}
end
