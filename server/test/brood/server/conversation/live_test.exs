defmodule Brood.Server.Conversation.LiveTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Conversation.Live

  test "start_tool adopts a forming pending row instead of duplicating" do
    forming = %{
      call_id: "streaming",
      tool: "elixir_repl",
      description: nil,
      code: "1+",
      output: "",
      status: "pending",
      seq: 0
    }

    {tools, seq} = Live.start_tool([forming], 1, "real-id", %{tool: "elixir_repl", code: "1+1"})
    assert seq == 2
    assert [%{call_id: "real-id", status: "running", code: "1+1"}] = tools
  end

  test "drop_tool removes by call_id" do
    tools = [%{call_id: "a"}, %{call_id: "b"}]
    assert [%{call_id: "b"}] = Live.drop_tool(tools, "a")
  end

  test "strip_committed removes only an exact draft prefix" do
    assert Live.strip_committed("hello world", "hello ") == "world"
    assert Live.strip_committed("hello world", "nope") == "hello world"
  end

  test "cancelled_tool_message defaults empty output to cancelled" do
    live = %{
      tool: "elixir_repl",
      call_id: "c1",
      code: "1",
      description: "add",
      output: ""
    }

    msg = Live.cancelled_tool_message(live)
    assert msg.status == "cancelled"
    assert msg.output == "cancelled"
  end

  test "settled_at_boundary? trims before compare" do
    assert Live.settled_at_boundary?("hi\n", "hi")
    refute Live.settled_at_boundary?("hi", "bye")
  end
end
