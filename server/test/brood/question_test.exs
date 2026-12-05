defmodule Brood.Server.QuestionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, Question}
  alias Brood.Server.Provider.Loop

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-question-#{System.unique_integer([:positive])}")

    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    :ok = AgentMetadata.create("question-agent")
    %{agent: "question-agent"}
  end

  defp payload do
    {:ok, payload} =
      Question.normalize([
        %{
          question: "Which HTTP client should we use?",
          header: "HTTP",
          options: [
            %{label: "Req (Recommended)", description: "Modern, built on Finch"},
            %{label: "Tesla", description: "Middleware-based"}
          ],
          multi_select: false
        }
      ])

    payload
  end

  test "normalize validates shape and bounds" do
    assert {:error, _} = Question.normalize([])
    assert {:error, _} = Question.normalize("not a question")
    assert {:error, _} = Question.normalize([%{question: "x?", options: [%{label: "only one"}]}])
    assert {:error, _} = Question.normalize([%{question: "", options: []}])

    assert {:error, _} =
             Question.normalize([
               %{
                 question: "x?",
                 header: String.duplicate("way too long for a header ", 4),
                 options: [%{label: "a"}, %{label: "b"}]
               }
             ])

    assert {:ok, %{questions: [question]}} =
             Question.normalize(%{
               question: "Pick?",
               options: [%{label: "A"}, %{label: "B", description: "second"}]
             })

    assert question.multi_select == false

    assert [%{label: "A", description: nil}, %{label: "B", description: "second"}] =
             question.options
  end

  test "a header is a title line above the question on every rendered surface" do
    rendered = Question.render(payload())
    lines = String.split(rendered, "\n")
    assert Enum.find_index(lines, &String.starts_with?(&1, "❓ ")) == 1
    assert Enum.at(lines, 0) == "HTTP"

    {:ok, headerless} =
      Question.normalize(%{question: "Pick?", options: [%{label: "A"}, %{label: "B"}]})

    assert Question.render(headerless) |> String.split("\n") |> hd() |> String.starts_with?("❓ ")
  end

  test "header length bound accepts a real title and rejects a sentence" do
    ask = fn header ->
      Question.normalize(%{
        question: "Pick?",
        header: header,
        options: [%{label: "A"}, %{label: "B"}]
      })
    end

    assert {:ok, %{questions: [%{header: "Authentication strategy"}]}} =
             ask.("Authentication strategy")

    longest =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find(fn n -> match?({:error, _}, ask.(String.duplicate("h", n))) end)
      |> Kernel.-(1)

    assert longest >= String.length("Authentication strategy")
    assert {:ok, _} = ask.(String.duplicate("h", longest))
    assert {:error, _} = ask.(String.duplicate("h", longest + 1))
  end

  test "render includes options, descriptions, and the multiselect hint" do
    rendered = Question.render(payload())
    assert rendered =~ "❓ Which HTTP client should we use?"
    assert rendered =~ "1. Req (Recommended) — Modern, built on Finch"
    assert rendered =~ "(pick one, or reply in your own words)"

    {:ok, multi} =
      Question.normalize(%{
        question: "Sections?",
        options: [%{label: "Intro"}, %{label: "Conclusion"}],
        multi_select: true
      })

    assert Question.render(multi) =~ "(pick any that apply"
  end

  test "ask posts a durable unread assistant message and pending state; a reply clears it",
       %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "answered"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    :ok = AgentMetadata.mark_read(agent)

    assert :ok = GenServer.call(conversation, {:ask, payload()})

    assert_receive {:conversation_event,
                    %{event: "message.created", message: %{role: "assistant", text: rendered}}}

    assert rendered =~ "Which HTTP client should we use?"

    assert_receive {:conversation_event,
                    %{event: "question.pending", question: %{questions: [_]}}}

    snapshot = Conversation.snapshot(conversation)

    assert %{questions: [%{question: "Which HTTP client should we use?"}]} =
             snapshot.pending_question

    # The question counts as unread until the terminal marks it read.
    assert AgentMetadata.unread(agent) == 1

    # Any user reply answers the question and clears the pending state.
    assert {:ok, _} = Conversation.submit("Req", conversation)
    assert_receive {:conversation_event, %{event: "question.cleared"}}
    refute Map.has_key?(Conversation.snapshot(conversation), :pending_question)
  end

  test "pending question survives a conversation restart", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        inference: fn _messages -> {:ok, "ok"} end
      )

    assert :ok = GenServer.call(conversation, {:ask, payload()})
    snapshot = Conversation.snapshot(conversation)
    GenServer.stop(conversation)

    {:ok, restarted} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: true,
        register?: false,
        inference: fn _messages -> {:ok, "ok"} end
      )

    restored = Conversation.snapshot(restarted)

    assert %{questions: [%{question: "Which HTTP client should we use?"}]} =
             restored.pending_question

    assert List.last(restored.messages).text == List.last(snapshot.messages).text
  end

  test "the provider loop halts the turn once a question is pending" do
    parent = self()
    {:ok, rounds} = Agent.start_link(fn -> 0 end)

    spec = %{
      request: fn input ->
        n = Agent.get_and_update(rounds, fn x -> {x, x + 1} end)
        send(parent, {:request, n, length(input)})
        {:ok, %{round: n}}
      end,
      # Round zero carries a tool call; if the loop failed to halt it would
      # request round one, which also carries a tool call, and so on forever.
      tool_calls: fn %{round: _} -> [:call] end,
      final_text: fn _ -> {:ok, "unused"} end,
      round_text: fn _ -> "" end,
      final_items: fn _ -> [] end,
      tool_round_items: fn _round, _results -> [:item] end,
      tool_result: fn :call, _verdict -> :result end,
      encode_inbox: fn _ -> [] end,
      on_tool: fn _event -> :ok end,
      on_inbox: fn -> [] end,
      metadata: fn _ -> %{input_tokens: 1} end
    }

    assert {:ok, result} = Loop.run(spec, [:seed], halt?: fn -> true end)
    assert result.text == ""
    assert result.context_items == [:item]
    assert result.next_input == [:seed, :item]
    assert_received {:request, 0, 1}
    refute_received {:request, 1, _}
  end
end
