defmodule Brood.Server.Goal do
  @moduledoc false

  @max_turns 20
  @max_chars 2_000
  @trailer_re ~r/<goal-status>\s*(continue|complete)\s*<\/goal-status>/i

  def max_turns, do: @max_turns

  def normalize_text(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" -> {:error, "goal text is empty"}
      String.length(text) > @max_chars -> {:error, "goal text is too long (max #{@max_chars})"}
      true -> {:ok, text}
    end
  end

  def normalize_text(_), do: {:error, "goal text is empty"}

  def reminder(goal) when is_binary(goal) do
    """
    ## Standing goal (active)
    #{goal}

    Work the next concrete step toward this goal.
    Before resting, end your final assistant message with exactly one trailer:
    <goal-status>continue</goal-status>
    or
    <goal-status>complete</goal-status>
    Use complete only when acceptance criteria are met; otherwise continue.
    Do not mention the trailer to the user.
    """
    |> String.trim()
    |> Brood.Server.Reminder.wrap()
  end

  def continuation_prompt(goal) when is_binary(goal) do
    """
    Standing goal remains active and incomplete:
    #{goal}

    Continue with the next concrete step. End with a <goal-status> trailer.
    """
    |> String.trim()
  end

  # Returns {clean_text, :continue | :complete | :missing}
  def split_status(text) when is_binary(text) do
    case Regex.scan(@trailer_re, text) |> List.last() do
      [full, status] ->
        clean =
          text
          |> String.replace(full, "")
          |> then(&Regex.replace(@trailer_re, &1, ""))
          |> String.trim()

        decision =
          case String.downcase(status) do
            "complete" -> :complete
            _ -> :continue
          end

        {clean, decision}

      _ ->
        {String.trim(text), :missing}
    end
  end

  def split_status(_), do: {"", :missing}

  def active?(%{goal: goal, goal_status: "active"})
      when is_binary(goal) and goal != "",
      do: true

  def active?(_), do: false
end
