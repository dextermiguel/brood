defmodule Brood.ServerTest do
  use ExUnit.Case, async: true

  alias Brood.Server.AgentRepl

  test "a REPL session preserves bindings between evaluations" do
    {:ok, repl} = AgentRepl.start_link()

    assert {:ok, "41"} = AgentRepl.eval(repl, "answer = 41")
    assert {:ok, "42"} = AgentRepl.eval(repl, "answer + 1")
  end

  test "a REPL evaluation captures stdout instead of writing to the transport" do
    {:ok, repl} = AgentRepl.start_link()

    assert {:ok, "hello:ok"} = AgentRepl.eval(repl, "IO.write(\"hello\")")
  end

  test "a REPL evaluation returns exceptions without terminating its session" do
    {:ok, repl} = AgentRepl.start_link()

    assert {:error, _reason} = AgentRepl.eval(repl, "raise \"boom\"")
    assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")
  end
end
