defmodule Brood.Server.Conversation.Messages do
  @moduledoc false
  # Provider-facing message shaping: replay filter, input items, sessions.

  alias Brood.Server.Conversation.{Inbox, Projection}
  alias Brood.Server.Mentions

  # The durable log also holds local-only records: streamed reasoning, run
  # failures, goal lifecycle notes, and potentially malformed legacy rows. They
  # are useful audit evidence but are never provider input. Use an allow-list so
  # an unknown/corrupt role cannot poison a later request after a restart.
  @provider_roles ["user", "assistant", "tool"]
  @session_providers ["claude_code", "antigravity", "codex"]

  def provider_roles, do: @provider_roles

  def replayable(messages), do: Enum.filter(messages, &(&1[:role] in @provider_roles))

  def projected_messages(state),
    do:
      Projection.projected_context(state.messages, Map.get(state.metadata, :projection),
        agent_id: Map.get(state, :id)
      )

  def compatible_provider_session?(%{
        settings: %{provider: provider, model: model},
        provider_session:
          %{
            provider: provider,
            model: model,
            session_id: session_id,
            cursor: cursor
          } = session,
        messages: messages
      })
      when provider in @session_providers and is_binary(session_id) and session_id != "" and
             is_integer(cursor) and cursor >= 0,
      do:
        session_version_compatible?(provider, session) and cursor <= length(replayable(messages))

  def compatible_provider_session?(_state), do: false

  def stored_provider_session_valid?(%{
        provider_session: %{session_id: session_id, cursor: cursor} = session,
        messages: messages
      })
      when is_binary(session_id) and session_id != "" and is_integer(cursor) and cursor >= 0,
      do:
        session_version_compatible?(Map.get(session, :provider), session) and
          cursor <= length(replayable(messages))

  def stored_provider_session_valid?(_state), do: false

  defp session_version_compatible?("antigravity", session),
    do: Map.get(session, :version) == Brood.Server.Antigravity.session_version()

  defp session_version_compatible?("codex", session),
    do: Brood.Server.Codex.session_compatible?(session)

  defp session_version_compatible?(_provider, _session), do: true

  # Muse exec starts fresh each turn and returns no native continuation. Never
  # use its cached input tail: rebuild from Brood's canonical projected history.
  def provider_input(%{settings: %{provider: "muse_code"}} = state),
    do: Enum.flat_map(projected_messages(state), &input_items/1)

  def provider_input(%{settings: %{provider: provider, model: model}} = state)
      when provider in @session_providers do
    messages = projected_messages(state)

    case state.provider_session do
      %{provider: ^provider, model: ^model, cursor: cursor, session_id: session_id} = session
      when is_integer(cursor) and cursor >= 0 and is_binary(session_id) and
             cursor <= length(messages) ->
        if session_version_compatible?(provider, session) do
          messages |> Enum.drop(cursor) |> Enum.flat_map(&input_items/1)
        else
          Enum.flat_map(messages, &input_items/1)
        end

      _ ->
        Enum.flat_map(messages, &input_items/1)
    end
  end

  def provider_input(%{
        context_provider: provider,
        context_model: model,
        settings: %{provider: provider, model: model},
        input: input
      })
      when is_binary(provider) and is_binary(model),
      do: input

  def provider_input(state), do: Enum.flat_map(projected_messages(state), &input_items/1)

  # Tool records are replayed natively as an assistant tool call followed by
  # the tool result, preserving structured provider turn semantics across restarts.
  def input_items(%{role: "tool", call_id: id} = tool) do
    description = tool[:description] || ""
    tool_name = tool[:tool] || "elixir_repl"
    code = tool[:code] || ""
    attachments = tool[:attachments] || []

    args =
      Jason.encode!(
        Jason.OrderedObject.new(
          description: description,
          code: code
        )
      )

    [
      %{
        type: "function_call",
        call_id: id,
        name: tool_name,
        arguments: args
      },
      %{
        type: "function_call_output",
        call_id: id,
        output: tool_function_output(tool[:output] || "", attachments)
      }
    ]
  end

  def input_items(message), do: [input_item(message)]

  def input_item(%{role: "tool"} = tool), do: input_items(tool)

  def input_item(%{role: role, text: text} = message) do
    content_type = if role == "assistant", do: "output_text", else: "input_text"
    body = if role == "user", do: Mentions.provider_text(message), else: text

    %{type: "message", role: role, content: [%{type: content_type, text: body}]}
    |> Inbox.put_attachments(message)
  end

  def input_item(%{type: _} = item), do: item
  def input_item(%{"type" => _} = item), do: item
  def input_item(item), do: item

  defp tool_function_output(output, []), do: output

  defp tool_function_output(output, attachments) when is_list(attachments) do
    images =
      Enum.flat_map(attachments, fn attachment ->
        case Brood.Server.Attachments.data_url(attachment) do
          {:ok, url} -> [%{type: "input_image", image_url: url}]
          :error -> []
        end
      end)

    if images == [], do: output, else: [%{type: "input_text", text: output}] ++ images
  end

  defp tool_function_output(output, _), do: output

  def goal_message_suffix(settings) do
    if Brood.Server.Goal.active?(settings),
      do: [%{role: "user", text: Brood.Server.Goal.reminder(settings.goal)}],
      else: []
  end

  def goal_input_suffix(settings) do
    Enum.map(goal_message_suffix(settings), &input_item/1)
  end

  # The live staleness nudge: a payload-only, ephemeral reminder appended beside
  # the goal suffix when the previous turn was work-heavy yet left an unfinished
  # plan untouched. Routed through Brood.Server.Reminder so it carries the
  # <system-reminder> tag, and — like the goal and identity suffixes — it is
  # added to the provider payload only, never to state.messages/JSONL/broadcast.
  def stale_nudge_message_suffix(true),
    do: [Brood.Server.Reminder.message(Brood.Server.Todo.stale_nudge_body())]

  def stale_nudge_message_suffix(_), do: []

  def stale_nudge_input_suffix(stale?) do
    Enum.map(stale_nudge_message_suffix(stale?), &input_item/1)
  end

  def goal_snapshot(settings) do
    %{
      goal: settings[:goal] || "",
      goal_status: settings[:goal_status] || "none",
      goal_turns: settings[:goal_turns] || 0
    }
  end
end
