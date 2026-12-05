defmodule Brood.Server.Telegram.Render do
  @moduledoc false

  @activity_call_limit 20

  def render_activity(calls) do
    {visible, omitted} =
      if length(calls) > @activity_call_limit do
        {Enum.take(calls, -@activity_call_limit), length(calls) - @activity_call_limit}
      else
        {calls, 0}
      end

    visible_text = Enum.map_join(visible, "\n\n", &activity_line/1)

    if omitted > 0 do
      "… #{omitted} earlier tool calls\n" <> visible_text
    else
      visible_text
    end
  end

  # Mirrors the terminal client's tool-row status lifecycle (toolcall.go) with
  # Telegram-native emoji: the call-arrival (forming) state must stay visually
  # distinct from execution so users can see arguments streaming in before the
  # tool actually runs.
  def activity_line(call) do
    case call.status do
      :streaming -> "✍️ #{call.description}"
      :reviewing -> "🕵️ #{call.description}"
      :review_denied -> "❌ #{call.description}"
      :review_error -> "❌ #{call.description}"
      :running -> "⏳ #{call.description}"
      :complete -> "✅ #{call.description}"
      :error -> "❌ #{call.description}"
    end
  end
end
