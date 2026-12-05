defmodule Brood.Server.ReplDiagnostics do
  @moduledoc """
  Enriches REPL evaluation errors caused by well-known Elixir heredoc
  pitfalls with targeted, actionable guidance.

  Agents repeatedly lose evaluations to a handful of heredoc mistakes whose
  compiler errors are misleading (a terminator problem at the end of the
  source is reported as "missing terminator" pointing at the opening line).
  This module inspects the failed source together with the error message,
  classifies which pitfall applies, and appends a hint. It never rewrites
  the agent's code - it diagnoses, it does not repair.
  """

  @doc """
  Returns `reason` unchanged, or `reason` with a targeted heredoc hint
  appended when the failure matches a known heredoc pitfall.
  """
  @spec annotate(String.t(), String.t()) :: String.t()
  def annotate(source, reason) when is_binary(source) and is_binary(reason),
    do: annotate(source, reason, [])

  @doc """
  Same as `annotate/2`, but also folds compiler diagnostics captured by
  `Code.with_diagnostics/1` into the reason.

  Compile errors raised by `Code.eval_quoted_with_env/4` carry only
  "cannot compile file (errors have been logged)" - the actual diagnostic
  (the undefined variable and its line) is logged out of band, where an
  agent cannot read it. Rendering the diagnostics here puts the real cause
  in front of the agent that has to fix it.
  """
  @spec annotate(String.t(), String.t(), [map()]) :: String.t()
  def annotate(source, reason, diagnostics)
      when is_binary(source) and is_binary(reason) and is_list(diagnostics) do
    detailed = with_diagnostics(reason, diagnostics)

    case hint(source, reason) do
      nil -> detailed
      hint -> detailed <> "\nHint: " <> hint
    end
  end

  @max_diagnostics 5

  defp with_diagnostics(reason, diagnostics) do
    rendered =
      diagnostics
      |> Enum.filter(&is_map/1)
      |> Enum.sort_by(&if(Map.get(&1, :severity) == :error, do: 0, else: 1))
      |> Enum.map(&render_diagnostic/1)
      |> Enum.reject(&(&1 == nil or String.contains?(reason, &1)))
      |> Enum.uniq()

    case rendered do
      [] ->
        reason

      all ->
        shown = Enum.take(all, @max_diagnostics)
        omitted = length(all) - length(shown)
        suffix = if omitted > 0, do: ["\n  ... and #{omitted} more diagnostic(s)"], else: []

        Enum.join([reason | Enum.map(shown, &("\n  " <> &1))] ++ suffix, "")
    end
  end

  defp render_diagnostic(%{message: message} = diagnostic) when is_binary(message) do
    file = diagnostic |> Map.get(:file) |> to_display_file()
    severity = diagnostic |> Map.get(:severity, :error) |> to_string()

    location =
      [file, position(Map.get(diagnostic, :position))]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(":")

    case location do
      "" -> severity <> ": " <> message
      location -> location <> ": " <> severity <> ": " <> message
    end
  end

  defp render_diagnostic(_), do: nil

  defp to_display_file(file) when is_binary(file) and file != "", do: Path.basename(file)
  defp to_display_file(_), do: nil

  defp position({line, column}) when is_integer(line) and is_integer(column),
    do: "#{line}:#{column}"

  defp position(line) when is_integer(line) and line > 0, do: Integer.to_string(line)
  defp position(_), do: nil

  @doc """
  Classifies a failed evaluation and returns a targeted hint, or `nil` when
  no known heredoc pitfall applies (ordinary errors are left untouched).
  """
  @spec hint(String.t(), String.t()) :: String.t() | nil
  def hint(source, reason) when is_binary(source) and is_binary(reason) do
    cond do
      heredoc_terminator_error?(reason) and inline_closing_attempt?(source) ->
        "the heredoc closing \"\"\" must be on a line of its own - " <>
          "`text.\"\"\"` at the end of a line does not close the heredoc. " <>
          "The error points at the opening line, but the fix is at the end: " <>
          "put the final \"\"\" alone on its own line."

      heredoc_terminator_error?(reason) and early_termination?(source) ->
        "a line beginning with \"\"\" closes the heredoc, so triple quotes " <>
          "inside the content terminated it early and the rest was parsed " <>
          "as code. Escape the first quote of such lines (\\\"\"\") or " <>
          "assemble the string another way."

      heredoc_terminator_error?(reason) ->
        "a heredoc opened with \"\"\" was never closed - add the closing " <>
          "\"\"\" on its own line at the end. For literal prose, briefs, " <>
          "code, or JSON, prefer ~S\"\"\" so \#{} and backslashes pass " <>
          "through unmodified."

      compile_failure?(reason) and plain_heredoc_with_interpolation?(source) ->
        "a plain \"\"\" heredoc interpolates \#{...}. If that \#{...} was " <>
          "meant as literal text (prose, code, JSON), use a ~S\"\"\" " <>
          "heredoc, which disables interpolation and escapes."

      true ->
        nil
    end
  end

  defp heredoc_terminator_error?(reason),
    do: reason =~ ~s(missing terminator: ") and reason =~ "heredoc"

  defp compile_failure?(reason),
    do: reason =~ "cannot compile" or reason =~ "undefined variable"

  # A line whose text ends with `"""` immediately after ordinary content
  # (prose, punctuation) is an attempted inline close. Genuine openers also
  # end lines with `"""`, but there the delimiter follows an operator,
  # bracket, comma, `do`, or a sigil - never prose.
  defp inline_closing_attempt?(source) do
    source
    |> String.split("\n")
    |> Enum.any?(fn line ->
      trimmed = String.trim(line)

      String.ends_with?(trimmed, ~s(""")) and trimmed != ~s(""") and
        not opener_line?(trimmed)
    end)
  end

  defp opener_line?(trimmed) do
    before = trimmed |> String.trim_trailing(~s(""")) |> String.trim_trailing()

    before == "" or String.ends_with?(before, ["=", "(", "[", "{", ",", "do", "->", "<>"]) or
      String.match?(before, ~r/~[a-zA-Z]+$/)
  end

  # More bare `"""` terminator lines than opener lines means some terminator
  # was really heredoc content that closed the string early.
  defp early_termination?(source) do
    lines = source |> String.split("\n") |> Enum.map(&String.trim/1)
    bare = Enum.count(lines, &(&1 == ~s(""")))

    openers =
      Enum.count(lines, fn line ->
        String.ends_with?(line, ~s(""")) and line != ~s(""") and opener_line?(line)
      end)

    bare > openers
  end

  # Scans for a plain (non-sigil) heredoc whose body contains `\#{`.
  defp plain_heredoc_with_interpolation?(source) do
    source
    |> String.split("\n")
    |> scan_heredocs(:code)
  end

  defp scan_heredocs([], _state), do: false

  defp scan_heredocs([line | rest], :code) do
    trimmed = String.trim(line)

    cond do
      String.ends_with?(trimmed, ~s(""")) and String.match?(trimmed, ~r/~[a-zA-Z]+"""$/) ->
        scan_heredocs(rest, :sigil_heredoc)

      String.ends_with?(trimmed, ~s(""")) and trimmed != ~s(""") ->
        scan_heredocs(rest, :plain_heredoc)

      true ->
        scan_heredocs(rest, :code)
    end
  end

  defp scan_heredocs([line | rest], state) when state in [:plain_heredoc, :sigil_heredoc] do
    trimmed = String.trim(line)

    cond do
      String.starts_with?(trimmed, ~s(""")) -> scan_heredocs(rest, :code)
      state == :plain_heredoc and String.contains?(line, "\#{") -> true
      true -> scan_heredocs(rest, state)
    end
  end
end
