defmodule Brood.Server.Conversation.ProjectionTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Conversation.Projection

  test "call-ID pruning changes provider context without changing the transcript" do
    messages = [
      %{role: "user", text: "investigate"},
      %{role: "tool", call_id: "waste", tool: "elixir_repl", output: "large dead end"},
      %{role: "tool", call_id: "answer", tool: "elixir_repl", output: "concrete result"},
      %{role: "reasoning", text: "local only"},
      %{role: "assistant", text: "done"}
    ]

    assert {:ok, projection} = Projection.prune_tool_calls(nil, messages, ["waste"])
    projected = Projection.projected_context(messages, projection)

    refute Enum.any?(projected, &(&1[:call_id] == "waste"))
    assert Enum.any?(projected, &(&1[:call_id] == "answer"))
    refute Enum.any?(projected, &(&1[:role] == "reasoning"))
    assert Enum.at(messages, 1).output == "large dead end"
  end

  test "projection survives JSON-shaped metadata and can restore calls" do
    messages = [%{role: "tool", call_id: "call-1", tool: "elixir_repl", output: "result"}]
    persisted = %{"pruned_tool_calls" => ["call-1"]}

    assert Projection.projected_context(messages, persisted) == []
    assert {:ok, restored} = Projection.restore_tool_calls(persisted, ["call-1"])
    assert Projection.projected_context(messages, restored) == messages
  end

  test "older tool outputs outside the recent tail are trimmed if exceeding threshold" do
    long_output = String.duplicate("line of verbose output\n", 50)

    messages = [
      %{role: "user", text: "step 1"},
      %{role: "tool", call_id: "tool-1", tool: "elixir_repl", output: long_output},
      %{role: "assistant", text: "next"},
      %{role: "tool", call_id: "tool-2", tool: "elixir_repl", output: "recent 1"},
      %{role: "tool", call_id: "tool-3", tool: "elixir_repl", output: "recent 2"}
    ]

    projected = Projection.projected_context(messages, nil, keep_tail: 2)
    assert length(projected) == 5

    [_, t1, _, t2, t3] = projected
    assert t1.output =~ "[output trimmed; result bound in REPL]"
    assert String.length(t1.output) < String.length(long_output)
    assert t2.output == "recent 1"
    assert t3.output == "recent 2"
  end

  test "pruning rejects unknown, active, and malformed call IDs" do
    messages = [%{role: "tool", call_id: "settled", output: "ok"}]

    assert {:error, {:unknown_tool_calls, ["active"]}} =
             Projection.prune_tool_calls(nil, messages, ["active"])

    assert {:error, :tool_calls_required} = Projection.prune_tool_calls(nil, messages, [])
    assert {:error, :invalid_tool_call_id} = Projection.prune_tool_calls(nil, messages, [nil])
  end

  test "older tool calls with bulky code are trimmed while preserving description and call_id" do
    bulky_code =
      String.duplicate(
        "x = 1 + 1
",
        80
      )

    short_code = String.duplicate("a", Projection.code_trim_threshold_chars())

    messages = [
      %{
        role: "tool",
        call_id: "old-with-desc",
        tool: "elixir_repl",
        description: "inspect big module",
        code: bulky_code,
        output: "ok"
      },
      %{
        role: "tool",
        call_id: "old-no-desc",
        tool: "elixir_repl",
        description: "   ",
        code: bulky_code,
        output: "ok"
      },
      %{
        role: "tool",
        call_id: "old-short-code",
        tool: "elixir_repl",
        description: "short script",
        code: short_code,
        output: "ok"
      },
      %{
        role: "tool",
        call_id: "recent-1",
        tool: "elixir_repl",
        description: "recent bulky",
        code: bulky_code,
        output: "recent"
      },
      %{
        role: "tool",
        call_id: "recent-2",
        tool: "elixir_repl",
        code: bulky_code,
        output: "recent"
      }
    ]

    projected = Projection.projected_context(messages, nil, keep_tail: 2)
    [t1, t2, t3, t4, t5] = projected

    assert t1.code ==
             "# inspect big module
