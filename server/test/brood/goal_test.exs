defmodule Brood.Server.GoalTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, Goal}

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "brood-goal-#{System.unique_integer([:positive])}")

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

    :ok = AgentMetadata.create("goal-agent")
    %{agent: "goal-agent"}
  end

  test "split_status strips trailer and reports decision" do
    assert {"hello", :continue} =
             Goal.split_status("hello\n<goal-status>continue</goal-status>")

    assert {"done", :complete} = Goal.split_status("done\n<goal-status>complete</goal-status>")
    assert {"nope", :missing} = Goal.split_status("nope")
  end

  test "set goal persists, injects reminder, continues then completes", %{agent: agent} do
    parent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    inference = fn messages ->
      n = Agent.get_and_update(counter, fn x -> {x, x + 1} end)
      send(parent, {:infer, n, List.last(messages).text})

      text =
        if n == 0 do
          "step one\n<goal-status>continue</goal-status>"
        else
          "all done\n<goal-status>complete</goal-status>"
        end

      {:ok, text}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent, store: true, inference: inference)

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, %{goal: "ship search", goal_status: "active", status: "running"}} =
             Conversation.set_goal("ship search", conversation)

    assert_receive {:conversation_event, %{event: "goal.updated", goal: %{goal_status: "active"}}}
    assert_receive {:infer, 0, reminder} when is_binary(reminder)
    assert reminder =~ "Standing goal"

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "step one"}}}

    # continuation turn
    assert_receive {:infer, 1, cont} when is_binary(cont)
    assert cont =~ "remains active" or cont =~ "Standing goal"

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "all done"}}}

    assert_receive {:conversation_event,
                    %{event: "goal.updated", goal: %{goal_status: "complete"}}}

    snap = Conversation.snapshot(conversation)
    assert snap.goal_status == "complete"
    assert snap.goal == "ship search"
    # assistant trailers are stripped before persistence
    assistant = Enum.filter(snap.messages, &(&1.role == "assistant"))
    assert Enum.map(assistant, & &1.text) == ["step one", "all done"]
    refute Enum.any?(assistant, &String.contains?(&1.text, "goal-status"))

    meta = AgentMetadata.load(agent)
    assert meta.goal_status == "complete"
    assert meta.goal_turns >= 1
  end

  test "missing trailer pauses the goal", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "I forgot the trailer"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.set_goal("do thing", conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert_receive {:conversation_event,
                    %{event: "goal.updated", goal: %{goal_status: "paused"}}},
                   1_000

    assert %{goal_status: "paused"} = Conversation.snapshot(conversation)
  end

  test "turn budget pauses the loop", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "more\n<goal-status>continue</goal-status>"} end
      )

    :ok = Conversation.subscribe(self(), conversation)
    # Pretend we are one turn from the cap.
    :ok =
      AgentMetadata.update(agent, %{
        goal: "endless",
        goal_status: "active",
        goal_turns: Goal.max_turns() - 1
      })

    assert {:ok, _} = Conversation.resume_goal(conversation)

    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert_receive {:conversation_event,
                    %{event: "goal.updated", goal: %{goal_status: "paused"}}},
                   1_000

    assert Conversation.snapshot(conversation).goal_status == "paused"
  end

  test "clear removes the goal", %{agent: agent} do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "x\n<goal-status>continue</goal-status>"} end
      )

    assert {:ok, _} = Conversation.set_goal("temp", conversation)
    # Wait for first settle-ish or just clear while running/idle
    Process.sleep(50)
    assert {:ok, snap} = Conversation.clear_goal(conversation)
    assert snap.goal == ""
    assert snap.goal_status == "none"
  end

  test "goal survives reload via metadata", %{agent: agent} do
    :ok =
      AgentMetadata.update(agent, %{
        goal: "persisted objective",
        goal_status: "paused",
        goal_turns: 3
      })

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent,
        store: false,
        inference: fn _ -> {:ok, "ok"} end
      )

    assert %{goal: "persisted objective", goal_status: "paused", goal_turns: 3} =
             Conversation.snapshot(conversation)
  end
end
