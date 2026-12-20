defmodule Brood.Server.CompactionTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{
    AgentMetadata,
    AgentRepl,
    Agents,
    Compaction,
    Conversation,
    ConversationStore,
    Dispatch
  }

  setup do
    previous_inference = Application.get_env(:brood_server, :default_inference)

    on_exit(fn ->
      if is_nil(previous_inference) do
        Application.delete_env(:brood_server, :default_inference)
      else
        Application.put_env(:brood_server, :default_inference, previous_inference)
      end

      Application.delete_env(:brood_server, :compaction_inference)
      AgentMetadata.update_defaults(%{compact_ratio: nil})
    end)

    :ok
  end

  defp assert_eventually(fun, attempts \\ 80) do
    if fun.() do
      true
    else
      if attempts <= 0 do
        flunk("condition was not met in time")
      else
        Process.sleep(25)
        assert_eventually(fun, attempts - 1)
      end
    end
  end

  describe "Compaction.context_overflow?/1" do
    test "recognizes context-length errors across major providers" do
      assert Compaction.context_overflow?(
               "OpenAI returned HTTP 400 (This model's maximum context length is 128000 tokens. context_length_exceeded)"
             )

      assert Compaction.context_overflow?(
               "Anthropic returned HTTP 400 (prompt is too long: 215000 tokens > 200000 maximum)"
             )

      assert Compaction.context_overflow?(
               "Google AI Studio returned HTTP 400 (The input token count exceeds the maximum number of tokens allowed)"
             )

      assert Compaction.context_overflow?(
               "Antigravity returned HTTP 400 (Request exceeds the model's context window)"
             )

      assert Compaction.context_overflow?("OpenRouter returned HTTP 413 (payload too large)")
      assert Compaction.context_overflow?("Claude Code: input is too long for this model")
    end

    test "does not misclassify auth, rate limit, or unrelated 400 errors" do
      refute Compaction.context_overflow?("Anthropic returned HTTP 401 (invalid x-api-key)")
      refute Compaction.context_overflow?("OpenAI returned HTTP 429 (rate limit reached)")
      refute Compaction.context_overflow?("OpenAI returned HTTP 400 (invalid tool_call_id)")
      refute Compaction.context_overflow?(nil)
    end
  end

  describe "Compaction.fit_for_budget/2 and progressive summarization" do
    test "chunks oversized transcripts and folds them progressively into one summary" do
      {:ok, repl} = AgentRepl.start_link(name: nil, agent_id: "chunk-test")
      parent = self()

      # Build a history way over a 2_500-token summarizer budget.
      messages =
        for i <- 1..12 do
          %{
            role: if(rem(i, 2) == 1, do: "user", else: "assistant"),
            text: "turn #{i}: " <> String.duplicate("detail-#{i} ", 400)
          }
        end

      settings = %{
        provider: "openai",
        model: "gpt-5.2",
        effort: "medium",
        service_tier: "default",
        fast_mode: false
      }

      Application.put_env(:brood_server, :compaction_inference, fn batch, focus ->
        send(parent, {:chunk_call, length(batch), focus, List.first(batch).text})
        {:ok, "### Goal\nChunk summary (#{length(batch)} msgs)"}
      end)

      assert {:ok, final} =
               Compaction.summarize(
                 messages,
                 settings,
                 [budget: 2_500, focus: "keep auth decisions"],
                 "chunk-test",
                 repl
               )

      assert final =~ "Chunk summary"

      calls = drain_chunk_calls([])
      assert length(calls) >= 2
      # Subsequent chunks receive the prior rolling summary at the head.
      assert Enum.at(calls, 1) |> elem(3) =~ "Prior rolling summary:"
      assert List.last(calls) |> elem(2) == "keep auth decisions"
    end

    test "halves budget and retries when the summarizer provider rejects for context overflow" do
      {:ok, repl} = AgentRepl.start_link(name: nil, agent_id: "retry-test")
      counter = :counters.new(1, [:atomics])

      messages =
        for i <- 1..10 do
          %{role: "user", text: "section #{i}: " <> String.duplicate("alpha ", 350)}
        end

      settings = %{
        provider: "openai",
        model: "gpt-5.2",
        effort: "medium",
        service_tier: "default",
        fast_mode: false
      }

      Application.put_env(:brood_server, :compaction_inference, fn batch, _focus ->
        attempt = :counters.get(counter, 1) + 1
        :counters.put(counter, 1, attempt)

        if attempt == 1 do
          {:error, "OpenAI returned HTTP 400 (context_length_exceeded)"}
        else
          {:ok, "### Goal\nRecovered on attempt #{attempt} with #{length(batch)} msgs"}
        end
      end)

      assert {:ok, summary} =
               Compaction.summarize(messages, settings, [budget: 6_000], "retry-test", repl)

      assert summary =~ "Recovered on attempt"
      assert :counters.get(counter, 1) >= 2
    end
  end

  describe "manual and RPC compaction" do
    test "visible scrollback, pages and rewinds span the boundary without rehydrating model history" do
      {:ok, agent} = Agents.create()
      on_exit(fn -> Agents.delete(agent.id) end)
      :ok = Agents.subscribe(self())
      parent = self()
      id = agent.id

      Application.put_env(:brood_server, :default_inference, fn messages ->
        send(parent, {:provider_input, messages})
        {:ok, %{text: "reply", input_tokens: 123}}
      end)

      Application.put_env(:brood_server, :compaction_inference, fn _ -> {:ok, "abbreviated"} end)

      call = fn method, params ->
        %{conversation: snapshot} =
          Dispatch.handle(%{
            "id" => "timeline",
            "method" => "conversation." <> method,
            "params" => Map.put(params, "agent_id", id)
          })

        snapshot
      end

      archive = "only-in-archive-" <> String.duplicate("z", 12_000) <> "-end"
      call.("send", %{"text" => archive})
      assert_receive {:provider_input, _}, 3_000
      assert_receive {:conversation_event, %{agent_id: ^id, event: "assistant.completed"}}, 3_000
      call.("compact", %{})

      assert_receive {:conversation_event,
                      %{event: "conversation.replaced", agent_id: ^id, conversation: replacement}},
                     3_000

      assert [%{text: ^archive}, %{text: "reply"}, %{kind: "summary"}, %{kind: "compaction"}] =
               replacement.messages

      assert %{history_total: 4, history_omitted: 2, messages: [summary, marker]} =
               call.("get", %{"limit" => 2})

      assert %{
               history_total: 4,
               history_omitted: 0,
               messages: [%{text: ^archive}, %{text: "reply"}]
             } =
               call.("get", %{"limit" => 2, "before" => 2})

      assert {:ok, [_, _]} = ConversationStore.load(id)
      assert replacement.context.used < 2000
      assert %{messages: [%{text: ^archive} | _]} = call.("send", %{"text" => "next"})
      assert_receive {:provider_input, next}, 3_000
      refute Enum.any?(next, &String.contains?(&1.text, archive))
      assert List.last(next).text == "next"
      assert_receive {:conversation_event, %{agent_id: ^id, event: "assistant.completed"}}, 3_000

      for {index, active} <- [{0, [archive]}, {4, [summary.text, marker.text, "next"]}] do
        forked = call.("fork", %{"through" => index})
        on_exit(fn -> Agents.delete(forked.agent_id) end)
        assert length(forked.messages) == index + 1
        assert {:ok, rows} = ConversationStore.load(forked.agent_id)
        assert Enum.map(rows, & &1.text) == active
      end
    end

    test "manual conversation.compact compacts in-place, preserves REPL bindings, and persists durably" do
      {:ok, agent} = Agents.create()
      on_exit(fn -> Agents.delete(agent.id) end)
      :ok = Agents.subscribe(self())

      Application.put_env(:brood_server, :default_inference, fn _messages ->
        {:ok, %{text: "implemented feature", input_tokens: 40_000}}
      end)

      assert {:ok, _} = Agents.submit(agent.id, "Build the widget")

      assert_eventually(fn ->
        {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
        true
      end)

      # Seed a live REPL binding and verify it survives compaction.
      conv_pid = :sys.get_state(Agents).agents[agent.id]
      repl = Conversation.repl(conv_pid)
      assert {:ok, _} = AgentRepl.eval(repl, "surviving_binding = %{ok: true}")

      parent = self()

      Application.put_env(:brood_server, :compaction_inference, fn messages, focus ->
        send(parent, {:compact_seen, messages, focus})
        {:ok, "### Goal\nBuild the widget\n\n### Next action\nAdd tests"}
      end)

      assert %{conversation: %{status: "compacting"}} =
               Dispatch.handle(%{
                 "id" => "cmp-1",
                 "method" => "conversation.compact",
                 "params" => %{"agent_id" => agent.id, "focus" => "widget tests"}
               })

      assert_receive {:compact_seen, _messages, "widget tests"}, 3_000

      assert_receive {:conversation_event, %{event: "conversation.compacting", agent_id: id}},
                     3_000

      assert id == agent.id

      assert_receive {:conversation_event, %{event: "conversation.replaced", agent_id: ^id}},
                     3_000

      assert {:ok, snapshot} = Agents.snapshot(agent.id)
      assert snapshot.status == "idle"

      [summary, marker] = snapshot.messages
      assert summary.role == "user"
      assert summary.kind == "summary"
      assert summary.text =~ "## Compacted conversation summary"
      assert summary.text =~ "Build the widget"
      assert summary.text =~ "surviving_binding"

      assert marker.role == "system"
      assert marker.kind == "compaction"
      assert marker.text =~ "✂ Context compacted"

      # Durable replay matches the compacted transcript.
      assert {:ok, replayed} = ConversationStore.load(agent.id)
      assert length(replayed) == 2
      assert Enum.at(replayed, 0).kind == "summary"
      assert Enum.at(replayed, 1).kind == "compaction"

      # Live REPL binding is still bound in the same agent.
      assert {:ok, "%{ok: true}"} = AgentRepl.eval(repl, "surviving_binding")
    end
  end

  describe "automatic compaction and oversized-agent recovery" do
    test "an agent already over 100% of its context window compacts on submit instead of bricking" do
      {:ok, agent} = Agents.create()
      on_exit(fn -> Agents.delete(agent.id) end)
      parent = self()

      # Set a small context limit so we can easily exceed 100%, and restore on exit.
      assert {:ok, _} = Agents.update_metadata(agent.id, %{context_limit: 10_000})
      on_exit(fn -> AgentMetadata.put_context_limit(agent.provider, agent.model, nil) end)

      Application.put_env(:brood_server, :default_inference, fn messages ->
        send(parent, {:inference_run, messages})
        {:ok, %{text: "first reply", input_tokens: 15_000}}
      end)

      assert {:ok, _} = Agents.submit(agent.id, "initial prompt")
      assert_receive {:inference_run, _}, 3_000

      assert_eventually(fn ->
        {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
        true
      end)

      # Verify agent is now at 150% (15_000 / 10_000) — previously this permanently bricked submit!
      assert {:ok, %{input_tokens: 15_000, context_limit: 10_000}} = Agents.snapshot(agent.id)

      Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
        send(parent, :compacted_oversized)
        {:ok, "### Goal\nCarry on cleanly\n\n### Next action\nAnswer follow-up"}
      end)

      Application.put_env(:brood_server, :default_inference, fn messages ->
        send(parent, {:post_compact_run, messages})
        {:ok, %{text: "unbricked reply", input_tokens: 1_200}}
      end)

      assert {:ok, _} = Agents.submit(agent.id, "continue please")
      assert_receive :compacted_oversized, 3_000
      assert_receive {:post_compact_run, post_messages}, 3_000

      assert Enum.any?(post_messages, &(&1[:kind] == "summary" and &1.text =~ "Carry on cleanly"))
      assert List.last(post_messages).text == "continue please"

      assert_eventually(fn ->
        {:ok, snap} = Agents.snapshot(agent.id)
        snap.status == "idle" and List.last(snap.messages).text == "unbricked reply"
      end)
    end

    test "reactive context-overflow recovery compacts and retries once automatically" do
      agent_id = "overflow-recover-#{System.unique_integer([:positive])}"
      :ok = AgentMetadata.create(agent_id)
      on_exit(fn -> File.rm_rf(Path.dirname(ConversationStore.path(agent_id))) end)

      parent = self()
      calls = :counters.new(1, [:atomics])

      inference = fn messages ->
        n = :counters.get(calls, 1) + 1
        :counters.put(calls, 1, n)
        send(parent, {:infer_attempt, n, messages})

        cond do
          n == 1 ->
            {:ok, %{text: "first turn done", input_tokens: 100}}

          n == 2 ->
            # Unexpected overflow even though our estimate looked small.
            {:error,
             "Anthropic returned HTTP 400 (prompt is too long: 205000 tokens > 200000 maximum)"}

          true ->
            {:ok, %{text: "recovered after overflow", input_tokens: 800}}
        end
      end

      Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
        send(parent, :overflow_compacted)
        {:ok, "### Goal\nSurvive overflow\n\n### Next action\nFinish answer"}
      end)

      {:ok, pid} =
        Conversation.start_link(
          name: nil,
          agent_id: agent_id,
          inference: inference,
          store: false
        )

      assert {:ok, _} = Conversation.submit("turn 1", pid)
      assert_receive {:infer_attempt, 1, _}, 3_000
      assert_eventually(fn -> Conversation.snapshot(pid).status == "idle" end)

      assert {:ok, _} = Conversation.submit("turn 2 triggers overflow", pid)
      assert_receive {:infer_attempt, 2, _}, 3_000
      assert_receive :overflow_compacted, 3_000
      assert_receive {:infer_attempt, 3, retried_messages}, 3_000

      assert Enum.any?(
               retried_messages,
               &(&1[:kind] == "summary" and &1.text =~ "Survive overflow")
             )

      assert List.last(retried_messages).text == "turn 2 triggers overflow"

      assert_eventually(fn ->
        snap = Conversation.snapshot(pid)
        snap.status == "idle" and List.last(snap.messages).text == "recovered after overflow"
      end)
    end

    test "messages queued during compaction survive journal rewrite and run right after" do
      {:ok, agent} = Agents.create()
      on_exit(fn -> Agents.delete(agent.id) end)
      parent = self()

      Application.put_env(:brood_server, :default_inference, fn messages ->
        send(parent, {:ran, List.last(messages).text})
        {:ok, %{text: "ack", input_tokens: 500}}
      end)

      assert {:ok, _} = Agents.submit(agent.id, "hello")
      assert_receive {:ran, "hello"}, 3_000

      assert_eventually(fn ->
        {:ok, %{status: "idle"}} = Agents.snapshot(agent.id)
        true
      end)

      # Hold compaction open while we queue a user message behind it.
      gate = make_ref()

      Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
        send(parent, {:compacting_now, self(), gate})

        receive do
          {:release, ^gate} -> {:ok, "### Goal\nGreeted\n\n### Next action\nHandle follow-up"}
        end
      end)

      assert {:ok, %{status: "compacting"}} = Agents.compact(agent.id)
      assert_receive {:compacting_now, worker, ^gate}, 3_000

      # User submits while compaction is in flight.
      assert {:ok, %{status: "compacting", queue_count: 1}} =
               Agents.submit(agent.id, "queued during compact")

      send(worker, {:release, gate})

      # Compaction finishes, re-journals the queued item, and immediately runs it.
      assert_receive {:ran, "queued during compact"}, 3_000

      assert_eventually(fn ->
        {:ok, snap} = Agents.snapshot(agent.id)
        snap.status == "idle" and snap.queue_count == 0
      end)
    end

    test "a failed idle compact still delivers a user turn submitted during summarization" do
      {:ok, agent} = Agents.create()
      on_exit(fn -> Agents.delete(agent.id) end)
      parent = self()

      Application.put_env(:brood_server, :default_inference, fn messages ->
        send(parent, {:received, List.last(messages).text})
        {:ok, %{text: "ack"}}
      end)

      Application.put_env(:brood_server, :compaction_inference, fn _ ->
        send(parent, {:summarizing, self()})

        receive do
          :fail -> {:error, "offline"}
        end
      end)

      assert {:ok, _} = Agents.submit(agent.id, "initial")
      assert_receive {:received, "initial"}, 3000
      assert_eventually(fn -> match?({:ok, %{status: "idle"}}, Agents.snapshot(agent.id)) end)
      assert {:ok, _} = Agents.compact(agent.id)
      assert_receive {:summarizing, pid}, 3000
      assert {:ok, _} = Agents.submit(agent.id, "follow-up")
      send(pid, :fail)
      assert_receive {:received, "follow-up"}, 3000

      assert_eventually(fn ->
        match?({:ok, %{status: "idle", queue_count: 0}}, Agents.snapshot(agent.id))
      end)
    end

    test "Brood.compact defers during a live tool turn and compacts in-place at settle" do
      {:ok, agent} = Agents.create()
      on_exit(fn -> Agents.delete(agent.id) end)
      parent = self()

      Application.put_env(:brood_server, :compaction_inference, fn _messages, focus ->
        send(parent, {:deferred_compact, focus})
        {:ok, "### Goal\nDeferred compact\n\n### Next action\nDone"}
      end)

      Application.put_env(:brood_server, :default_inference, fn _messages ->
        Process.put(:brood_agent_id, agent.id)
        assert {:ok, %{accepted: true, deferred: true}} = Brood.compact("keep db notes")
        {:ok, %{text: "wrapping up before compact", input_tokens: 1_000}}
      end)

      assert {:ok, _} = Agents.submit(agent.id, "run tool and compact")
      assert_receive {:deferred_compact, "keep db notes"}, 3_000

      assert_eventually(fn ->
        {:ok, snap} = Agents.snapshot(agent.id)
        snap.status == "idle" and Enum.any?(snap.messages, &(&1[:kind] == "summary"))
      end)
    end

    test "Codex resumes a deferred compact and a second tool boundary without a new submit" do
      id = "cli-compact-#{System.unique_integer([:positive])}"
      :ok = AgentMetadata.create(id)
      previous = Application.get_env(:brood_server, :codex_auth_probe)

      Application.put_env(:brood_server, :codex_auth_probe, fn _ ->
        {:ok, "Logged in using ChatGPT\n"}
      end)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:brood_server, :codex_auth_probe, previous),
          else: Application.delete_env(:brood_server, :codex_auth_probe)

        File.rm_rf(Path.dirname(ConversationStore.path(id)))
      end)

      # Deliberately lose the mandate in both model-generated summaries.
      parent = self()

      Application.put_env(:brood_server, :compaction_inference, fn _ ->
        send(parent, {:summarizing, self()})

        receive do
          :offline -> {:error, "offline"}
          :summarize -> {:ok, String.duplicate("partial ", 6_000)}
        end
      end)

      runs = :atomics.new(1, [])

      inference = fn messages, delta, tool, halt? ->
        n = :atomics.add_get(runs, 1, 1)
        owner = Process.get(:brood_conversation)
        send(parent, {:inferred, n, messages})

        if n <= 3 do
          if n == 1 do
            assert {:ok, %{status: "running"}} = Conversation.compact("stay on task", owner)
          else
            assert {:ok, %{deferred: true}} = Conversation.request_agent_compact(nil, owner)
          end

          Brood.Server.Codex.complete(
            messages,
            Conversation.repl(owner),
            delta,
            tool,
            fn -> [] end,
            codex_executable: "/fake/codex",
            brood_executable: "/fake/brood",
            halt?: halt?,
            run: fn _, consume ->
              chunk =
                [
                  %{
                    type: "item.completed",
                    item: %{type: "agent_message", text: "progress #{n}"}
                  },
                  %{
                    type: "item.completed",
                    item: %{
                      type: "mcp_tool_call",
                      id: "call-#{n}",
                      tool: "elixir_repl",
                      arguments: %{description: "checking step #{n}", code: "probe()"},
                      result: %{content: "raw evidence"}
                    }
                  },
                  %{type: "item.completed", item: %{type: "agent_message", text: "not final"}}
                ]
                |> Enum.map_join("", &(Jason.encode!(&1) <> "\n"))

              assert {:halt, _} = consume.(chunk)
              {:ok, 0}
            end
          )
        else
          {:ok, %{text: "finished"}}
        end
      end

      {:ok, pid} =
        Conversation.start_link(name: nil, agent_id: id, store: true, inference: inference)

      :ok = Conversation.subscribe(self(), pid)
      assert {:ok, _} = Conversation.submit("repair the rollout; do not publish", pid)
      assert_receive {:inferred, 1, _}, 3_000

      assert_receive {:summarizing, failed}, 3_000
      assert {:ok, _} = Conversation.steer("user", "also keep the old settings", 5, pid)
      send(failed, :offline)
      assert_receive {:inferred, 2, fallback}, 3_000
      assert List.last(fallback).text == "also keep the old settings"

      for n <- 3..4 do
        assert_receive {:summarizing, worker}, 3_000
        send(worker, :summarize)
        assert_receive {:inferred, ^n, resumed}, 3_000
        assert Enum.any?(resumed, &String.contains?(&1.text, "also keep the old settings"))
        summary = Enum.find(resumed, &(&1[:kind] == "summary"))
        assert summary.text =~ "repair the rollout; do not publish"
        assert summary.text =~ "checking step #{n - 1}"
        assert byte_size(summary.text) < 16_000
        refute summary.text =~ "raw evidence"
        refute summary.text =~ "not final"
        refute Enum.any?(resumed, &(&1.role == "tool"))
      end

      assert_receive {:conversation_event, %{event: "assistant.completed", message: final}}, 3_000
      assert final.text == "finished"
      assert Conversation.snapshot(pid).status == "idle"
      assert :atomics.get(runs, 1) == 4
      assert {:ok, active} = ConversationStore.load(id)
      display = ConversationStore.with_history(id, active)
      assert Enum.count(display, &(&1.role == "tool")) == 3
      assert Enum.count(display, &(&1[:kind] == "compaction")) == 2
    end

    test "mid-turn tool round crossing compact_ratio halts, compacts in-place, and resumes seamlessly" do
      agent_id = "mid-turn-compact-#{System.unique_integer([:positive])}"
      :ok = AgentMetadata.create(agent_id)
      meta = AgentMetadata.load(agent_id)
      :ok = AgentMetadata.update(agent_id, %{context_limit: 10_000})

      on_exit(fn ->
        AgentMetadata.put_context_limit(meta.provider, meta.model, nil)
        File.rm_rf(Path.dirname(ConversationStore.path(agent_id)))
      end)

      parent = self()
      calls = :counters.new(1, [:atomics])

      inference = fn messages, _on_delta, on_tool, halt? ->
        n = :counters.get(calls, 1) + 1
        :counters.put(calls, 1, n)
        send(parent, {:mid_turn_call, n, messages})

        if n == 1 do
          owner = Process.get(:brood_conversation)
          assert {:ok, _} = Conversation.steer("user", "only inspect the staging log", 5, owner)
          assert [_] = GenServer.call(owner, :drain_inbox)
          big_output = String.duplicate("x", 20_000)

          on_tool.(%{
            event: "tool.started",
            tool: "elixir_repl",
            call_id: "c1",
            code: "big_read()"
          })

          on_tool.(%{
            event: "tool.completed",
            tool: "elixir_repl",
            call_id: "c1",
            code: "big_read()",
            status: "success",
            output: big_output
          })

          assert halt?.() == true
          # Halted mid-turn with no final assistant reply yet.
          # A later sample below the threshold must not strand this handoff.
          {:ok, %{text: "", input_tokens: 100}}
        else
          {:ok, %{text: "finished after mid-turn compaction", input_tokens: 900}}
        end
      end

      Application.put_env(:brood_server, :compaction_inference, fn _messages, _focus ->
        send(parent, :mid_turn_compacted)
        {:ok, "### Goal\nFinish big read\n\n### Next action\nReport findings"}
      end)

      {:ok, pid} =
        Conversation.start_link(
          name: nil,
          agent_id: agent_id,
          inference: inference,
          store: false
        )

      assert {:ok, _} = Conversation.submit("inspect large log", pid)
      assert_receive {:mid_turn_call, 1, _}, 3_000
      assert_receive :mid_turn_compacted, 3_000
      assert_receive {:mid_turn_call, 2, resumed_messages}, 3_000

      assert Enum.any?(resumed_messages, fn msg ->
               msg[:kind] == "summary" and msg.text =~ "inspect large log" and
                 msg.text =~ "only inspect the staging log" and
                 not String.contains?(msg.text, "xxxxxxxxxx")
             end)

      assert_eventually(fn ->
        snap = Conversation.snapshot(pid)

        snap.status == "idle" and
          List.last(snap.messages).text == "finished after mid-turn compaction"
      end)
    end
  end

  describe "cache-preserving forked compaction" do
    setup do
      prev_anth = System.get_env("ANTHROPIC_API_KEY")
      prev_openai = System.get_env("OPENAI_API_KEY")
      System.put_env("ANTHROPIC_API_KEY", "test-anth-key")
      System.put_env("OPENAI_API_KEY", "test-openai-key")

      on_exit(fn ->
        case prev_anth do
          nil -> System.delete_env("ANTHROPIC_API_KEY")
          val -> System.put_env("ANTHROPIC_API_KEY", val)
        end

        case prev_openai do
          nil -> System.delete_env("OPENAI_API_KEY")
          val -> System.put_env("OPENAI_API_KEY", val)
        end
      end)

      :ok
    end

    test "single-pass compaction forks live system prompt, tools, cache pin, and wire prefix" do
      parent = self()
      {:ok, repl} = AgentRepl.start_link([])

      on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)

      prompt_opts = [
        role: "agent",
        agent_name: "cache-agent",
        channel: nil,
        soul: "# Lesson\nKeep prefixes stable.",
        skills: [],
        mcp: []
      ]

      expected_system =
        Brood.Server.Prompt.compose(
          prompt_opts ++
            [agent_id: "fork-agent-1", provider: "anthropic", model: "claude-sonnet-5"]
        )

      anth_fork_input = [
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "earlier question"}]},
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "earlier answer"}]}
      ]

      anth_transport = fn request ->
        send(parent, {:anth_fork_req, request})

        sse = anthropic_sse("### Goal\nPreserved")

        request[:into].({:data, sse}, {nil, nil})
        {:ok, %{status: 200}}
      end

      assert {:ok, "### Goal\nPreserved"} =
               Compaction.summarize(
                 [
                   %{role: "user", text: "earlier question"},
                   %{role: "assistant", text: "earlier answer"}
                 ],
                 %{
                   provider: "anthropic",
                   model: "claude-sonnet-5",
                   effort: "medium",
                   service_tier: nil,
                   fast_mode: false
                 },
                 [
                   context_limit: 200_000,
                   fork_input: anth_fork_input,
                   prompt_opts: prompt_opts,
                   request: anth_transport
                 ],
                 "fork-agent-1",
                 repl
               )

      assert_receive {:anth_fork_req, anth_req}

      assert anth_req[:json][:system] == [
               %{type: "text", text: expected_system, cache_control: %{type: "ephemeral"}}
             ]

      assert length(anth_req[:json][:tools]) == 1
      assert anth_req[:json][:tool_choice] == %{type: "none"}
      assert Enum.take(anth_req[:json][:messages], 2) == anth_fork_input

      # Same cache-prefix preservation on OpenAI Responses (keeps brood-<id>, not -compact).
      openai_fork_input = [
        %{type: "message", role: "user", content: [%{type: "input_text", text: "hi"}]},
        %{type: "message", role: "assistant", content: [%{type: "output_text", text: "hello"}]}
      ]

      openai_transport = fn request ->
        send(parent, {:openai_fork_req, request})

        sse = openai_sse("### Goal\nOpenAI preserved")

        request[:into].({:data, sse}, {nil, nil})
        {:ok, %{status: 200}}
      end

      assert {:ok, "### Goal\nOpenAI preserved"} =
               Compaction.summarize(
                 [%{role: "user", text: "hi"}, %{role: "assistant", text: "hello"}],
                 %{
                   provider: "openai",
                   model: "gpt-5.4",
                   effort: "medium",
                   service_tier: nil,
                   fast_mode: false
                 },
                 [
                   context_limit: 200_000,
                   fork_input: openai_fork_input,
                   prompt_opts: prompt_opts,
                   request: openai_transport
                 ],
                 "fork-agent-2",
                 repl
               )

      assert_receive {:openai_fork_req, oai_req}
      assert oai_req[:json][:prompt_cache_key] == "brood-fork-agent-2"
      assert length(oai_req[:json][:tools]) == 1
      assert oai_req[:json][:tool_choice] == "none"
      assert Enum.take(oai_req[:json][:input], 2) == openai_fork_input
    end

    test "falls back to standalone tool-free compaction if a provider rejects tool_choice none" do
      parent = self()
      {:ok, repl} = AgentRepl.start_link([])
      {:ok, calls} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)

      transport = fn request ->
        n = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})
        send(parent, {:fallback_req, n, request})

        if n == 1 do
          {:ok,
           %{status: 400, body: %{"error" => %{"message" => "tool_choice none unsupported"}}}}
        else
          sse = openai_sse("### Goal\nFallback worked")

          request[:into].({:data, sse}, {nil, nil})
          {:ok, %{status: 200}}
        end
      end

      assert {:ok, "### Goal\nFallback worked"} =
               Compaction.summarize(
                 [%{role: "user", text: "hi"}, %{role: "assistant", text: "hello"}],
                 %{
                   provider: "openai",
                   model: "gpt-5.4",
                   effort: "medium",
                   service_tier: nil,
                   fast_mode: false
                 },
                 [context_limit: 200_000, request: transport],
                 "fallback-agent",
                 repl
               )

      assert_receive {:fallback_req, 1, first}
      assert first[:json][:tool_choice] == "none"
      assert first[:json][:prompt_cache_key] == "brood-fallback-agent"

      assert_receive {:fallback_req, 2, second}
      assert second[:json][:tools] == []
      refute Map.has_key?(second[:json], :tool_choice)
      assert second[:json][:prompt_cache_key] == "brood-fallback-agent-compact"
      assert second[:json][:instructions] == Compaction.summarizer_instructions()
    end

    test "allow_fork?: false goes straight to standalone tool-free path (overflow recovery)" do
      parent = self()
      {:ok, repl} = AgentRepl.start_link([])
      on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)

      transport = fn request ->
        send(parent, {:no_fork_req, request})

        sse = openai_sse("### Goal\nRecovered")

        request[:into].({:data, sse}, {nil, nil})
        {:ok, %{status: 200}}
      end

      assert {:ok, "### Goal\nRecovered"} =
               Compaction.summarize(
                 [%{role: "user", text: "hi"}, %{role: "assistant", text: "hello"}],
                 %{
                   provider: "openai",
                   model: "gpt-5.4",
                   effort: "medium",
                   service_tier: nil,
                   fast_mode: false
                 },
                 [context_limit: 200_000, allow_fork?: false, request: transport],
                 "overflow-agent",
                 repl
               )

      assert_receive {:no_fork_req, req}
      assert req[:json][:tools] == []
      refute Map.has_key?(req[:json], :tool_choice)
      assert req[:json][:prompt_cache_key] == "brood-overflow-agent-compact"
    end
  end

  test "a summary cut by max_tokens keeps its committed head when the recovery continues it" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])
    {:ok, calls} = Agent.start_link(fn -> 0 end)
    on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)

    previous_key = System.get_env("ANTHROPIC_API_KEY")
    System.put_env("ANTHROPIC_API_KEY", "test-anth-key")

    on_exit(fn ->
      if previous_key,
        do: System.put_env("ANTHROPIC_API_KEY", previous_key),
        else: System.delete_env("ANTHROPIC_API_KEY")
    end)

    sse = fn text, stop_reason ->
      start = %{type: "content_block_start", index: 0, content_block: %{type: "text", text: ""}}
      delta = %{type: "content_block_delta", index: 0, delta: %{type: "text_delta", text: text}}

      done = %{
        type: "message_delta",
        usage: %{input_tokens: 50, output_tokens: 10},
        delta: %{stop_reason: stop_reason}
      }

      Enum.map_join([start, delta, done], "", fn event ->
        "event: #{event.type}\ndata: #{Jason.encode!(event)}\n\n"
      end)
    end

    transport = fn request ->
      n = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})
      send(parent, {:summary_req, n, request})

      body =
        if n == 1,
          do: sse.("### Goal\nShip the recovery ", "max_tokens"),
          else: sse.("and keep the head.", "end_turn")

      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    assert {:ok, "### Goal\nShip the recovery and keep the head."} =
             Compaction.summarize(
               [%{role: "user", text: "hi"}, %{role: "assistant", text: "hello"}],
               %{
                 provider: "anthropic",
                 model: "claude-sonnet-5",
                 effort: "medium",
                 service_tier: nil,
                 fast_mode: false
               },
               [context_limit: 200_000, allow_fork?: false, request: transport],
               "capped-summary-agent",
               repl
             )

    assert_receive {:summary_req, 1, _}
    assert_receive {:summary_req, 2, second}

    assert %{"role" => "assistant", "content" => [%{"type" => "text", "text" => head}]} =
             Enum.at(second[:json][:messages], -2)

    assert head == "### Goal\nShip the recovery "
  end

  defp anthropic_sse(text) do
    start =
      Jason.encode!(%{
        type: "content_block_start",
        index: 0,
        content_block: %{type: "text", text: ""}
      })

    delta =
      Jason.encode!(%{
        type: "content_block_delta",
        index: 0,
        delta: %{type: "text_delta", text: text}
      })

    done =
      Jason.encode!(%{
        type: "message_delta",
        usage: %{input_tokens: 50},
        delta: %{stop_reason: "end_turn"}
      })

    "event: content_block_start\ndata: #{start}\n\nevent: content_block_delta\ndata: #{delta}\n\nevent: message_delta\ndata: #{done}\n\n"
  end

  defp openai_sse(text) do
    delta = Jason.encode!(%{type: "response.output_text.delta", delta: text})

    completed =
      Jason.encode!(%{
        type: "response.completed",
        response: %{
          model: "gpt-5.4",
          usage: %{input_tokens: 40, output_tokens: 10},
          output: [%{type: "message", content: [%{type: "output_text", text: text}]}]
        }
      })

    "data: #{delta}\n\ndata: #{completed}\n\n"
  end

  test "summarize normalizes persistent effort to medium including inherited prompt_opts" do
    prev_key = System.get_env("OPENAI_API_KEY")
    System.put_env("OPENAI_API_KEY", "sk-test-compact")
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    on_exit(fn ->
      if prev_key,
        do: System.put_env("OPENAI_API_KEY", prev_key),
        else: System.delete_env("OPENAI_API_KEY")

      if Process.alive?(repl), do: GenServer.stop(repl)
    end)

    transport = fn request ->
      send(parent, {:compact_req, request[:json]})
      sse = openai_sse("### Goal\nNormalized")
      request[:into].({:data, sse}, {nil, nil})
      {:ok, %{status: 200}}
    end

    settings = %{
      provider: "openai",
      model: "gpt-5",
      effort: "persistent",
      service_tier: nil,
      fast_mode: false
    }

    assert {:ok, "### Goal\nNormalized"} =
             Compaction.summarize(
               [%{role: "user", text: "work"}, %{role: "assistant", text: "done"}],
               settings,
               [
                 request: transport,
                 prompt_opts: [effort: "persistent", role: "agent", agent_name: "p-agent"]
               ],
               "compact-persist-1",
               repl
             )

    assert_received {:compact_req, body}

    effort =
      get_in(body, ["reasoning", "effort"]) || get_in(body, [:reasoning, :effort]) ||
        body["reasoning_effort"] || body[:reasoning_effort]

    assert effort == "medium", "expected reasoning effort medium, got: #{inspect(body)}"
    # Caller's settings map is never mutated
    assert settings.effort == "persistent"
  end

  defp drain_chunk_calls(acc) do
    receive do
      {:chunk_call, _, _, _} = call -> drain_chunk_calls([call | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