# [code trimmed: #{String.length(bulky_code)} chars; call_id=old-with-desc]"

    assert t2.code ==
             "# [code trimmed: #{String.length(bulky_code)} chars; call_id=old-no-desc]"

    assert t3.code == short_code
    assert t4.code == bulky_code
    assert t5.code == bulky_code
    assert Enum.at(messages, 0).code == bulky_code
  end

  test "prune_keep_last prunes older settled calls, handles no-ops, and validates keep_last" do
    messages = [
      %{role: "user", text: "go"},
      %{role: "tool", call_id: "c1", output: "1"},
      %{role: "tool", call_id: "c2", output: "2"},
      %{role: "tool", call_id: "c3", output: "3"},
      %{role: "tool", call_id: "c4", output: "4"}
    ]

    assert {:ok, p1} = Projection.prune_keep_last(nil, messages, 2)
    assert p1.pruned_tool_calls == ["c1", "c2"]

    assert {:ok, p_all} = Projection.prune_keep_last(nil, messages, 0)
    assert p_all.pruned_tool_calls == ["c1", "c2", "c3", "c4"]

    assert {:ok, p_noop} = Projection.prune_keep_last(p1, messages, 4)
    assert p_noop == p1

    assert {:ok, p_noop2} = Projection.prune_keep_last(p1, messages, 10)
    assert p_noop2 == p1

    assert {:error, :invalid_keep_last} = Projection.prune_keep_last(nil, messages, -1)
    assert {:error, :invalid_keep_last} = Projection.prune_keep_last(nil, messages, "2")
    assert {:error, :invalid_keep_last} = Projection.prune_keep_last(nil, messages, nil)
  end

  test "collapses historical user and tool image attachments while keeping active-turn images inline" do
    old_user_att = %{
      path: "/tmp/old-user.png",
      media_type: "image/png",
      sha256: "aaa",
      bytes: 1_500_000
    }

    old_tool_att = %{
      path: "/tmp/old-see.png",
      media_type: "image/png",
      sha256: "bbb",
      bytes: 800_000
    }

    active_user_att = %{
      path: "/tmp/current.png",
      media_type: "image/png",
      sha256: "ccc",
      bytes: 500_000
    }

    active_tool_att = %{
      path: "/tmp/current-see.png",
      media_type: "image/png",
      sha256: "ddd",
      bytes: 400_000
    }

    messages = [
      %{role: "user", text: "check first screenshot", attachments: [old_user_att]},
      %{role: "tool", call_id: "t1", output: "inspected", attachments: [old_tool_att]},
      %{role: "assistant", text: "looks good"},
      %{role: "user", text: "now check this one", attachments: [active_user_att]},
      %{role: "tool", call_id: "t2", output: "new shot", attachments: [active_tool_att]}
    ]

    [u1, t1, a1, u2, t2] = Projection.projected_context(messages, nil)

    refute Map.has_key?(u1, :attachments)
    assert u1.text =~ "/tmp/old-user.png"
    assert u1.text =~ "Brood.see("

    refute Map.has_key?(t1, :attachments)
    assert t1.output =~ "/tmp/old-see.png"
    assert t1.output =~ "Brood.see("

    assert a1.text == "looks good"
    assert u2.attachments == [active_user_att]
    assert t2.attachments == [active_tool_att]

    # Once the assistant settles the second turn, its images also collapse.
    settled = messages ++ [%{role: "assistant", text: "done"}]
    projected_settled = Projection.projected_context(settled, nil)
    assert Enum.all?(projected_settled, fn m -> not Map.has_key?(m, :attachments) end)
  end

  test "spills oversized user text clips deterministically to disk with head preview and path handle" do
    big_clip =
      Enum.map_join(1..200, "\n", fn i -> "log line #{i}: " <> String.duplicate("x", 200) end)

    agent_id = "clip-test-#{System.unique_integer([:positive])}"
    messages = [%{role: "user", text: big_clip}]

    [projected1] = Projection.projected_context(messages, nil, agent_id: agent_id)
    [projected2] = Projection.projected_context(messages, nil, agent_id: agent_id)

    assert projected1.text == projected2.text
    assert byte_size(projected1.text) < byte_size(big_clip)
    assert String.starts_with?(projected1.text, "log line 1: ")
    assert [_, saved_path] = Regex.run(~r/large clip saved to ([^\s]+) \(/, projected1.text)
    assert File.read!(saved_path) == big_clip
    File.rm(saved_path)
  end
end
