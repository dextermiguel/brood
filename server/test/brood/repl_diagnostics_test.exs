defmodule Brood.ReplDiagnosticsTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentRepl, ReplDiagnostics}

  defp failure(source) do
    try do
      source
      |> Code.string_to_quoted!(file: "brood_agent_repl")
      |> Code.eval_quoted_with_env([], Code.env_for_eval(file: "brood_agent_repl"),
        file: "brood_agent_repl"
      )

      flunk("expected #{inspect(source)} to fail")
    rescue
      exception -> Exception.message(exception)
    end
  end

  test "closing delimiter sharing a line with text gets the own-line hint" do
    source = "brief = \"\"\"\nhello\nreport which.\"\"\"\n"
    hint = ReplDiagnostics.hint(source, failure(source))
    assert hint =~ "must be on a line of its own"
    assert hint =~ "the fix is at the end"
  end

  test "literal triple quotes terminating the heredoc early get the escape hint" do
    source =
      "brief = \"\"\"\npara one\n\"\"\"\npara two\n\"\"\"\nbrief"

    hint = ReplDiagnostics.hint(source, failure(source))
    assert hint =~ "terminated it early"
    assert hint =~ "Escape the first quote"
  end

  test "a heredoc that is simply never closed gets the generic terminator hint" do
    source = "brief = \"\"\"\nhello\n"
    hint = ReplDiagnostics.hint(source, failure(source))
    assert hint =~ "never closed"
    assert hint =~ "~S"
  end

  test "unintended interpolation in a plain heredoc suggests ~S" do
    source = "brief = \"\"\"\ncost is \#{unknown_var} dollars\n\"\"\"\n"
    hint = ReplDiagnostics.hint(source, failure(source))
    assert hint =~ "~S"
    assert hint =~ "interpolat"
  end

  test "a ~S heredoc containing \#{} is not blamed for an unrelated compile error" do
    source = "brief = ~S\"\"\"\ncost is \#{literal}\n\"\"\"\nundefined_thing + 1"
    assert ReplDiagnostics.hint(source, failure(source)) == nil
  end

  test "ordinary syntax errors are left untouched" do
    for source <- ["1 +", "if true do", "Enum.map([1,2]"] do
      message = failure(source)
      assert ReplDiagnostics.annotate(source, message) == message
    end
  end

  test "ordinary runtime errors are left untouched" do
    source = "raise \"boom\""
    message = failure(source)
    assert ReplDiagnostics.annotate(source, message) == message
  end

  test "the enriched hint reaches the agent through a real REPL eval" do
    {:ok, repl} = AgentRepl.start_link([])
    source = "x = \"\"\"\ntext\ntrailing.\"\"\"\n"

    assert {:error, reason} = AgentRepl.eval(repl, source)
    assert reason =~ "missing terminator"
    assert reason =~ "Hint: the heredoc closing \"\"\" must be on a line of its own"
  end

  test "an unbound variable names itself in the agent-visible error" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, reason} = AgentRepl.eval(repl, ~S|Brood.edit(unbound_thing, "a", "b")|)
    assert reason =~ ~s(undefined variable "unbound_thing")
    assert reason =~ "1"
  end

  test "every undefined variable in a failing eval is surfaced" do
    {:ok, repl} = AgentRepl.start_link([])

    source = """
    defmodule MultiDiagnosticProbe do
      def first, do: first_missing
      def second, do: second_missing
    end
    """

    assert {:error, reason} = AgentRepl.eval(repl, source)
    assert reason =~ ~s(undefined variable "first_missing")
    assert reason =~ ~s(undefined variable "second_missing")
  end

  test "a heredoc failure keeps its hint alongside the compiler diagnostic" do
    {:ok, repl} = AgentRepl.start_link([])
    source = "x = \"\"\"\ntext\n\"\"\"\nmissing_here + 1\n"

    assert {:error, reason} = AgentRepl.eval(repl, source)
    assert reason =~ ~s(undefined variable "missing_here")
  end

  test "an eval that only emits warnings still succeeds" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, "7"} = AgentRepl.eval(repl, "unused_inner = 1\n7\n")
  end

  test "diagnostics rendering is capped and reports the omitted count" do
    diagnostics =
      for line <- 1..8 do
        %{message: "undefined variable \"v#{line}\"", position: line, severity: :error}
      end

    reason = ReplDiagnostics.annotate("code", "cannot compile file", diagnostics)

    assert reason =~ "undefined variable \"v1\""
    assert reason =~ "undefined variable \"v5\""
    refute reason =~ "undefined variable \"v6\""
    assert reason =~ "and 3 more diagnostic(s)"
  end

  test "a plain failing eval through the REPL carries no heredoc hint" do
    {:ok, repl} = AgentRepl.start_link([])
    assert {:error, reason} = AgentRepl.eval(repl, "1 +")
    refute reason =~ "Hint:"
  end
end
