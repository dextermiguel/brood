defmodule Brood.Server.ConversationTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentMetadata, AgentRepl, Agents, Conversation, Prompt, Todo}

  # These tests assert the exact provider payload for user-authored turns. An
  # agent that has not claimed a name is nudged with a synthesized identity
  # notice at dispatch (Brood.Server.Identity), which is real behavior covered
  # by its own suite; claiming a name here keeps that dispatch-time concern out
  # of assertions about conversation content.
  setup do
    for agent <- ~w(agent-1 worker research stopped-owner stale-settings) do
      :ok = AgentMetadata.update(agent, %{name: "claimed-#{agent}"})
    end

    :ok
  end

  test "submitting a message sends the full conversation to inference" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference, messages})
      {:ok, "Hello from Luna"}
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, %{messages: [%{role: "user", text: "Hello"}]}} =
             Conversation.submit("Hello", conversation)

    assert_receive {:inference, [%{role: "user", text: "Hello"}]}
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert [
             %{role: "user", text: "Hello", at: _},
             %{role: "assistant", text: "Hello from Luna", at: _}
           ] =
             Conversation.snapshot(conversation).messages
  end

  test "steering queued messages while idle commits them and starts inference" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference, self(), messages})

      receive do
        :finish -> {:ok, "done"}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference, first_run, [%{role: "user", text: "first"}]}

    assert {:ok, %{queued_messages: [%{text: "second"}]}} =
             Conversation.submit("second", conversation)

    assert {:ok, %{queued_messages: [%{text: "second"}]}} =
             Conversation.cancel(conversation)

    assert {:ok, %{queued_messages: []}} = Conversation.steer(conversation)

    assert_receive {:inference, second_run,
                    [%{role: "user", text: "first"}, %{role: "user", text: "second"}]},
                   1_000

    refute first_run == second_run
    send(second_run, :finish)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert {:ok, %{queued_messages: []}} = Conversation.steer(conversation)
    refute_receive {:inference, _, _}, 50
  end

  test "an HTTP 400 retries once from canonical transcript before failing" do
    parent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    inference = fn messages ->
      send(parent, {:inference, messages})

      case Agent.get_and_update(counter, fn attempt -> {attempt, attempt + 1} end) do
        0 -> {:error, "Codex returned HTTP 400: invalid previous input"}
        1 -> {:ok, "Recovered"}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference, [%{role: "user", text: "first"}]}
    assert_receive {:inference, [%{role: "user", text: "first"}]}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    refute Enum.any?(Conversation.snapshot(conversation).messages, &(&1.role == "system"))
  end

  test "canonical replay remains in native input after HTTP 400 recovery" do
    parent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    inference = fn messages ->
      attempt = Agent.get_and_update(counter, fn attempt -> {attempt, attempt + 1} end)
      send(parent, {:inference, attempt, messages})

      case attempt do
        0 ->
          {:ok,
           %{
             text: "first response",
             context_items: [%{type: "message", role: "assistant", content: "native first"}]
           }}

        1 ->
          {:error, "Codex returned HTTP 400: invalid previous input"}

        2 ->
          {:ok,
           %{
             text: "recovered response",
             context_items: [%{type: "message", role: "assistant", content: "native recovered"}]
           }}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    assert {:ok, _} = Conversation.submit("second", conversation)
    assert_receive {:inference, 1, _}, 1_000

    assert_receive {:inference, 2,
                    [
                      %{role: "user", text: "first"},
                      %{role: "assistant", text: "first response"},
                      %{role: "user", text: "second"}
                    ]},
                   1_000

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", message: %{text: "recovered response"}}},
                   1_000

    %{input: input} = :sys.get_state(conversation)

    assert Enum.take(input, 3) == [
             %{
               type: "message",
               role: "user",
               content: [%{type: "input_text", text: "first"}]
             },
             %{
               type: "message",
               role: "assistant",
               content: [%{type: "output_text", text: "first response"}]
             },
             %{
               type: "message",
               role: "user",
               content: [%{type: "input_text", text: "second"}]
             }
           ]

    assert List.last(input) == %{
             type: "message",
             role: "assistant",
             content: "native recovered"
           }
  end

  test "a provider tool-break after its conversation stops drains safely" do
    parent = self()

    inference = fn _messages, on_inbox ->
      send(parent, {:provider_round_running, self(), on_inbox})

      receive do
        :tool_break -> send(parent, {:orphaned_drain, on_inbox.()})
      end

      {:ok, "unreachable"}
    end

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: inference,
        store: false,
        agent_id: "stopped-owner"
      )

    assert {:ok, _} = Conversation.submit("start", conversation)
    assert_receive {:provider_round_running, task, _on_inbox}, 1_000

    :ok = GenServer.stop(conversation)
    send(task, :tool_break)

    # The task belongs to TaskSupervisor and can outlive its Conversation.
    # Its late tool-break drain must return an empty injection rather than
    # exiting on GenServer.call(dead_pid, :drain_inbox).
    assert_receive {:orphaned_drain, []}, 1_000
  end

  test "stale assistant deltas do not leak into an idle conversation" do
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    send(conversation, {:assistant_delta, 1, "stale"})

    assert Conversation.snapshot(conversation).messages == []
    refute_receive {:conversation_event, %{event: "assistant.delta"}}
  end

  test "cancel stops an active inference and discards its draft" do
    inference = fn _messages ->
      receive do
        :finish -> {:ok, "should not arrive"}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, %{status: "running"}} = Conversation.submit("Hello", conversation)

    assert {:ok, %{status: "idle", messages: [%{role: "user", text: "Hello"}]}} =
             Conversation.cancel(conversation)

    assert_receive {:conversation_event, %{event: "assistant.cancelled"}}
    refute_receive {:conversation_event, %{event: "assistant.completed"}}, 50
  end

  test "usage figures do not survive a provider switch and get misattributed" do
    # A live transcript carried cached_input_tokens: 134016 - an xai figure -
    # across 242 consecutive claude_code turns, because the metadata merge
    # never cleared a key the new provider does not report.
    inference = fn _messages ->
      receive do
        :finish -> {:ok, "done"}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, %{status: "running"}} = Conversation.submit("Hello", conversation)
    %{run_id: run_id} = :sys.get_state(conversation)

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "metadata.updated",
         metadata: %{provider: "xai", input_tokens: 500, cached_input_tokens: 134_016}
       }}
    )

    assert_receive {:conversation_event,
                    %{event: "metadata.updated", metadata: %{cached_input_tokens: 134_016}}}

    # claude_code reports no cache split, so the figure must read as absent.
    send(
      conversation,
      {:tool_event, run_id,
       %{event: "metadata.updated", metadata: %{provider: "claude_code", input_tokens: 700}}}
    )

    assert_receive {:conversation_event, %{event: "metadata.updated", metadata: switched}}
    refute Map.has_key?(switched, :cached_input_tokens)
    assert switched[:input_tokens] == 700

    # Within one provider, a partial update still keeps prior figures.
    send(
      conversation,
      {:tool_event, run_id,
       %{event: "metadata.updated", metadata: %{provider: "claude_code", context_limit: 200_000}}}
    )

    assert_receive {:conversation_event, %{event: "metadata.updated", metadata: same_provider}}
    assert same_provider[:input_tokens] == 700
  end

  test "measured provider rounds accumulate billed usage without changing the meter" do
    parent = self()

    inference = fn _messages ->
      send(parent, {:inference, self()})

      receive do
        :finish -> {:ok, %{text: "done", input_tokens: 40, output_tokens: 6}}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, %{status: "running"}} = Conversation.submit("Hello", conversation)
    assert_receive {:inference, infer_pid}
    %{run_id: run_id} = :sys.get_state(conversation)

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "metadata.updated",
         metadata: %{
           provider: "claude_code",
           input_tokens: 100,
           cached_input_tokens: 80,
           output_tokens: 12
         }
       }}
    )

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "metadata.updated",
         metadata: %{
           provider: "claude_code",
           input_tokens: 150,
           cached_input_tokens: 120,
           output_tokens: 9
         }
       }}
    )

    assert_receive {:conversation_event, %{event: "metadata.updated", metadata: first}}
    assert first[:usage_turns] == 1
    assert first[:usage_input_tokens] == 100
    assert first[:usage_cache_tokens] == 80
    assert first[:usage_output_tokens] == 12
    assert first[:input_tokens] == 100

    assert_receive {:conversation_event, %{event: "metadata.updated", metadata: second}}
    assert second[:usage_turns] == 2
    assert second[:usage_input_tokens] == 250
    assert second[:usage_cache_tokens] == 200
    assert second[:usage_output_tokens] == 21
    assert second[:input_tokens] == 150

    # Settling the infer must not double-count the last tool-round report.
    send(infer_pid, :finish)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    snap = Conversation.snapshot(conversation)
    assert snap.usage_turns == 2
    assert snap.usage_input_tokens == 250
    assert snap.usage_cache_tokens == 200
    assert snap.usage_output_tokens == 21
    assert snap.input_tokens == 40
  end

  test "a tool-free infer still records one usage turn from the final report" do
    inference = fn _messages ->
      {:ok, %{text: "hi", input_tokens: 25, cached_input_tokens: 10, output_tokens: 4}}
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("Hello", conversation)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    snap = Conversation.snapshot(conversation)
    assert snap.usage_turns == 1
    assert snap.usage_input_tokens == 25
    assert snap.usage_cache_tokens == 10
    assert snap.usage_output_tokens == 4
    assert snap.input_tokens == 25
  end

  test "cancel keeps the streamed partial reply and restates context from memory" do
    inference = fn _messages ->
      receive do
        :finish -> {:ok, "should not arrive"}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, %{status: "running"}} = Conversation.submit("Hello", conversation)

    %{run_id: run_id} = :sys.get_state(conversation)
    send(conversation, {:assistant_delta, run_id, "partial an"})
    send(conversation, {:assistant_delta, run_id, "swer"})
    assert_receive {:conversation_event, %{event: "assistant.delta", text: "swer"}}

    assert {:ok, %{status: "idle", messages: messages}} = Conversation.cancel(conversation)

    # What the user watched stream survives the cancel in the transcript…
    assert List.last(messages) == %{role: "assistant", text: "partial answer"}

    # …and the provider-native continuation is dropped, because it never saw
    # the cancelled turn: the next run replays the in-memory transcript, and
    # the advertised usage restates from that same memory.
    assert %{input: [], context_provider: nil, context_model: nil} = :sys.get_state(conversation)

    assert_receive {:conversation_event,
                    %{event: "metadata.updated", metadata: %{input_tokens: tokens}}}

    assert is_integer(tokens) and tokens > 0
    assert_receive {:conversation_event, %{event: "assistant.cancelled"}}
  end

  test "cancel kills a running REPL tool rather than waiting for its timeout" do
    {:ok, repl_holder} = Agent.start_link(fn -> nil end)

    inference = fn _messages ->
      repl_holder
      |> Agent.get(& &1)
      |> AgentRepl.eval("Process.sleep(:infinity)")
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false)

    repl = Conversation.repl(conversation)
    :ok = AgentRepl.set_permission_mode(repl, "allow_all")
    Agent.update(repl_holder, fn _ -> repl end)

    assert {:ok, %{status: "running"}} = Conversation.submit("run a tool", conversation)
    Process.sleep(25)
    assert {:ok, %{status: "idle"}} = Conversation.cancel(conversation)

    # A fresh eval must run now, not after the cancelled tool's two-minute timeout.
    task = Task.async(fn -> AgentRepl.eval(repl, "1 + 1") end)
    assert {:ok, {:ok, "2"}} = Task.yield(task, 500) || Task.shutdown(task, :brutal_kill)
  end

  test "an agent conversation scopes snapshots and events to its agent id" do
    inference = fn _ -> {:ok, "Done"} end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "research")

    :ok = Conversation.subscribe(self(), conversation)

    assert %{agent_id: "research", messages: []} = Conversation.snapshot(conversation)
    assert {:ok, _} = Conversation.submit("Investigate", conversation)
    assert_receive {:conversation_event, %{event: "message.created", agent_id: "research"}}

    assert_receive {:conversation_event, %{event: "assistant.completed", agent_id: "research"}},
                   1_000
  end

  test "messages arriving during a run queue and start a follow-up run" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "worker")

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, first_task, [%{text: "first"}]}

    assert {:ok, %{queue_count: 1}} = Conversation.enqueue("agent-2", "steer", 7, conversation)

    assert_receive {:conversation_event,
                    %{
                      event: "inbox.queued",
                      queue_count: 1,
                      message: %{role: "user", text: "[from: agent-2]\n\nsteer"}
                    }}

    assert %{queued_messages: [%{role: "user", text: "[from: agent-2]\n\nsteer"}]} =
             Conversation.snapshot(conversation)

    send(first_task, {:finish, "first complete"})
    assert_receive {:inference_started, second_task, messages}, 1_000

    assert Enum.map(messages, & &1.text) == [
             "first",
             "first complete",
             "[from: agent-2]\n\nsteer"
           ]

    # The follow-up run announces itself: without this a terminal that saw
    # assistant.completed believes the agent is idle and Esc cannot cancel.
    assert_receive {:conversation_event, %{event: "run.started"}}

    send(second_task, {:finish, "done"})
  end

  test "queued messages wait for the run unless explicitly steered" do
    parent = self()

    inference = fn messages, on_inbox ->
      send(parent, {:inference_started, self(), messages})
      receive do: (:tool_break -> send(parent, {:injected, on_inbox.()}))
      receive do: (:tool_break -> send(parent, {:injected, on_inbox.()}))
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "worker")

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, first_task, [%{text: "first"}]}

    # Queued but not steered: a tool break must not deliver it.
    assert {:ok, %{queue_count: 1}} = Conversation.submit("hold this", conversation)
    send(first_task, :tool_break)
    assert_receive {:injected, []}

    # Steering promotes the current inbox; later arrivals keep queueing.
    assert {:ok, %{steer_count: 1, queue_count: 0}} = Conversation.steer(conversation)
    assert_receive {:conversation_event, %{event: "inbox.steering", steer_count: 1}}
    assert {:ok, %{steer_count: 1, queue_count: 1}} = Conversation.submit("later", conversation)

    send(first_task, :tool_break)
    assert_receive {:injected, [%{role: "user", text: "hold this"}]}

    assert_receive {:conversation_event,
                    %{event: "inbox.drained", queue_count: 1, queued_messages: [%{text: "later"}]}}

    # The unsteered message is delivered when the run settles, as its own run.
    send(first_task, {:finish, "first complete"})
    assert_receive {:inference_started, _second_task, messages}, 1_000
    assert List.last(messages).text == "later"
  end

  test "settled runs deliver queued messages one per turn in FIFO order" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "worker")

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, first_task, [%{text: "first"}]}

    assert {:ok, %{queue_count: 1}} = Conversation.submit("second", conversation)
    assert {:ok, %{queue_count: 2}} = Conversation.submit("third", conversation)

    # First settle: exactly one queued message becomes its own turn, and the
    # drain event reports the other still pending.
    send(first_task, {:finish, "first done"})

    assert_receive {:conversation_event,
                    %{event: "inbox.drained", queue_count: 1, queued_messages: [%{text: "third"}]}}

    assert_receive {:inference_started, second_task, second_messages}, 1_000
    user_texts = fn messages -> for %{role: "user"} = m <- messages, do: m.text end
    assert user_texts.(second_messages) == ["first", "second"]

    # Second settle delivers the remaining message as its own turn.
    send(second_task, {:finish, "second done"})

    assert_receive {:conversation_event,
                    %{event: "inbox.drained", queue_count: 0, queued_messages: []}}

    assert_receive {:inference_started, third_task, third_messages}, 1_000
    assert user_texts.(third_messages) == ["first", "second", "third"]

    # No fourth run: the queue is exhausted.
    send(third_task, {:finish, "third done"})
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
    refute_receive {:inference_started, _task, _messages}, 200
  end

  test "Enter steering during a tool call dispatches only the FIFO queue head" do
    parent = self()

    inference = fn messages, on_inbox ->
      send(parent, {:inference_started, self(), messages})
      receive do: (:tool_break -> send(parent, {:injected, on_inbox.()}))
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "worker")

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("running", conversation)
    assert_receive {:inference_started, task, [%{text: "running"}]}

    assert {:ok, %{queue_count: 1}} = Conversation.submit("first queued", conversation)
    assert {:ok, %{queue_count: 2}} = Conversation.submit("second queued", conversation)
    assert {:ok, %{steer_count: 1, queue_count: 1}} = Conversation.steer(conversation)

    assert_receive {:conversation_event,
                    %{
                      event: "inbox.steering",
                      steer_count: 1,
                      queue_count: 1,
                      queued_messages: [%{text: "second queued"}]
                    }}

    assert %{
             steered_messages: [%{text: "first queued"}],
             queued_messages: [%{text: "second queued"}]
           } =
             Conversation.snapshot(conversation)

    send(task, :tool_break)
    assert_receive {:injected, [%{role: "user", text: "first queued"}]}
    send(task, {:finish, "done"})
  end

  test "unqueue pops the newest queued user message for editing" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "worker")

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, task, _}

    assert {:ok, %{queue_count: 1}} = Conversation.submit("draft one", conversation)

    assert {:ok, %{queue_count: 2}} =
             Conversation.enqueue("agent-2", "from a peer", 7, conversation)

    # Only the user's own message is eligible, even when a peer message is newer.
    assert {:ok, %{text: "draft one", queue_count: 1}} = Conversation.unqueue(conversation)
    assert_receive {:conversation_event, %{event: "inbox.popped", queue_count: 1, index: 0}}
    assert {:error, "nothing queued to edit"} = Conversation.unqueue(conversation)

    send(task, {:finish, "done"})
  end

  test "unsteer returns the newest user steer to the queue" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, inference: inference, store: false, agent_id: "worker")

    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("first", conversation)
    assert_receive {:inference_started, task, _}

    assert {:ok, %{queue_count: 1}} = Conversation.submit("keep queued", conversation)
    assert {:ok, %{steer_count: 1, queue_count: 0}} = Conversation.steer(conversation)

    assert {:ok, %{steer_count: 1, queue_count: 1}} =
             Conversation.submit("also queued", conversation)

    assert {:ok, snapshot} = Conversation.unsteer(conversation)

    assert snapshot.steer_count == 0
    assert Enum.map(snapshot.queued_messages, & &1.text) == ["also queued", "keep queued"]

    assert_receive {:conversation_event,
                    %{
                      event: "inbox.unsteered",
                      steer_count: 0,
                      queue_count: 2
                    }}

    assert {:error, "nothing steered to return"} = Conversation.unsteer(conversation)

    send(task, {:finish, "done"})
  end

  test "snapshots default stale live permission settings after an upgrade" do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: fn _ -> {:ok, "unused"} end,
        store: false,
        agent_id: "stale-settings"
      )

    :sys.replace_state(conversation, fn state ->
      %{state | settings: Map.delete(state.settings, :permission_mode)}
    end)

    assert Conversation.snapshot(conversation).permission_mode == "manual"
  end

  test "the REPL exposes its stable agent identity" do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: fn _ -> {:ok, "unused"} end,
        store: false,
        agent_id: "research"
      )

    assert {:ok, "\"research\""} =
             AgentRepl.eval(Conversation.repl(conversation), "Brood.whoami()")
  end

  test "the agent inventory exposes dormant agents without starting a PID" do
    dormant = Enum.filter(Agents.list(), &is_nil(&1.pid))
    assert [%{id: id} | _] = dormant
    assert is_binary(id)
    # Listing never wakes an agent, so a dormant agent is idle (or archived
    # as inactive) - never running.
    assert Enum.all?(dormant, &(&1.status in ["idle", "inactive"]))
  end

  test "the snapshot reports when the active run started and clears it when idle" do
    parent = self()

    inference = fn messages ->
      send(parent, {:inference, self(), messages})
      receive do: (:finish -> {:ok, %{text: "done"}})
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)

    assert %{run_started_at: nil, status: "idle"} = Conversation.snapshot(conversation)

    before = DateTime.utc_now()
    assert {:ok, _} = Conversation.submit("long task", conversation)
    assert_receive {:inference, task_pid, _}, 1_000

    %{run_started_at: reported, status: "running"} = Conversation.snapshot(conversation)
    assert {:ok, started, _} = DateTime.from_iso8601(reported)
    assert DateTime.compare(started, before) != :lt
    assert DateTime.compare(started, DateTime.utc_now()) != :gt

    # Reading the snapshot again mid-run reports the same start: a client that
    # reopens the conversation must not restart the clock.
    assert %{run_started_at: ^reported} = Conversation.snapshot(conversation)

    send(task_pid, :finish)

    assert eventually(fn -> Conversation.snapshot(conversation).status == "idle" end)
    assert %{run_started_at: nil} = Conversation.snapshot(conversation)
  end

  defp eventually(check, attempts \\ 40)

  defp eventually(check, attempts) when attempts > 0 do
    if check.() do
      true
    else
      Process.sleep(25)
      eventually(check, attempts - 1)
    end
  end

  defp eventually(_check, 0), do: false

  test "seed_transcript fills an empty conversation and refuses a nonempty one" do
    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        inference: fn _ -> {:ok, "unused"} end,
        store: false,
        agent_id: "seed-empty"
      )

    prefix = [
      %{role: "user", text: "start here"},
      %{role: "assistant", text: "ok"}
    ]

    assert :ok = Conversation.seed_transcript(prefix, conversation)
    assert %{messages: ^prefix} = Conversation.snapshot(conversation)

    assert {:error, "conversation is not empty"} =
             Conversation.seed_transcript(prefix, conversation)
  end

  test "starting a new user turn auto-clears a fully completed todo list" do
    agent_id = "auto-clear-done-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{name: "claimed-#{agent_id}"})
    on_exit(fn -> File.rm_rf(Path.dirname(Todo.path(agent_id))) end)

    assert {:ok, _} =
             Todo.write(agent_id, [
               %{task: "trace handler", status: :completed},
               %{task: "verify fix", status: :completed}
             ])

    parent = self()

    inference = fn _messages ->
      send(parent, {:runtime_ctx, Prompt.runtime_context(agent_id: agent_id, agents: [])})
      {:ok, "next turn"}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    # Completed todos remain visible before the next turn starts.
    assert length(Conversation.snapshot(conversation).todos) == 2

    assert {:ok, _} = Conversation.submit("start new task", conversation)

    assert_receive {:conversation_event, %{event: "todos.updated", todos: []}}, 1_000
    assert_receive {:runtime_ctx, runtime_ctx}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    refute runtime_ctx =~ "## Current todo"
    refute runtime_ctx =~ "trace handler"
    assert Todo.read(agent_id) == []
    assert Conversation.snapshot(conversation).todos == []
  end

  test "starting a new user turn preserves todo lists with open or in-progress items" do
    agent_id = "preserve-open-#{System.unique_integer([:positive])}"
    :ok = AgentMetadata.update(agent_id, %{name: "claimed-#{agent_id}"})
    on_exit(fn -> File.rm_rf(Path.dirname(Todo.path(agent_id))) end)

    assert {:ok, _} =
             Todo.write(agent_id, [
               %{task: "done step", status: :completed},
               %{task: "active step", status: :in_progress}
             ])

    parent = self()

    inference = fn _messages ->
      send(parent, {:runtime_ctx, Prompt.runtime_context(agent_id: agent_id, agents: [])})
      {:ok, "continuing"}
    end

    {:ok, conversation} =
      Conversation.start_link(name: nil, agent_id: agent_id, inference: inference, store: false)

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("keep going", conversation)

    assert_receive {:runtime_ctx, runtime_ctx}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
    refute_received {:conversation_event, %{event: "todos.updated", todos: []}}

    assert runtime_ctx =~ "## Current todo"
    assert runtime_ctx =~ "active step"
    assert length(Todo.read(agent_id)) == 2
    assert length(Conversation.snapshot(conversation).todos) == 2
  end

  test "persists and slices native provider_session across codex turns" do
    agent_id = "codex-session-#{System.unique_integer([:positive])}"
    parent = self()

    inference = fn messages ->
      send(parent, {:turn_input, messages})

      {:ok,
       %{
         text: "reply",
         provider: "codex",
         model: "gpt-5.6-sol",
         provider_session: %{
           provider: "codex",
           model: "gpt-5.6-sol",
           session_id: "thread-xyz",
           version: Brood.Server.Codex.session_version(),
           cwd: Brood.Server.Codex.sandbox_dir()
         }
       }}
    end

    :ok =
      AgentMetadata.update(agent_id, %{
        name: "claimed-#{agent_id}",
        provider: "codex",
        model: "gpt-5.6-sol"
      })

    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(agent_id))) end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: inference,
        store: false
      )

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("first message", conversation)
    assert_receive {:turn_input, turn1_input}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
    assert length(turn1_input) == 1

    state_after_1 = :sys.get_state(conversation)

    assert %{provider: "codex", model: "gpt-5.6-sol", session_id: "thread-xyz", cursor: 2} =
             state_after_1.provider_session

    # Native codex session slices from cursor, sending only the new user message
    next_state = %{
      state_after_1
      | messages: state_after_1.messages ++ [%{role: "user", text: "second message"}]
    }

    assert [%{role: "user", content: [%{text: "second message"}]}] =
             Brood.Server.Conversation.Messages.provider_input(next_state)

    # A legacy v1 codex provider_session (missing version) must NOT slice so the
    # next turn replays full canonical history into a fresh persistent-cwd thread.
    legacy_state = %{
      next_state
      | provider_session: Map.delete(next_state.provider_session, :version)
    }

    refute Brood.Server.Conversation.Messages.compatible_provider_session?(legacy_state)
    assert length(Brood.Server.Conversation.Messages.provider_input(legacy_state)) == 3

    # A codex session from a relocated state_dir (mismatched cwd) must also replay full history.
    relocated_state =
      put_in(next_state, [:provider_session, :cwd], "/relocated/state_dir/codex-sandbox")

    refute Brood.Server.Conversation.Messages.compatible_provider_session?(relocated_state)
    assert length(Brood.Server.Conversation.Messages.provider_input(relocated_state)) == 3

    assert {:ok, _} = Conversation.submit("second message", conversation)
    assert_receive {:turn_input, _turn2_messages}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    state_after_2 = :sys.get_state(conversation)

    assert %{provider: "codex", model: "gpt-5.6-sol", session_id: "thread-xyz", cursor: 4} =
             state_after_2.provider_session
  end

  test "unrelated 'session foo not found' errors do not clear provider_session, while Codex thread-not-found does" do
    agent_id = "codex-stale-regex-#{System.unique_integer([:positive])}"
    parent = self()
    attempts = :counters.new(1, [])

    inference = fn messages ->
      n = :counters.add(attempts, 1, 1) |> then(fn :ok -> :counters.get(attempts, 1) end)
      send(parent, {:attempt, n, length(messages)})

      case n do
        1 ->
          {:ok,
           %{
             text: "first",
             provider: "codex",
             model: "gpt-5.6-sol",
             provider_session: %{
               provider: "codex",
               model: "gpt-5.6-sol",
               session_id: "thr-1",
               version: Brood.Server.Codex.session_version(),
               cwd: Brood.Server.Codex.sandbox_dir()
             }
           }}

        2 ->
          # Generic unrelated error should NOT clear provider_session or auto-retry.
          {:error, "MCP tool error: session foo not found"}

        3 ->
          # Explicit Codex thread-not-found SHOULD clear provider_session and retry once.
          {:error, "Codex thread thr-1 not found (CLI started replacement thread thr-2)"}

        4 ->
          {:ok,
           %{
             text: "recovered",
             provider: "codex",
             model: "gpt-5.6-sol",
             provider_session: %{
               provider: "codex",
               model: "gpt-5.6-sol",
               session_id: "thr-fresh",
               version: Brood.Server.Codex.session_version(),
               cwd: Brood.Server.Codex.sandbox_dir()
             }
           }}
      end
    end

    :ok =
      AgentMetadata.update(agent_id, %{
        name: "claimed-#{agent_id}",
        provider: "codex",
        model: "gpt-5.6-sol"
      })

    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(agent_id))) end)

    {:ok, conversation} =
      Conversation.start_link(
        name: nil,
        agent_id: agent_id,
        inference: inference,
        store: false
      )

    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("hello", conversation)
    assert_receive {:attempt, 1, 1}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000

    # Turn 2 fails with generic "session foo not found" -> surfaces failure without auto-retry.
    assert {:ok, _} = Conversation.submit("second", conversation)
    assert_receive {:attempt, 2, _}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.failed"}}, 1_000
    refute_receive {:attempt, 3, _}, 150

    # Turn 3 fails with Codex thread-not-found -> auto-retries once and completes without failing.
    assert {:ok, _} = Conversation.submit("third", conversation)
    assert_receive {:attempt, 3, _}, 1_000
    assert_receive {:attempt, 4, _}, 1_000
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
    refute_received {:conversation_event, %{event: "assistant.failed"}}
    assert %{session_id: "thr-fresh"} = :sys.get_state(conversation).provider_session
  end

  test "unmeasured provider turns refresh estimated input_tokens as the transcript grows without double-counting output_tokens" do
    reply_body = String.duplicate("analysis ", 400)

    inference = fn _messages ->
      {:ok, %{text: reply_body, provider: "codex", model: "gpt-5.6-luna", output_tokens: 60}}
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("first prompt", conversation)

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", metadata: first_meta, context: first_ctx}},
                   1_000

    assert first_meta.output_tokens == 60
    assert first_meta.input_tokens_source == :estimated
    assert first_meta.input_tokens == first_ctx.used
    assert first_ctx.used > 0

    assert {:ok, _} = Conversation.submit(String.duplicate("more context ", 400), conversation)

    assert_receive {:conversation_event,
                    %{event: "assistant.completed", metadata: second_meta, context: second_ctx}},
                   1_000

    assert second_meta.output_tokens == 60
    assert second_meta.input_tokens_source == :estimated
    assert second_meta.input_tokens == second_ctx.used
    assert second_ctx.used > first_ctx.used
  end

  test "measured final turns bill full-turn billed_input_tokens, keep single-request context meter, and advance measurement message count" do
    inference = fn _messages ->
      {:ok,
       %{
         text: "measured reply",
         provider: "codex",
         model: "gpt-5.6-luna",
         input_tokens: 1_000,
         cached_input_tokens: 800,
         billed_input_tokens: 2_500,
         billed_cached_input_tokens: 2_000,
         output_tokens: 25
       }}
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    assert {:ok, _} = Conversation.submit("turn one", conversation)
    assert_receive {:conversation_event, %{event: "assistant.completed", context: ctx1}}, 1_000
    assert ctx1.used == 1_000
    assert ctx1.source == :measured

    snap1 = Conversation.snapshot(conversation)
    assert snap1.usage_input_tokens == 2_500
    assert snap1.usage_cache_tokens == 2_000
    assert snap1.usage_output_tokens == 25
    refute Map.has_key?(snap1, :billed_input_tokens)
    refute Map.has_key?(snap1, :billed_cached_input_tokens)

    state1 = :sys.get_state(conversation)
    assert state1.context_measurement_message_count == length(state1.messages)
  end

  test "tool.completed and non-billing metadata.updated broadcast live context mid-turn without double-billing" do
    parent = self()

    inference = fn _messages ->
      send(parent, {:infer, self()})

      receive do
        :finish ->
          {:ok,
           %{
             text: "done",
             provider: "codex",
             model: "gpt-5.6-luna",
             input_tokens: 12_000,
             cached_input_tokens: 10_000,
             billed_input_tokens: 25_000,
             billed_cached_input_tokens: 20_000,
             output_tokens: 55
           }}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("check live updates", conversation)
    assert_receive {:infer, infer_pid}, 1_000
    %{run_id: run_id} = :sys.get_state(conversation)

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: "c1",
         code: "Brood.read(\"README.md\")",
         description: "Read README",
         status: "success",
         output: String.duplicate("readme ", 400)
       }}
    )

    assert_receive {:conversation_event, %{event: "tool.completed", context: tool_ctx}}, 1_000
    assert tool_ctx.used > 0

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "metadata.updated",
         account_usage?: false,
         metadata: %{
           provider: "codex",
           model: "gpt-5.6-luna",
           input_tokens: 9_500,
           cached_input_tokens: 8_000
         }
       }}
    )

    assert_receive {:conversation_event,
                    %{event: "metadata.updated", metadata: live_meta, context: live_ctx}},
                   1_000

    assert live_meta.input_tokens == 9_500
    assert live_ctx.used == 9_500
    assert live_ctx.source == :measured
    refute Map.get(live_meta, :usage_turns)

    send(infer_pid, :finish)

    assert_receive {:conversation_event, %{event: "assistant.completed", metadata: final_meta}},
                   1_000

    assert final_meta.output_tokens == 55
    snap = Conversation.snapshot(conversation)
    assert snap.usage_turns == 1
    assert snap.usage_input_tokens == 25_000
    assert snap.usage_cache_tokens == 20_000
    assert snap.usage_output_tokens == 55
  end

  test "rejected live metadata after pruning preserves projected context growth and measured baseline adds large tool output" do
    parent = self()

    inference = fn _messages ->
      send(parent, {:infer, self()})

      receive do
        :finish ->
          {:ok,
           %{
             text: "done",
             provider: "codex",
             model: "gpt-5.6-luna",
             input_tokens: 30_000,
             cached_input_tokens: 28_000,
             output_tokens: 40
           }}
      end
    end

    {:ok, conversation} = Conversation.start_link(name: nil, inference: inference, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    assert {:ok, _} = Conversation.submit("start", conversation)
    assert_receive {:infer, infer_pid}, 1_000
    %{run_id: run_id} = :sys.get_state(conversation)

    # Pre-result rollout measurement anchors at 30_000 before tool c1 lands.
    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "metadata.updated",
         account_usage?: false,
         metadata: %{provider: "codex", model: "gpt-5.6-luna", input_tokens: 30_000}
       }}
    )

    assert_receive {:conversation_event, %{event: "metadata.updated", context: base_ctx}}, 1_000
    assert base_ctx.used == 30_000

    # Large tool c1 lands after the measurement: live context must rise above 30_000.
    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: "c1",
         code: "read()",
         description: "Read large file",
         status: "success",
         output: String.duplicate("a", 40_000)
       }}
    )

    assert_receive {:conversation_event, %{event: "tool.completed", context: after_c1}}, 1_000
    assert after_c1.used >= 39_000
    assert Conversation.snapshot(conversation).context.used == after_c1.used

    # Prune c1 (invalidating projection for this run), then receive a large c2 tool result,
    # followed by a rejected live measurement: post-prune growth from c2 must NOT be erased.
    assert {:ok, _} = Conversation.prune_tool_calls(["c1"], conversation)

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "tool.completed",
         tool: "elixir_repl",
         call_id: "c2",
         code: "read2()",
         description: "Read second large file",
         status: "success",
         output: String.duplicate("b", 40_000)
       }}
    )

    assert_receive {:conversation_event, %{event: "tool.completed", context: after_c2}}, 1_000
    assert after_c2.used > 30_000

    send(
      conversation,
      {:tool_event, run_id,
       %{
         event: "metadata.updated",
         account_usage?: false,
         metadata: %{provider: "codex", model: "gpt-5.6-luna", input_tokens: 31_000}
       }}
    )

    assert_receive {:conversation_event, %{event: "metadata.updated", context: after_rejected}},
                   1_000

    assert after_rejected.used == after_c2.used
    # Pruning c1 and adding an equal-sized c2 must stay near after_c1 instead of resurrecting c1.
    assert abs(after_c2.used - after_c1.used) < 500

    send(infer_pid, :finish)
    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 1_000
  end
end
