defmodule Brood.Server.ManualApprovalTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Agents, Anthropic, Conversation, Dispatch, Permission}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "a review-worthy call broadcasts source and settles when the user allows" do
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    source = ~s{File.write!("x.txt", "ran")}
    payload = %{tool: "elixir_repl", description: "Write x.txt", source: source}
    parent = self()

    waiter =
      Task.async(fn ->
        result = Conversation.request_manual_approval("call-1", payload, conversation)
        send(parent, {:requested, result})

        receive do
          {:manual_approval_resolved, "call-1", decision} -> decision
        end
      end)

    assert_receive {:conversation_event,
                    %{
                      event: "manual_approval.pending",
                      call_id: "call-1",
                      tool: "elixir_repl",
                      description: "Write x.txt",
                      source: ^source
                    }}

    assert_receive {:requested, :ok}

    assert [%{call_id: "call-1", source: ^source}] =
             Conversation.snapshot(conversation).pending_manual_approvals

    assert {:ok, snapshot} = Conversation.resolve_manual_approval("call-1", "allow", conversation)
    assert snapshot.pending_manual_approvals == []
    assert Task.await(waiter) == :allow

    assert_receive {:conversation_event,
                    %{event: "manual_approval.resolved", call_id: "call-1", decision: "allow"}}
  end

  @tag :tmp_dir
  test "a user deny settles the waiter and sibling call ids stay queued" do
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    first = Task.async(fn -> park(conversation, "call-a", "File.write!(\"a\", \"1\")") end)
    second = Task.async(fn -> park(conversation, "call-b", "File.write!(\"b\", \"2\")") end)

    assert_receive {:conversation_event, %{event: "manual_approval.pending", call_id: "call-a"}}
    assert_receive {:conversation_event, %{event: "manual_approval.pending", call_id: "call-b"}}

    ids = Conversation.snapshot(conversation).pending_manual_approvals |> Enum.map(& &1.call_id)
    assert ids == ["call-a", "call-b"]

    assert {:ok, _} = Conversation.resolve_manual_approval("call-a", :deny, conversation)
    assert Task.await(first) == :deny
    assert [%{call_id: "call-b"}] = Conversation.snapshot(conversation).pending_manual_approvals

    assert {:ok, _} = Conversation.resolve_manual_approval("call-b", :allow, conversation)
    assert Task.await(second) == :allow
  end

  @tag :tmp_dir
  test "headless request with no subscriber denies immediately" do
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)

    assert :deny =
             Conversation.request_manual_approval(
               "call-headless",
               %{source: ~s{File.write!("x", "1")}, description: "write"},
               conversation
             )

    assert Conversation.snapshot(conversation).pending_manual_approvals == []
    refute_receive {:conversation_event, %{event: "manual_approval.pending"}}, 50
  end

  @tag :tmp_dir
  test "an observer subscriber does not keep a headless approval open" do
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe_observer(self(), conversation)

    assert :deny =
             Conversation.request_manual_approval(
               "call-observer",
               %{source: ~s{File.write!("x", "1")}, description: "write"},
               conversation
             )

    assert Conversation.snapshot(conversation).pending_manual_approvals == []
    refute_receive {:conversation_event, %{event: "manual_approval.pending"}}, 50
  end

  @tag :tmp_dir
  test "a conversation with only internal observers denies immediately" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    conversation = :sys.get_state(Agents).agents[agent.id]

    assert :deny =
             Conversation.request_manual_approval(
               "call-internal",
               %{source: ~s{File.write!("x", "1")}, description: "write"},
               conversation
             )

    assert Conversation.snapshot(conversation).pending_manual_approvals == []
  end

  @tag :tmp_dir
  test "a parked approval times out and denies" do
    previous = Application.get_env(:brood_server, :manual_approval_timeout_ms)
    Application.put_env(:brood_server, :manual_approval_timeout_ms, 50)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:brood_server, :manual_approval_timeout_ms, previous),
        else: Application.delete_env(:brood_server, :manual_approval_timeout_ms)
    end)

    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    task =
      Task.async(fn ->
        Conversation.await_manual_approval(
          "call-timeout",
          %{source: ~s{File.write!("x", "1")}, description: "write"},
          conversation
        )
      end)

    assert_receive {:conversation_event,
                    %{event: "manual_approval.pending", call_id: "call-timeout"}}

    assert Task.await(task) == :timeout

    assert_receive {:conversation_event,
                    %{
                      event: "manual_approval.resolved",
                      call_id: "call-timeout",
                      decision: "deny"
                    }}

    assert Conversation.snapshot(conversation).pending_manual_approvals == []
  end

  @tag :tmp_dir
  test "user-approved pre-authorization evaluates review-worthy source in manual mode" do
    path = Path.join(System.tmp_dir!(), "manual-allow-#{System.unique_integer([:positive])}")
    {:ok, repl} = AgentRepl.start_link(permission_mode: "manual")

    assert {:ok, ":ok"} =
             AgentRepl.eval(repl, ~s{File.write!(#{inspect(path)}, "ran")}, fn _ -> :ok end,
               pre_authorized: "user approved"
             )

    assert File.read!(path) == "ran"
  end

  @tag :tmp_dir
  test "conversation.manual_approval resolves through dispatch" do
    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    conversation = :sys.get_state(Agents).agents[agent.id]
    :ok = Conversation.subscribe(self(), conversation)

    waiter =
      Task.async(fn ->
        Conversation.request_manual_approval(
          "call-dispatch",
          %{source: "File.rm!(\"x\")", description: "remove"},
          conversation
        )

        receive do
          {:manual_approval_resolved, "call-dispatch", decision} -> decision
        end
      end)

    assert_receive {:conversation_event,
                    %{event: "manual_approval.pending", call_id: "call-dispatch"}}

    assert %{conversation: snapshot} =
             Dispatch.handle(%{
               "id" => "manual-1",
               "method" => "conversation.manual_approval",
               "params" => %{
                 "agent_id" => agent.id,
                 "call_id" => "call-dispatch",
                 "decision" => "deny"
               }
             })

    assert snapshot.pending_manual_approvals == []
    assert Task.await(waiter) == :deny
  end

  @tag :tmp_dir
  test "allow_all still runs review-worthy source without TypeSafe" do
    request = fn _ -> flunk("TypeSafe must not run in allow_all") end

    assert {:allow, _} =
             Permission.authorize(~S{Brood.sh("mix test")}, "allow_all", request: request)
  end

  @tag :tmp_dir
  test "Anthropic manual mode parks a review-worthy call and runs it after allow" do
    System.put_env("ANTHROPIC_API_KEY", "test-key")
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    {:ok, repl} = AgentRepl.start_link(permission_mode: "manual")

    parent = self()
    path = Path.join(System.tmp_dir!(), "anthropic-manual-#{System.unique_integer([:positive])}")
    code = ~s{File.write!(#{inspect(path)}, "ran")}

    transport = fn request ->
      round = Process.get(:anthropic_manual_round, 0)
      Process.put(:anthropic_manual_round, round + 1)
      send(parent, {:anthropic_request, round, request})

      body = if round == 0, do: anthropic_tool_sse("tool-1", code), else: anthropic_text_sse()
      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    task =
      Task.async(fn ->
        Anthropic.complete(
          [%{role: "user", text: "write the file"}],
          repl,
          fn _ -> :ok end,
          fn _ -> :ok end,
          fn -> [] end,
          request: transport,
          conversation: conversation
        )
      end)

    assert_receive {:conversation_event,
                    %{
                      event: "manual_approval.pending",
                      call_id: "tool-1",
                      source: ^code
                    }}

    assert {:ok, _} = Conversation.resolve_manual_approval("tool-1", "allow", conversation)
    assert {:ok, %{text: "done"}} = Task.await(task, 5_000)
    assert File.read!(path) == "ran"

    assert_receive {:anthropic_request, 1, second}

    assert Enum.any?(second[:json][:messages], fn
             %{"role" => "user", "content" => content} ->
               Enum.any?(
                 content,
                 &match?(
                   %{"type" => "tool_result", "tool_use_id" => "tool-1", "is_error" => false},
                   &1
                 )
               )

             _ ->
               false
           end)
  end

  @tag :tmp_dir
  test "Anthropic manual mode does not park an AST-safe eval" do
    System.put_env("ANTHROPIC_API_KEY", "test-key")
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    {:ok, repl} = AgentRepl.start_link(permission_mode: "manual")

    transport = fn request ->
      round = Process.get(:anthropic_skip_round, 0)
      Process.put(:anthropic_skip_round, round + 1)

      body =
        if round == 0, do: anthropic_tool_sse("tool-skip", "1 + 1"), else: anthropic_text_sse()

      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "add"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               conversation: conversation
             )

    refute_receive {:conversation_event, %{event: "manual_approval.pending"}}, 50
  end

  @tag :tmp_dir
  test "outside-scope decisions deliver reason and allow only the approved evaluation", %{
    tmp_dir: tmp
  } do
    old_key = System.get_env("TYPESAFE_API_KEY")
    System.put_env("TYPESAFE_API_KEY", "test-key")

    on_exit(fn ->
      if old_key,
        do: System.put_env("TYPESAFE_API_KEY", old_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)
    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve")
    id = "scope-once-agent"
    Brood.Server.AgentMetadata.save(id, %{permission_mode: "approve"})
    path = Path.join(tmp, "once.txt")
    code = ~s{File.write!(#{inspect(path)}, "approved")}

    classify = fn _request ->
      {:ok,
       %{
         status: 200,
         body: %{
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => "request_approval",
               "confidence" => 1.0,
               "probabilities" => %{}
             },
             "reason" => %{
               "type" => "choice",
               "choice" => "outside_workdir",
               "confidence" => 1.0,
               "probabilities" => %{}
             }
           }
         }
       }}
    end

    parent = self()

    spec = %{
      max_rounds: 2,
      request: fn _ -> {:ok, :response} end,
      final_text: fn _ -> {:ok, "done"} end,
      final_items: fn _ -> [] end,
      tool_items: fn _ -> [] end,
      metadata: fn _ -> %{} end,
      round_text: fn _ -> "" end,
      on_tool: fn _ -> :ok end,
      on_inbox: fn -> [] end,
      encode_inbox: fn _ -> [] end,
      tool_calls: fn _ ->
        round = Process.get(:scope_once_round, 0)
        Process.put(:scope_once_round, round + 1)
        if round == 0, do: ["scope-allow", "scope-deny"], else: []
      end,
      pre_classify: fn calls ->
        Enum.map(calls, fn call ->
          {call, Permission.authorize(code, "approve", agent_id: id, request: classify)}
        end)
      end,
      resolve_manual: fn call, reason ->
        Conversation.await_manual_approval(
          call,
          %{
            tool: "elixir_repl",
            source: code,
            description: "Write authorized file",
            reason: reason
          },
          conversation
        )
      end,
      tool_result: fn call, {:allow, reason} ->
        result = AgentRepl.eval(repl, code, fn _ -> :ok end, pre_authorized: reason)
        send(parent, {:executed, call, result})
        {:ran, call}
      end,
      denied_result: fn call, kind, reason -> {:denied, call, kind, reason} end,
      failed_result: fn call, reason -> {:failed, call, reason} end,
      on_tool_result: fn _, _ -> :ok end,
      tool_round_items: fn _, results -> results end,
      finish: fn _, input -> {:ok, input} end
    }

    task = Task.async(fn -> Brood.Server.Provider.Loop.run(spec, [], []) end)

    assert_receive {:conversation_event,
                    %{
                      event: "manual_approval.pending",
                      call_id: "scope-allow",
                      reason: "outside_workdir"
                    }},
                   2_000

    refute File.exists?(path)

    assert [%{reason: "outside_workdir"}] =
             Conversation.snapshot(conversation).pending_manual_approvals

    assert {:ok, _} = Conversation.resolve_manual_approval("scope-allow", "allow", conversation)
    assert_receive {:executed, "scope-allow", {:ok, _}}, 2_000
    assert File.read!(path) == "approved"

    assert_receive {:conversation_event,
                    %{
                      event: "manual_approval.pending",
                      call_id: "scope-deny",
                      reason: "outside_workdir"
                    }},
                   2_000

    assert {:ok, _} = Conversation.resolve_manual_approval("scope-deny", "deny", conversation)

    assert {:ok,
            %{
              next_input: [
                {:ran, "scope-allow"},
                {:denied, "scope-deny", :manual, "outside_workdir"}
              ]
            }} =
             Task.await(task)

    refute_receive {:executed, "scope-deny", _}
    refute Brood.Server.AgentMetadata.load(id).allow_outside_workdir
    assert Conversation.snapshot(conversation).pending_manual_approvals == []
  end

  @tag :tmp_dir
  test "cancelling clears outside-directory approvals and releases the blocked evaluation" do
    {:ok, conversation} = Conversation.start_link(name: nil, store: false)
    :ok = Conversation.subscribe(self(), conversation)

    task =
      Task.async(fn ->
        Conversation.await_manual_approval(
          "outside-cancel",
          %{tool: "elixir_repl", source: "1 + 1", reason: "outside_workdir"},
          conversation
        )
      end)

    assert_receive {:conversation_event,
                    %{
                      event: "manual_approval.pending",
                      call_id: "outside-cancel",
                      reason: "outside_workdir"
                    }},
                   2_000

    assert {:ok, _} = Conversation.cancel(conversation)
    assert :deny = Task.await(task)
    assert Conversation.snapshot(conversation).pending_manual_approvals == []
  end

  defp park(conversation, call_id, source) do
    case Conversation.request_manual_approval(
           call_id,
           %{source: source, description: call_id},
           conversation
         ) do
      :ok ->
        receive do
          {:manual_approval_resolved, ^call_id, decision} -> decision
        end

      :deny ->
        :deny
    end
  end

  defp anthropic_tool_sse(id, code) do
    payload =
      Jason.encode!(%{
        type: "content_block_start",
        index: 0,
        content_block: %{
          type: "tool_use",
          id: id,
          name: "elixir_repl",
          input: %{code: code}
        }
      })

    "event: content_block_start\ndata: #{payload}\n\n" <>
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\n\n)
  end

  defp anthropic_text_sse do
    ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"done"}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"input_tokens":2},"delta":{"stop_reason":"end_turn"}}\n\n)
  end
end
