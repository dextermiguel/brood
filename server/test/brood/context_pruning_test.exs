defmodule Brood.Server.ContextPruningTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Conversation, ConversationStore, ToolFeedback}
  alias Brood.Server.Conversation.Projection

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    previous_id = Process.get(:brood_agent_id)

    on_exit(fn ->
      Process.put(:brood_agent_id, previous_id)
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "Brood.prune persists call-ID exclusions without rewriting durable history" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)
    _ = Agents.context(agent.id)
    pid = :sys.get_state(Agents).agents[agent.id]

    messages = [
      %{role: "user", text: "find the answer"},
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "rabbit-hole",
        code: "inspect_everything()",
        status: "success",
        output: String.duplicate("waste ", 400)
      },
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "concrete-result",
        code: "read_answer()",
        status: "success",
        output: "42"
      }
    ]

    :ok = Conversation.seed_transcript(messages, pid)

    assert {:ok, result} = Brood.prune(tool_calls: ["rabbit-hole"])
    assert result.reclaimed_tokens_estimate > 0
    assert result.pruned_tool_calls == ["rabbit-hole"]

    assert {:ok, snapshot} = Agents.snapshot(agent.id)
    assert snapshot.messages == messages

    assert {:ok, restored} = ConversationStore.load_with_context(agent.id)
    assert Projection.normalize(restored.metadata.projection).pruned_tool_calls == ["rabbit-hole"]

    assert {:ok, unpruned} = Brood.unprune(tool_calls: ["rabbit-hole"])
    assert unpruned.pruned_tool_calls == []
  end

  @tag :tmp_dir
  test "Brood.prune(keep_last: n) prunes older calls, supports keep_last: 0 and no-ops, and can be unpruned" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    Process.put(:brood_agent_id, agent.id)
    _ = Agents.context(agent.id)
    pid = :sys.get_state(Agents).agents[agent.id]

    messages = [
      %{role: "user", text: "work"},
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "call-1",
        code: "step_1()",
        status: "success",
        output: String.duplicate("old-1 ", 200)
      },
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "call-2",
        code: "step_2()",
        status: "success",
        output: String.duplicate("old-2 ", 200)
      },
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "call-3",
        code: "step_3()",
        status: "success",
        output: "recent"
      }
    ]

    :ok = Conversation.seed_transcript(messages, pid)

    assert {:error, :invalid_keep_last} = Brood.prune(keep_last: -1)
    assert {:error, :invalid_keep_last} = Brood.prune(keep_last: "1")

    assert {:ok, noop} = Brood.prune(keep_last: 5)
    assert noop.pruned_tool_calls == []
    assert noop.reclaimed_tokens_estimate == 0

    assert {:ok, kept_one} = Brood.prune(keep_last: 1)
    assert kept_one.pruned_tool_calls == ["call-1", "call-2"]
    assert kept_one.reclaimed_tokens_estimate > 0

    assert {:ok, snapshot} = Agents.snapshot(agent.id)
    assert snapshot.messages == messages
    projected = Conversation.projected_context(snapshot.messages, snapshot[:projection])
    assert Enum.map(Enum.filter(projected, &(&1[:role] == "tool")), & &1.call_id) == ["call-3"]

    assert {:ok, restored} = ConversationStore.load_with_context(agent.id)

    assert Projection.normalize(restored.metadata.projection).pruned_tool_calls == [
             "call-1",
             "call-2"
           ]

    assert {:ok, unpruned} = Brood.unprune(tool_calls: ["call-1"])
    assert unpruned.pruned_tool_calls == ["call-2"]

    assert {:ok, kept_zero} = Brood.prune(keep_last: 0)
    assert kept_zero.pruned_tool_calls == ["call-2", "call-1", "call-3"]
  end

  @tag :tmp_dir
  test "pruning during a tool turn does not abort the turn or restart inference" do
    parent = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)
    _ = Agents.context(agent.id)
    source_pid = :sys.get_state(Agents).agents[agent.id]

    :ok =
      Conversation.seed_transcript(
        [
          %{role: "user", text: "investigate"},
          %{
            role: "tool",
            tool: "elixir_repl",
            call_id: "discard-me",
            code: "rabbit_hole()",
            status: "success",
            output: String.duplicate("dead end ", 100)
          }
        ],
        source_pid
      )

    inference = fn messages, _on_delta, on_tool, _halt? ->
      turn = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})

      if turn == 1 do
        assert {:ok, %{pruned_tool_calls: ["discard-me"]}} =
                 Brood.prune(tool_calls: ["discard-me"])

        on_tool.(%{event: "metadata.updated", metadata: %{input_tokens: 1_000}})

        on_tool.(%{
          event: "tool.completed",
          tool: "elixir_repl",
          call_id: "prune-call",
          code: "Brood.prune(tool_calls: [\"discard-me\"])",
          description: "drop a dead end",
          status: "success",
          output: "pruned"
        })

        send(parent, {:turn_1_finished, messages})
        {:ok, %{text: "finished turn naturally", metadata: %{input_tokens: 1_000}}}
      else
        send(parent, {:unexpected_turn, turn})
        {:ok, %{text: "unexpected", metadata: %{input_tokens: 500}}}
      end
    end

    :sys.replace_state(source_pid, &Map.put(&1, :inference, inference))
    assert {:ok, _} = Agents.submit(agent.id, "clean up before finishing")

    assert_receive {:turn_1_finished, _messages}, 2_000
    refute_receive {:unexpected_turn, _}, 500

    assert {:ok, snapshot} = Agents.snapshot(agent.id)
    assert Enum.any?(snapshot.messages, &(&1[:call_id] == "discard-me"))
    assert Enum.any?(snapshot.messages, &(&1[:call_id] == "prune-call"))

    # Future projected context excludes discard-me:
    projected = Conversation.projected_context(snapshot.messages, snapshot[:projection])
    refute Enum.any?(projected, &(&1[:call_id] == "discard-me"))
    assert Enum.any?(projected, &(&1[:call_id] == "prune-call"))
  end

  @tag :tmp_dir
  test "every settled tool can return model-visible context cost and headroom" do
    parent = self()
    agent_id = "tool-feedback-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.create(agent_id, %{provider: "xai", model: "grok-4.6"})
    on_exit(fn -> File.rm(AgentMetadata.path(agent_id)) end)

    inference = fn _messages, _on_delta, on_tool, _halt? ->
      on_tool.(%{event: "metadata.updated", metadata: %{input_tokens: 1_000}})

      feedback =
        on_tool.(%{
          event: "tool.completed",
          tool: "elixir_repl",
          call_id: "costed-call",
          code: "IO.puts(:result)",
          description: "produce result",
          status: "success",
          output: String.duplicate("result ", 100)
        })

      send(parent, {:tool_feedback, feedback})
      {:ok, %{text: "done", metadata: %{input_tokens: 1_000}}}
    end

    {:ok, pid} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: inference,
        store: false,
        register?: false
      )

    assert {:ok, _} = Conversation.submit("run it", pid)
    assert_receive {:tool_feedback, feedback}, 1_000
    assert feedback.call_id == "costed-call"
    assert feedback.result_tokens_estimate > 0
    assert feedback.context_tokens > 1_000
    assert is_integer(feedback.context_limit)
    assert is_integer(feedback.headroom_to_compact)

    rendered = ToolFeedback.append("ok", feedback)
    assert rendered =~ "<tool-context"
    assert rendered =~ "call_id=\"costed-call\""
    assert rendered =~ "tokens="
    refute rendered =~ "headroom_to_compact="
    refute rendered =~ "context_tokens="
  end
end
