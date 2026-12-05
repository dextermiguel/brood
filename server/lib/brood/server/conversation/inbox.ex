defmodule Brood.Server.Conversation.Inbox do
  @moduledoc """
  Pure inbox/steer shaping: turn queued items into durable user-role messages
  and classify daemon-origin traffic.

  The Conversation GenServer owns enqueue persistence, drain ordering, and
  broadcast; this module only transforms data.
  """

  @doc """
  Daemon-origin senders (job notices today) must not share the user inbox —
  that lane is the terminal QUEUE. Keep the allow-list tight.
  """
  def daemon_sender?("background"), do: true
  def daemon_sender?(_sender), do: false

  def delivery_lane("background"), do: "daemon"
  def delivery_lane(sender) when sender in ["user", "goal"], do: "inbox"
  def delivery_lane(_sender), do: "steer"

  def daemon_item?(%{lane: "daemon"}), do: true
  def daemon_item?(%{sender: sender}), do: daemon_sender?(sender)
  def daemon_item?(_item), do: false

  def steer_item?(%{lane: "steer"}), do: true
  def steer_item?(%{lane: "inbox"}), do: false
  def steer_item?(%{sender: sender}), do: delivery_lane(sender) == "steer"
  def steer_item?(_item), do: false

  @doc """
  Shape one inbox/steer/daemon item into the durable transcript message the
  provider and TUI will see.
  """
  def to_message(%{sender: "user", text: text} = item) do
    %{role: "user", text: text}
    |> put_attachments(item)
    |> put_mention_context(item)
    |> put_at(item)
  end

  def to_message(%{sender: "goal", text: text} = item) do
    %{role: "user", text: text}
    |> put_at(item)
  end

  # An image the agent pulled in for itself with `Brood.see/2`. The role stays
  # "user" because that is the only role that carries image content to a
  # provider, and `put_attachments` is what actually attaches the bytes.
  def to_message(%{sender: "vision", text: text} = item) do
    caption = String.trim(text)
    body = if caption == "", do: "[vision]", else: "[vision]\n\n" <> caption

    %{role: "user", text: body}
    |> put_attachments(item)
    |> put_at(item)
  end

  # A finished background job reports itself here. Provider role stays "user"
  # so replayable/1 includes it; `kind` is the origin the terminal paints from.
  def to_message(%{sender: "background", text: text} = item) do
    %{role: "user", kind: "background", text: "[background job]\n\n" <> text}
    |> put_at(item)
  end

  def to_message(%{sender: sender, text: text, hops: hops} = item) do
    suffix =
      if hops <= 0,
        do: "\n\n[Hop limit reached: do not automatically forward or reply to this message.]",
        else: ""

    %{role: "user", text: "[from: #{sender}]\n\n#{text}" <> suffix}
    |> put_at(item)
  end

  defp put_at(target, source) do
    case Map.get(source, :at) || Map.get(source, "at") do
      at when is_binary(at) and at != "" -> Map.put(target, :at, at)
      _ -> target
    end
  end

  @doc "Copy normalized attachments from `source` onto `target` when present."
  def put_attachments(target, source) do
    case Brood.Server.Attachments.from_message(source) do
      [] -> target
      attachments -> Map.put(target, :attachments, attachments)
    end
  end

  @doc "Copy a non-blank mention_context from `source` onto `target` when present."
  def put_mention_context(target, source) do
    case Map.get(source, :mention_context) || Map.get(source, "mention_context") do
      ctx when is_binary(ctx) and ctx != "" -> Map.put(target, :mention_context, ctx)
      _ -> target
    end
  end

  @doc "True when any of the three delivery lanes has work."
  def pending?(inbox, steer_queue, daemon_inbox)
      when is_list(inbox) and is_list(steer_queue) and is_list(daemon_inbox) do
    inbox != [] or steer_queue != [] or daemon_inbox != []
  end
end
