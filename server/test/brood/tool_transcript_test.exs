defmodule Brood.Server.ToolTranscriptTest do
  # Not async: the store test swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}

  test "completed tool calls join the snapshot transcript" do
    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: fn _ -> {:ok, "done"} end, store: false)

    send(
      conversation,
      {:tool_event, 0,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: "call-1",
         code: "1 + 1",
         status: "success",
         output: "2"
       }}
    )

    assert Enum.any?(
             Conversation.snapshot(conversation).messages,
             &(&1[:role] == "tool" and &1[:code] == "1 + 1" and &1[:status] == "success")
           )
  end

  @tag :tmp_dir
  test "persisted events include the writer PID for crash diagnostics", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok = ConversationStore.append_message(%{role: "user", text: "trace me"}, "pid-trace")

    [event] =
      "pid-trace"
      |> ConversationStore.path()
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    assert event["pid"] == inspect(self())
  end

  @tag :tmp_dir
  test "restart and provider switches replay canonical messages and tool records, never native context",
       %{
         tmp_dir: tmp
       } do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    for {source, target} <- [{"openai", "anthropic"}, {"codex", "xai"}] do
      agent = "#{source}-to-#{target}"
      :ok = ConversationStore.append_message(%{role: "user", text: "calculate"}, agent)

      :ok =
        ConversationStore.append_message(
          %{
            role: "tool",
            tool: "elixir_repl",
            call_id: "#{source}-call",
            code: "1 + 1",
            status: "success",
            output: "2"
          },
          agent
        )

      :ok = ConversationStore.append_message(%{role: "assistant", text: "the result is 2"}, agent)

      # This mimics an old persisted Responses continuation. Its shape is
      # intentionally invalid for the target provider, so replay must ignore it.
      :ok =
        ConversationStore.append_context_items(
          [%{"type" => "function_call", "call_id" => "#{source}-native-call"}],
          source,
          agent
        )

      {:ok, restored} = ConversationStore.load_with_context(agent)
      assert restored.context_provider == nil
      assert restored.input == []
      assert Enum.any?(restored.messages, &(&1.role == "tool" and &1.output == "2"))

      :ok = AgentMetadata.update(agent, %{provider: target, model: "test-#{target}"})
      parent = self()

      {:ok, conversation} =
        Conversation.start_link(
          name: nil,
          agent_id: agent,
          inference: fn messages ->
            send(parent, {:replayed, target, messages})
            {:ok, "continued"}
          end
        )

      assert Conversation.snapshot(conversation).provider == target
      assert {:ok, _} = Conversation.submit("continue", conversation)

      assert_receive {:replayed, ^target, replayed}
      assert Enum.any?(replayed, &(&1.role == "tool" and &1.call_id == "#{source}-call"))
      refute inspect(replayed) =~ "#{source}-native-call"
    end
  end

  @tag :tmp_dir
  test "tool messages replay from the store as display entries", %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok = ConversationStore.append_message(%{role: "user", text: "hi"}, "agent-t")

    :ok =
      ConversationStore.append_message(
        %{
          role: "tool",
          tool: "elixir_repl",
          call_id: "call-1",
          code: "File.ls!(\".\")",
          description: "Inspecting project files",
          status: "failure",
          output: "REPL error: boom"
        },
        "agent-t"
      )

    {:ok, messages} = ConversationStore.load("agent-t")

    assert [%{role: "user", text: "hi"}, %{role: "tool"} = tool] = messages
    assert tool.code == "File.ls!(\".\")"
    assert tool.description == "Inspecting project files"
    assert tool.status == "failure"
    assert tool.output == "REPL error: boom"
  end
end
