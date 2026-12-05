defmodule Brood.Server.TodoTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, Reminder, Todo}
  alias Brood.Server.Conversation.Messages

  defp with_state_dir(tmp) do
    System.put_env("BROOD_STATE_DIR", tmp)

    ExUnit.Callbacks.on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)
  end

  defp start_capturing_conversation(agent_id, test_pid) do
    Conversation.start_link(
      name: nil,
      agent_id: agent_id,
      inference: fn messages ->
        send(test_pid, {:captured_payload, messages})
        {:ok, "done"}
      end,
      store: false
    )
  end

  defp tool_completed(conversation, run_id, call_id) do
    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: call_id,
         code: "1",
         status: "success",
         output: "1"
       }}
    )
  end

  describe "parse/1" do
    test "parses markdown checkboxes across all three states and ignores everything else" do
      assert Todo.parse("""
             # Plan
             - [ ] wire supervisor
             - [~] parse config
             - [x] ship release
             * [X] star bullets work too
             not a task
             """) == [
               %{task: "wire supervisor", done: false, status: :pending, priority: nil, depth: 0},
               %{
                 task: "parse config",
                 done: false,
                 status: :in_progress,
                 priority: nil,
                 depth: 0
               },
               %{task: "ship release", done: true, status: :completed, priority: nil, depth: 0},
               %{
                 task: "star bullets work too",
                 done: true,
                 status: :completed,
                 priority: nil,
                 depth: 0
               }
             ]
    end

    test "done mirrors :completed and only :completed" do
      [pending, in_progress, completed] =
        Todo.parse("- [ ] a\n- [~] b\n- [x] c\n")

      assert pending.done == false
      assert in_progress.done == false
      assert completed.done == true
    end

    test "parses an optional leading priority token" do
      assert Todo.parse("""
             - [ ] P0: fix auth loop
             - [~] P1 wire supervisor
             - [x] P2: polish list styling
             - [ ] P9: not a priority level
             - [ ] Plain task mentioning P0 mid-sentence
             """) == [
               %{task: "fix auth loop", done: false, status: :pending, priority: "P0", depth: 0},
               %{
                 task: "wire supervisor",
                 done: false,
                 status: :in_progress,
                 priority: "P1",
                 depth: 0
               },
               %{
                 task: "polish list styling",
                 done: true,
                 status: :completed,
                 priority: "P2",
                 depth: 0
               },
               %{
                 task: "P9: not a priority level",
                 done: false,
                 status: :pending,
                 priority: nil,
                 depth: 0
               },
               %{
                 task: "Plain task mentioning P0 mid-sentence",
                 done: false,
                 status: :pending,
                 priority: nil,
                 depth: 0
               }
             ]
    end

    test "parses leading indentation into depth (2 spaces or 1 tab per level, capped at 4)" do
      assert Todo.parse("""
             - [ ] top
               - [~] level 1
                 - [x] level 2
             \t- [ ] tab level 1
                         - [ ] capped
             """) == [
               %{task: "top", done: false, status: :pending, priority: nil, depth: 0},
               %{task: "level 1", done: false, status: :in_progress, priority: nil, depth: 1},
               %{task: "level 2", done: true, status: :completed, priority: nil, depth: 2},
               %{task: "tab level 1", done: false, status: :pending, priority: nil, depth: 1},
               %{task: "capped", done: false, status: :pending, priority: nil, depth: 4}
             ]
    end
  end

  describe "render_line/1" do
    test "renders each state, depth indentation, prefers explicit :status, falls back to legacy :done" do
      assert Todo.render_line(%{task: "a", status: :pending, priority: nil}) == "- [ ] a"

      assert Todo.render_line(%{task: "b", status: :in_progress, priority: "P1", depth: 1}) ==
               "  - [~] P1: b"

      assert Todo.render_line(%{task: "c", status: :completed, priority: nil, depth: 2}) ==
               "    - [x] c"

      # legacy items without :status still render from :done
      assert Todo.render_line(%{task: "d", done: true, priority: nil}) == "- [x] d"
      assert Todo.render_line(%{task: "e", done: false, priority: nil}) == "- [ ] e"
    end
  end

  describe "discrete authoring API" do
    @tag :tmp_dir
    test "add/3 appends a pending item, creating the file, and preserves priority", %{
      tmp_dir: tmp
    } do
      with_state_dir(tmp)
      id = "agent-add"

      assert {:ok, [%{task: "first", status: :pending}]} = Todo.add(id, "first")

      assert {:ok, items} = Todo.add(id, "second", priority: "P0")

      assert items == [
               %{task: "first", done: false, status: :pending, priority: nil, depth: 0},
               %{task: "second", done: false, status: :pending, priority: "P0", depth: 0}
             ]

      assert {:error, :empty_task} = Todo.add(id, "   ")
    end

    @tag :tmp_dir
    test "start/2 marks in_progress and flips a single line, leaving non-task lines intact",
         %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-start"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "# Plan\n- [ ] one\n- [ ] two\n\nnotes below\n")

      assert {:ok, items} = Todo.start(id, 2)
      assert Enum.at(items, 0).status == :pending
      assert Enum.at(items, 1).status == :in_progress

      # The header and trailing prose survive the discrete flip.
      contents = File.read!(path)
      assert contents =~ "# Plan"
      assert contents =~ "notes below"
      assert contents =~ "- [~] two"
      assert contents =~ "- [ ] one"
    end

    @tag :tmp_dir
    test "start/2 allows multiple parallel in_progress items and is idempotent", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-parallel"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] one\n  - [ ] sub one\n- [ ] two\n")

      assert {:ok, _} = Todo.start(id, 1)
      assert {:ok, _} = Todo.start(id, 2)
      assert {:ok, items} = Todo.start(id, 3)
      assert Enum.count(items, &(&1.status == :in_progress)) == 3

      # Starting an item already in progress is idempotent.
      assert {:ok, items} = Todo.start(id, 1)
      assert Enum.at(items, 0).status == :in_progress

      # Indentation is preserved when starting and completing nested subtasks.
      assert File.read!(path) =~ "  - [~] sub one"
      assert {:ok, items} = Todo.complete(id, 2)
      assert Enum.at(items, 1).depth == 1
      assert Enum.at(items, 1).status == :completed
      assert File.read!(path) =~ "  - [x] sub one"
    end

    @tag :tmp_dir
    test "complete/2 marks completed; remove/2 drops just that item", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-complete"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] one\n- [~] two\n- [ ] three\n")

      assert {:ok, items} = Todo.complete(id, "two")

      assert Enum.at(items, 1) == %{
               task: "two",
               done: true,
               status: :completed,
               priority: nil,
               depth: 0
             }

      assert {:ok, items} = Todo.complete(id, 3)
      assert Enum.at(items, 2).status == :completed

      assert {:ok, items} = Todo.remove(id, 1)
      assert Enum.map(items, & &1.task) == ["two", "three"]
    end

    @tag :tmp_dir
    test "mutations on a missing index return :not_found", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-oob"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] only\n")

      assert {:error, :not_found} = Todo.complete(id, 9)
      assert {:error, :not_found} = Todo.complete(id, "missing")
      assert {:error, :not_found} = Todo.start(id, 0)
      assert {:error, :not_found} = Todo.remove(id, 2)
    end

    @tag :tmp_dir
    test "start/2 accepts task text with fuzzy case-insensitive matching", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-start-text"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] Map the codebase\n- [ ] Write the fix\n- [ ] Add tests\n")

      # exact text
      assert {:ok, items} = Todo.start(id, "Map the codebase")
      assert Enum.at(items, 0).status == :in_progress

      # complete it so we can start another
      assert {:ok, _} = Todo.complete(id, "Map the codebase")

      # case-insensitive match
      assert {:ok, items} = Todo.start(id, "write the fix")
      assert Enum.at(items, 1).status == :in_progress

      # not found
      assert {:error, :not_found} = Todo.start(id, "nonexistent task")
    end

    @tag :tmp_dir
    test "remove/2 accepts task text", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-remove-text"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] alpha\n- [ ] beta\n- [ ] gamma\n")

      assert {:ok, items} = Todo.remove(id, "beta")
      assert Enum.map(items, & &1.task) == ["alpha", "gamma"]

      assert {:error, :not_found} = Todo.remove(id, "missing")
    end

    @tag :tmp_dir
    test "text matching is substring-aware for complete/start/remove", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-fuzzy"
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] Implement the login flow\n- [ ] Write integration tests\n")

      # substring match
      assert {:ok, items} = Todo.start(id, "login flow")
      assert Enum.at(items, 0).status == :in_progress

      assert {:ok, _} = Todo.complete(id, "login")
      assert {:ok, items} = Todo.remove(id, "integration")
      assert Enum.map(items, & &1.task) == ["Implement the login flow"]
    end

    @tag :tmp_dir
    test "write/2 supports nested children, depth, and multiple in_progress items", %{
      tmp_dir: tmp
    } do
      with_state_dir(tmp)
      id = "agent-write"

      assert {:ok, items} =
               Todo.write(id, [
                 %{task: "map the code", status: :completed},
                 %{
                   task: "Parent",
                   status: :in_progress,
                   priority: "P1",
                   children: [
                     %{task: "Child A", status: :in_progress},
                     %{task: "Child B", children: ["Grandchild"]}
                   ]
                 },
                 %{task: "flat indented", depth: 1}
               ])

      assert items == [
               %{task: "map the code", done: true, status: :completed, priority: nil, depth: 0},
               %{task: "Parent", done: false, status: :in_progress, priority: "P1", depth: 0},
               %{task: "Child A", done: false, status: :in_progress, priority: nil, depth: 1},
               %{task: "Child B", done: false, status: :pending, priority: nil, depth: 1},
               %{task: "Grandchild", done: false, status: :pending, priority: nil, depth: 2},
               %{task: "flat indented", done: false, status: :pending, priority: nil, depth: 1}
             ]

      contents = File.read!(Todo.path(id))

      assert contents =~
               "- [~] P1: Parent\n  - [~] Child A\n  - [ ] Child B\n    - [ ] Grandchild\n  - [ ] flat indented\n"

      assert {:ok, _} = Todo.add(id, "added child", depth: 1)
      assert List.last(Todo.read(id)).depth == 1
    end
  end

  describe "Brood.* REPL surface resolves the calling agent" do
    @tag :tmp_dir
    test "todo_add/todo_start/todo_complete/todos operate on whoami()'s plan", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      Process.put(:brood_agent_id, "repl-agent")
      on_exit(fn -> Process.delete(:brood_agent_id) end)

      assert {:ok, _} = Brood.todo_add("first step", priority: "P0")
      assert {:ok, _} = Brood.todo_add("second step")

      assert [%{task: "first step", status: :pending}, %{task: "second step"}] = Brood.todos()

      assert {:ok, _} = Brood.todo_start(1)
      assert [%{status: :in_progress} | _] = Brood.todos()

      # Parallel in_progress surfaces through the REPL wrapper too.
      assert {:ok, _} = Brood.todo_start(2)
      assert Enum.count(Brood.todos(), &(&1.status == :in_progress)) == 2

      assert {:ok, _} = Brood.todo_complete("first step")
      assert [%{status: :completed} | _] = Brood.todos()

      assert {:ok, _} = Brood.todo_complete(2)
      assert Enum.at(Brood.todos(), 1).status == :completed
    end
  end

  describe "live staleness detection" do
    test "stale? is true only for an unfinished, untouched plan after a work-heavy turn" do
      before = [%{task: "a", done: false, status: :pending, priority: nil}]
      unchanged = before
      touched = [%{task: "a", done: false, status: :in_progress, priority: nil}]
      finished = [%{task: "a", done: true, status: :completed, priority: nil}]
      heavy = Todo.stale_min_tool_calls()

      # unfinished + untouched + work-heavy -> stale
      assert Todo.stale?(before, unchanged, heavy)
      # touched this turn -> not stale
      refute Todo.stale?(before, touched, heavy)
      # nothing left to do -> not stale
      refute Todo.stale?(finished, finished, heavy)
      # light turn -> not stale
      refute Todo.stale?(before, unchanged, heavy - 1)
      # empty plan -> not stale
      refute Todo.stale?([], [], heavy)
    end

    test "stale_nudge_body names the discrete moves and the completion gate" do
      body = Todo.stale_nudge_body()
      assert body =~ "todo_start"
      assert body =~ "todo_complete"
      assert body =~ "in_progress"
      # It is a bare body: the Reminder wrapper owns the tag, not this module.
      refute body =~ "<system-reminder>"
    end
  end

  describe "Reminder wrapper contract" do
    test "wrap tags a bare body and is idempotent on an already-wrapped one" do
      wrapped = Reminder.wrap("do the thing")
      assert String.starts_with?(wrapped, Reminder.open())
      assert String.ends_with?(wrapped, Reminder.close())
      assert wrapped =~ "do the thing"
      # Double-routing is safe: wrapping an already-wrapped body changes nothing.
      assert Reminder.wrap(wrapped) == wrapped
      assert Reminder.wrapped?(wrapped)
      refute Reminder.wrapped?("plain text")
    end

    test "message/1 yields a user-role payload carrying the wrapped body" do
      assert %{role: "user", text: text} = Reminder.message("nudge body")
      assert Reminder.wrapped?(text)
      assert text =~ "nudge body"
    end
  end

  describe "staleness nudge suffix composition" do
    test "a stale turn emits one wrapped user reminder; a fresh turn emits nothing" do
      # Stale: exactly one payload item, role user, wrapped, carrying the body.
      assert [%{role: "user", text: text}] = Messages.stale_nudge_message_suffix(true)
      assert Reminder.wrapped?(text)
      assert text =~ "todo_start"
      assert text =~ "todo_complete"

      # The provider-input variant wraps the same content as an input message.
      assert [input_item] = Messages.stale_nudge_input_suffix(true)
      assert inspect(input_item) =~ Reminder.open()

      # Not stale: nothing is appended at all.
      assert Messages.stale_nudge_message_suffix(false) == []
      assert Messages.stale_nudge_input_suffix(false) == []
    end
  end

  describe "live staleness nudge injection (conversation boundary)" do
    # Drives the real turn-start path: a work-heavy turn that left an unfinished
    # plan untouched must inject the wrapped reminder into the provider payload
    # only, never into the durable transcript.
    @tag :tmp_dir
    test "work-heavy untouched plan injects an ephemeral reminder on the next turn", %{
      tmp_dir: tmp
    } do
      with_state_dir(tmp)
      id = "agent-stale"
      :ok = AgentMetadata.update(id, %{name: "claimed-#{id}"})
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] ship the fix\n")

      {:ok, conversation} = start_capturing_conversation(id, self())

      # Prime a work-heavy turn (>= stale_min_tool_calls settled calls) that left
      # the plan untouched. These are processed FIFO before the submit below.
      for i <- 1..Todo.stale_min_tool_calls(), do: tool_completed(conversation, 0, "c#{i}")

      assert {:ok, _} = Conversation.submit("keep going", conversation)

      assert_receive {:captured_payload, payload}, 1_000

      # The wrapped nudge rode the provider payload as a user message.
      assert Enum.any?(payload, fn m ->
               is_map(m) and is_binary(m[:text]) and String.contains?(m[:text], Reminder.open())
             end)

      nudge =
        Enum.find(payload, fn m ->
          is_map(m) and is_binary(m[:text]) and String.contains?(m[:text], Reminder.open())
        end)

      assert nudge.text =~ "todo_start"

      # Ephemeral: the reminder never entered the durable transcript.
      refute Enum.any?(Conversation.snapshot(conversation).messages, fn m ->
               is_binary(Map.get(m, :text)) and String.contains?(m.text, Reminder.open())
             end)
    end

    @tag :tmp_dir
    test "a light turn injects no reminder", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "agent-light"
      :ok = AgentMetadata.update(id, %{name: "claimed-#{id}"})
      path = Todo.path(id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "- [ ] ship the fix\n")

      {:ok, conversation} = start_capturing_conversation(id, self())

      # Below the work-heavy threshold: no nudge should fire.
      for i <- 1..(Todo.stale_min_tool_calls() - 1), do: tool_completed(conversation, 0, "c#{i}")

      assert {:ok, _} = Conversation.submit("keep going", conversation)

      assert_receive {:captured_payload, payload}, 1_000

      refute Enum.any?(payload, fn m ->
               is_map(m) and is_binary(m[:text]) and String.contains?(m[:text], Reminder.open())
             end)
    end
  end

  @tag :tmp_dir
  test "todo edits during a run are broadcast at settled tool calls", %{tmp_dir: tmp} do
    with_state_dir(tmp)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: "agent-t",
        inference: fn _ -> {:ok, "done"} end,
        store: false
      )

    Conversation.subscribe(self(), conversation)
    path = Todo.path("agent-t")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "- [ ] first step\n")

    send(
      conversation,
      {:tool_event, 0,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: "c1",
         code: "1",
         status: "success",
         output: "1"
       }}
    )

    assert_receive {:conversation_event,
                    %{
                      event: "todos.updated",
                      todos: [
                        %{
                          task: "first step",
                          done: false,
                          status: :pending,
                          priority: nil,
                          depth: 0
                        }
                      ]
                    }},
                   1_000

    assert Conversation.snapshot(conversation).todos == [
             %{task: "first step", done: false, status: :pending, priority: nil, depth: 0}
           ]
  end

  describe "automatic parent/child tree coherence and mid-turn feedback" do
    @tag :tmp_dir
    test "completing a parent cascades completion to all descendants without touching siblings",
         %{
           tmp_dir: tmp
         } do
      with_state_dir(tmp)
      id = "cascade-down"

      assert {:ok, _} =
               Todo.write(id, [
                 %{
                   task: "Server work",
                   status: :in_progress,
                   children: [
                     "Engine",
                     %{task: "Wiring", children: ["Dispatch", "Handlers"]}
                   ]
                 },
                 "Client work"
               ])

      assert {:ok, items} = Todo.complete(id, "Server work")

      assert Enum.map(items, &{&1.task, &1.status}) == [
               {"Server work", :completed},
               {"Engine", :completed},
               {"Wiring", :completed},
               {"Dispatch", :completed},
               {"Handlers", :completed},
               {"Client work", :pending}
             ]
    end

    @tag :tmp_dir
    test "completing the last open child auto-completes ancestors recursively", %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "cascade-up"

      assert {:ok, _} =
               Todo.write(id, [
                 %{
                   task: "Root",
                   status: :in_progress,
                   children: [
                     %{task: "Branch", status: :in_progress, children: ["Leaf A", "Leaf B"]}
                   ]
                 }
               ])

      assert {:ok, after_a} = Todo.complete(id, "Leaf A")
      assert Enum.find(after_a, &(&1.task == "Branch")).status == :in_progress
      assert Enum.find(after_a, &(&1.task == "Root")).status == :in_progress

      assert {:ok, after_b} = Todo.complete(id, "Leaf B")
      assert Enum.all?(after_b, &(&1.status == :completed))
    end

    @tag :tmp_dir
    test "starting a child promotes pending or completed ancestors to in_progress", %{
      tmp_dir: tmp
    } do
      with_state_dir(tmp)
      id = "start-up"

      assert {:ok, _} =
               Todo.write(id, [
                 %{
                   task: "Parent",
                   status: :pending,
                   children: [%{task: "Sub", children: ["Leaf"]}]
                 }
               ])

      assert {:ok, started} = Todo.start(id, "Leaf")

      assert Enum.map(started, &{&1.task, &1.status}) == [
               {"Parent", :in_progress},
               {"Sub", :in_progress},
               {"Leaf", :in_progress}
             ]

      # Reopening a child under a completed parent reopens its ancestors too.
      assert {:ok, _} = Todo.complete(id, "Parent")
      assert {:ok, reopened} = Todo.start(id, "Leaf")
      assert Enum.all?(reopened, &(&1.status == :in_progress))
    end

    @tag :tmp_dir
    test "removing a parent drops its descendants and removing the last open child auto-completes parent",
         %{tmp_dir: tmp} do
      with_state_dir(tmp)
      id = "remove-cascade"

      assert {:ok, _} =
               Todo.write(id, [
                 %{task: "Drop me", children: ["Sub 1", "Sub 2"]},
                 %{
                   task: "Keep me",
                   status: :in_progress,
                   children: [%{task: "Done child", status: :completed}, "Drop child"]
                 }
               ])

      assert {:ok, after_parent_drop} = Todo.remove(id, "Drop me")
      assert Enum.map(after_parent_drop, & &1.task) == ["Keep me", "Done child", "Drop child"]

      assert {:ok, after_child_drop} = Todo.remove(id, "Drop child")

      assert Enum.map(after_child_drop, &{&1.task, &1.status}) == [
               {"Keep me", :completed},
               {"Done child", :completed}
             ]
    end

    @tag :tmp_dir
    test "write/2 reconciles inconsistent parent/child statuses and clear/1 empties the plan", %{
      tmp_dir: tmp
    } do
      with_state_dir(tmp)
      id = "reconcile-write"
      Process.put(:brood_agent_id, id)
      on_exit(fn -> Process.delete(:brood_agent_id) end)

      assert {:ok, items} =
               Todo.write(id, [
                 %{task: "Done parent", status: :completed, children: ["Pending child"]},
                 %{
                   task: "Pending parent",
                   status: :pending,
                   children: [%{task: "Active child", status: :in_progress}]
                 },
                 %{
                   task: "All done children",
                   status: :pending,
                   children: [%{task: "C1", status: :completed}]
                 }
               ])

      assert Enum.map(items, &{&1.task, &1.status}) == [
               {"Done parent", :completed},
               {"Pending child", :completed},
               {"Pending parent", :in_progress},
               {"Active child", :in_progress},
               {"All done children", :completed},
               {"C1", :completed}
             ]

      assert {:ok, []} = Brood.todo_clear()
      assert Brood.todos() == []
    end

    test "ToolFeedback renders compact todos progress badge and mid-turn stale note" do
      base = %{call_id: "c1", result_tokens_estimate: 42}

      # No plan => no todos attribute.
      plain = Brood.Server.ToolFeedback.append("ok", Map.put(base, :todos, nil))
      assert plain == "ok\n\n<tool-context call_id=\"c1\" tokens=42 />"

      # Active plan => compact todos="done/total" attribute.
      active =
        Brood.Server.ToolFeedback.append(
          "ok",
          Map.merge(base, %{todos: %{total: 4, completed: 2, open: 2}, todos_stale: false})
        )

      assert active == "ok\n\n<tool-context call_id=\"c1\" tokens=42 todos=\"2/4\" />"

      # Stale plan mid-turn => includes concise reminder.
      stale =
        Brood.Server.ToolFeedback.append(
          "ok",
          Map.merge(base, %{todos: %{total: 4, completed: 1, open: 3}, todos_stale: true})
        )

      assert stale =~ "todos=\"1/4\""
      assert stale =~ "[todo] 3 open item(s) untouched this turn"
    end
  end
end
