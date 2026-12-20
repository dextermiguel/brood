defmodule Brood.Server.AnthropicTest do
  use ExUnit.Case, async: false
  alias Brood.Server.{AgentRepl, Anthropic, PermissionContext, Prompt}
  alias Brood.Server.Provider.Router

  setup do
    old_key = System.get_env("ANTHROPIC_API_KEY")
    old_state = System.get_env("BROOD_STATE_DIR")
    old_typesafe = System.get_env("TYPESAFE_API_KEY")
    state = Path.join(System.tmp_dir!(), "anthropic-#{System.unique_integer([:positive])}")
    System.put_env("ANTHROPIC_API_KEY", "test-key")
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    on_exit(fn ->
      if old_typesafe,
        do: System.put_env("TYPESAFE_API_KEY", old_typesafe),
        else: System.delete_env("TYPESAFE_API_KEY")

      if old_key,
        do: System.put_env("ANTHROPIC_API_KEY", old_key),
        else: System.delete_env("ANTHROPIC_API_KEY")

      if old_state,
        do: System.put_env("BROOD_STATE_DIR", old_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state)
    end)

    :ok
  end

  test "router dispatches an Anthropic selection through the direct Messages API" do
    parent = self()

    transport = fn request ->
      send(parent, {:direct_anthropic_request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Router.complete(
               "anthropic",
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "claude-sonnet-5",
               instructions: "policy"
             )

    assert_receive {:direct_anthropic_request, request}
    assert request[:url] == "https://api.anthropic.com/v1/messages"
    assert request[:json][:model] == "claude-sonnet-5"
    assert {"x-api-key", "test-key"} in request[:headers]
  end

  test "enables the thinking mode each Anthropic model family supports" do
    parent = self()

    transport = fn request ->
      send(parent, {:reasoning_request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    cases = [
      {"claude-sonnet-5", 16_384, "xhigh", %{type: "adaptive", display: "summarized"},
       %{effort: "xhigh"}, false},
      {"claude-opus-4-8-20260801", 16_384, "low", %{type: "adaptive", display: "summarized"},
       %{effort: "low"}, false},
      {"claude-sonnet-6", 16_384, "medium", %{type: "adaptive", display: "summarized"},
       %{effort: "medium"}, false},
      {"claude-sonnet-4-5-20250929", 4_096, "high", %{type: "enabled", budget_tokens: 4_095}, nil,
       true},
      {"claude-haiku-4-5-20251001", 4_096, "medium", %{type: "enabled", budget_tokens: 4_095},
       nil, false}
    ]

    for {model, max_tokens, effort, thinking, output_config, interleaved?} <- cases do
      assert {:ok, %{text: "done"}} =
               Anthropic.complete(
                 [%{role: "user", text: "reason carefully"}],
                 repl,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 request: transport,
                 model: model,
                 max_tokens: max_tokens,
                 effort: effort
               )

      assert_receive {:reasoning_request, request}
      assert request[:json][:thinking] == thinking

      if output_config do
        assert request[:json][:output_config] == output_config
      else
        refute Map.has_key?(request[:json], :output_config)
      end

      assert {"anthropic-beta", "interleaved-thinking-2025-05-14"} in request[:headers] ==
               interleaved?
    end
  end

  # The permission classifier's fallback runs the conversation's own model with
  # no tools at all: the verdict must never be able to execute anything, and
  # Anthropic rejects a tool_choice that has no tools to choose from.
  test "a tool-free request carries no tools and no tool_choice" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "classify this"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "policy",
               tools: [],
               pool_tag: :classifier
             )

    assert_receive {:request, request}
    assert request[:finch] == [pool_tag: :classifier]
    assert request[:json][:tools] == []
    refute Map.has_key?(request[:json], :tool_choice)
    assert request[:json][:system] == "policy"
    GenServer.stop(repl)
  end

  test "streams native Messages tool use and sends a paired tool result" do
    parent = self()

    transport = fn request ->
      round = Process.get(:anthropic_round, 0)
      Process.put(:anthropic_round, round + 1)
      send(parent, {:request, request})
      request[:into].({:data, if(round == 0, do: tool_sse(), else: text_sse())}, {nil, nil})
      {:ok, %{status: 200}}
    end

    context =
      PermissionContext.snapshot("anthropic-context", [%{role: "user", text: "Calculate."}])

    request = fn req ->
      send(parent, {:authorization_context, req[:json][:state].conversation})

      {:ok,
       %{
         status: 200,
         body: %{
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => "approve",
               "confidence" => 0.9,
               "probabilities" => %{"approve" => 0.9}
             },
             "reason" => %{
               "type" => "choice",
               "choice" => "unrelated",
               "confidence" => 0.9,
               "probabilities" => %{"unrelated" => 0.9}
             }
           }
         }
       }}
    end

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "anthropic-context",
        permission_mode: "approve",
        request: request
      )

    assert {:ok, %{text: "done", input_tokens: 2, context_items: items}} =
             Anthropic.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               &send(parent, {:delta, &1}),
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport,
               role: "subagent",
               soul: "# Template\nAnthropic template",
               authorization_context: context
             )

    assert_receive {:authorization_context, [%{"role" => "user", "text" => "Calculate."}]}
    assert_receive {:request, first}
    assert first[:url] == "https://api.anthropic.com/v1/messages"
    assert {"x-api-key", "test-key"} in first[:headers]

    assert first[:json][:system] ==
             Prompt.compose(role: "subagent", soul: "# Template\nAnthropic template")

    assert first[:json][:stream]
    [tool] = first[:json][:tools]
    assert "description" in tool.input_schema.required
    # Declaration order is part of the contract: description precedes code so
    # models stream the friendly progress phrase before the source.
    assert Keyword.keys(tool.input_schema.properties.values) == [:description, :code]

    assert tool.input_schema.properties[:description].type == "string"

    # One tool, one execution semantics: calls run sequentially against the
    # live REPL, so the wire request opts out of parallel tool use.
    assert first[:json][:tool_choice] == %{type: "auto", disable_parallel_tool_use: true}
    assert_receive {:request, second}

    assert [
             %{
               "role" => "user",
               "content" => [
                 %{"type" => "tool_result", "tool_use_id" => "tool-1", "content" => ":ok"}
               ]
             }
             | _
           ] = Enum.reverse(second[:json][:messages])

    assert_receive {:tool,
                    %{
                      event: "tool.started",
                      call_id: "tool-1",
                      code: ~S|File.write!("/tmp/anthropic-perm", "x")|,
                      description: "Updating project files"
                    }}

    assert_receive {:delta, "done"}
    assert Enum.any?(items, &(&1["role"] == "user"))
  end

  test "surfaces a streamed Anthropic error body instead of an empty 400" do
    transport = fn request ->
      request[:into].(
        {:data,
         ~S'{"type":"error","error":{"type":"invalid_request_error","message":"tool_use ids were found without tool_result blocks"},"request_id":"req_123"}'},
        {nil, nil}
      )

      # This mirrors Req when :into consumed the wire body.
      {:ok, %{status: 400, body: ""}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "HTTP 400"
    assert error =~ "tool_use ids were found without tool_result blocks"
    assert error =~ "req_123"
    refute error =~ "brood login"
  end

  test "an Anthropic HTTP 403 names Anthropic and the login remediation" do
    transport = fn _request ->
      {:ok, %{status: 403, body: "permission denied"}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "Anthropic"
    assert error =~ "ANTHROPIC_API_KEY"
    assert error =~ "(permission denied)"
    assert length(String.split(error, "brood login anthropic")) == 2
  end

  test "hydrates streamed tool JSON before evaluating elixir_repl" do
    parent = self()

    transport = fn request ->
      round = Process.get(:anthropic_hydration_round, 0)
      Process.put(:anthropic_hydration_round, round + 1)
      send(parent, {:hydration_request, request})

      request[:into].(
        {:data, if(round == 0, do: streamed_tool_sse(), else: text_sse())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:hydration_request, _first}
    assert_receive {:hydration_request, second}

    refute inspect(second[:json][:messages]) =~ "input_json"

    assert Enum.any?(second[:json][:messages], fn
             %{"role" => "assistant", "content" => content} ->
               Enum.any?(
                 content,
                 &match?(
                   %{
                     "type" => "tool_use",
                     "id" => "tool-stream",
                     "input" => %{"code" => "1 + 1"}
                   },
                   &1
                 )
               )

             _ ->
               false
           end)
  end

  test "drops orphaned tool uses and late results from persisted provider calls" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, _} =
             Anthropic.complete(
               [
                 %{role: "user", text: "before"},
                 %{
                   type: "function_call",
                   call_id: "orphan",
                   name: "elixir_repl",
                   arguments: ~S'{"code":"bad"}'
                 },
                 %{role: "user", text: "after"},
                 %{
                   type: "function_call",
                   call_id: "paired",
                   name: "elixir_repl",
                   arguments: ~S'{"code":"1 + 1"}'
                 },
                 %{type: "function_call_output", call_id: "paired", output: "2"},
                 %{role: "user", text: "later"},
                 %{type: "function_call_output", call_id: "paired", output: "late"}
               ],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, request}
    encoded = inspect(request[:json][:messages])
    refute encoded =~ "orphan"

    refute Enum.any?(request[:json][:messages], fn message ->
             Enum.any?(
               message["content"],
               &match?(%{"type" => "tool_result", "content" => "late"}, &1)
             )
           end)

    assert encoded =~ "paired"
  end

  test "replays signed streamed thinking blocks across a tool turn" do
    parent = self()

    transport = fn request ->
      round = Process.get(:anthropic_thinking_round, 0)
      Process.put(:anthropic_thinking_round, round + 1)
      send(parent, {:thinking_request, request})

      request[:into].(
        {:data, if(round == 0, do: thinking_tool_sse(), else: text_sse())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:thinking_request, _}
    assert_receive {:thinking_request, second}

    assert Enum.any?(second[:json][:messages], fn
             %{"role" => "assistant", "content" => content} ->
               Enum.any?(
                 content,
                 &match?(
                   %{"type" => "thinking", "thinking" => "reason", "signature" => "signed"},
                   &1
                 )
               )

             _ ->
               false
           end)
  end

  test "drops incomplete persisted thinking blocks before sending Anthropic" do
    parent = self()

    transport = fn request ->
      send(parent, {:thinking_request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, _} =
             Anthropic.complete(
               [
                 %{
                   "role" => "assistant",
                   "content" => [
                     %{"type" => "thinking", "thinking" => "unsigned"},
                     %{"type" => "text", "text" => "prior"}
                   ]
                 },
                 %{role: "user", text: "continue"}
               ],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:thinking_request, request}
    refute inspect(request[:json][:messages]) =~ "unsigned"
    assert inspect(request[:json][:messages]) =~ "prior"
  end

  test "drops persisted orphan tool results while preserving alternating messages" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, _} =
             Anthropic.complete(
               [
                 %{role: "tool", call_id: "missing", output: "bad"},
                 %{role: "user", text: "hello"},
                 %{role: "assistant", text: "prior"},
                 %{role: "user", text: "again"}
               ],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, request}
    messages = request[:json][:messages]
    refute inspect(messages) =~ "missing"

    assert Enum.chunk_every(Enum.map(messages, & &1["role"]), 2, 1, :discard)
           |> Enum.all?(fn [a, b] -> a != b end)
  end

  test "a refused round surfaces the refusal instead of being retried as empty" do
    parent = self()

    transport = fn request ->
      send(parent, :refusal_request)
      request[:into].({:data, refusal_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "refused"
    assert error =~ "refusal"

    # A deterministic safeguard is re-tripped by an identical payload, so the
    # round must not be re-requested.
    assert_receive :refusal_request
    refute_receive :refusal_request
  end

  test "an output-limit round reports the limit after exhausting its single guided recovery" do
    {:ok, requests} = Agent.start_link(fn -> 0 end)

    transport = fn request ->
      Agent.update(requests, &(&1 + 1))
      request[:into].({:data, stopped_sse("max_tokens")}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert Agent.get(requests, & &1) == 2
    assert error =~ "token limit"
    assert error =~ "max_tokens"
    GenServer.stop(repl)
  end

  test "Anthropic recovers from partial-prose and truncated-tool max_tokens without running incomplete tools" do
    parent = self()

    transport = fn request ->
      round = Process.get(:anth_partial_cap_round, 0)
      Process.put(:anth_partial_cap_round, round + 1)
      send(parent, {:anth_req, round, request[:json]})

      payload =
        if round == 0 do
          ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":15}}}\n\n) <>
            ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n) <>
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Partial draft."}}\n\n) <>
            ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"trunc-1","name":"elixir_repl","input":{}}}\n\n) <>
            ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"code\":\"1 +"}}\n\n) <>
            ~s(event: message_delta\ndata: {"type":"message_delta","usage":{"output_tokens":80},"delta":{"stop_reason":"max_tokens"}}\n\n)
        else
          text_sse()
        end

      request[:into].({:data, payload}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{
              text: "Partial draft.done",
              committed_prefix: "Partial draft.",
              next_input: next_input
            }} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    refute_receive {:tool, %{event: "tool.started"}}, 0
    assert_receive {:tool, %{event: "message.completed", text: "Partial draft."}}
    assert_receive {:anth_req, 1, second_body}

    # Wire recovery request includes canonical assistant text and one-request user steering,
    # without replaying the truncated tool_use block.
    assert [
             %{"role" => "user"},
             %{
               "role" => "assistant",
               "content" => [%{"type" => "text", "text" => "Partial draft."}]
             },
             %{"role" => "user", "content" => [%{"type" => "text", "text" => steering}]}
           ] = second_body[:messages]

    assert is_binary(steering) and steering != ""
    assert Enum.map(next_input, & &1["role"]) == ["user", "assistant", "assistant"]
    GenServer.stop(repl)
  end

  test "a partial-prose cap followed by a thinking tool round keeps thinking first on the wire" do
    parent = self()

    capped =
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":15}}}\n\n) <>
        ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n) <>
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan"}}\n\n) <>
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"plan-sig"}}\n\n) <>
        ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n) <>
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Partial draft."}}\n\n) <>
        ~s(event: message_delta\ndata: {"type":"message_delta","usage":{"output_tokens":80},"delta":{"stop_reason":"max_tokens"}}\n\n)

    transport = fn request ->
      round = Process.get(:anth_cap_thinking_round, 0)
      Process.put(:anth_cap_thinking_round, round + 1)
      send(parent, {:anth_req, round, request[:json]})

      body =
        case round do
          0 -> capped
          1 -> thinking_tool_sse()
          _ -> text_sse()
        end

      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "claude-sonnet-4-5"
             )

    assert_receive {:anth_req, 0, first}
    assert %{type: "enabled"} = first[:thinking]
    assert_receive {:anth_req, 2, third}

    # Steering is gone once the tool round made progress, so the committed
    # prose and the thinking + tool_use round share one assistant turn whose
    # signed thinking block still leads it.
    assert [
             %{"role" => "user"},
             %{"role" => "assistant", "content" => assistant_blocks},
             %{"role" => "user", "content" => [%{"type" => "tool_result"} | _]}
           ] = third[:messages]

    assert [
             %{"type" => "thinking", "thinking" => "reason", "signature" => "signed"},
             %{"type" => "text", "text" => "Partial draft."},
             %{"type" => "tool_use", "id" => "thought-tool"}
           ] = assistant_blocks

    GenServer.stop(repl)
  end

  test "an empty round with no terminating signal is still retried and can recover" do
    parent = self()

    transport = fn request ->
      round = Process.get(:anthropic_empty_round, 0)
      Process.put(:anthropic_empty_round, round + 1)
      send(parent, {:empty_round_request, round})

      request[:into].(
        {:data, if(round == 0, do: silent_sse(), else: text_sse())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:empty_round_request, 0}
    assert_receive {:empty_round_request, 1}
  end

  test "replays canonical tool records as native tool_use and tool_result pairs" do
    parent = self()

    transport = fn request ->
      send(parent, {:replayed_anthropic_request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    history = [
      %{role: "user", text: "what is 2+2?"},
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "c1",
        code: "2 + 2",
        description: "add numbers",
        status: "success",
        output: "4"
      }
    ]

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               history,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "claude-sonnet-5"
             )

    assert_receive {:replayed_anthropic_request, request}
    messages = request[:json][:messages]

    assert [user_msg, assistant_msg, tool_res_msg] = messages
    assert user_msg["role"] == "user"
    assert [%{"type" => "text", "text" => "what is 2+2?"}] = user_msg["content"]

    assert assistant_msg["role"] == "assistant"

    assert [%{"type" => "tool_use", "id" => "c1", "name" => "elixir_repl", "input" => input}] =
             assistant_msg["content"]

    assert input["code"] == "2 + 2"

    assert tool_res_msg["role"] == "user"

    assert [%{"type" => "tool_result", "tool_use_id" => "c1", "content" => "4"}] =
             tool_res_msg["content"]
  end

  test "metadata reports total input tokens including cache while telemetry stays split" do
    test_pid = self()
    handler_id = "anthropic-telemetry-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:brood, :provider, :turn],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:telemetry_turn, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    sse =
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1000,"cache_read_input_tokens":20000,"cache_creation_input_tokens":2000}}}\n\n) <>
        ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n) <>
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}\n\n) <>
        ~s(event: message_delta\ndata: {"type":"message_delta","usage":{"output_tokens":50},"delta":{"stop_reason":"end_turn"}}\n\n)

    transport = fn request ->
      request[:into].({:data, sse}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{text: "ok", input_tokens: 23_000, cached_input_tokens: 22_000, output_tokens: 50}} =
             Anthropic.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:telemetry_turn,
                    %{
                      input_tokens: 1_000,
                      cache_read_tokens: 20_000,
                      cache_creation_tokens: 2_000,
                      output_tokens: 50
                    }, %{provider: "anthropic"}}
  end

  test "replaying multimodal function_call_output converts input_image data URLs to Anthropic base64 image blocks" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])
    b64 = Base.encode64(<<0x89, "PNG\r\n", 0x1A, "\n", 1, 2, 3, 4>>)
    data_url = "data:image/png;base64,#{b64}"

    transcript = [
      %{role: "user", text: "inspect screenshot"},
      %{
        type: "function_call",
        call_id: "call_see_1",
        name: "elixir_repl",
        arguments: Jason.encode!(%{code: ~s[Brood.see("a.png")]})
      },
      %{
        type: "function_call_output",
        call_id: "call_see_1",
        output: [
          %{type: "input_text", text: "{:ok, %{bytes: 12}}"},
          %{type: "input_image", image_url: data_url}
        ]
      }
    ]

    assert {:ok, _} =
             Anthropic.complete(
               transcript,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, req}
    messages = req[:json][:messages]

    assert Enum.any?(messages, fn
             %{
               "role" => "user",
               "content" => [
                 %{
                   "type" => "tool_result",
                   "tool_use_id" => "call_see_1",
                   "content" => [
                     %{"type" => "text", "text" => "{:ok, %{bytes: 12}}"},
                     %{
                       "type" => "image",
                       "source" => %{
                         "type" => "base64",
                         "media_type" => "image/png",
                         "data" => ^b64
                       }
                     }
                   ]
                 }
               ]
             } ->
               true

             _ ->
               false
           end)

    GenServer.stop(repl)
  end

  defp refusal_sse, do: stopped_sse("refusal")

  defp stopped_sse(stop_reason),
    do:
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"output_tokens":0},"delta":{"stop_reason":"#{stop_reason}"}}\n\n)

  defp silent_sse,
    do:
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"output_tokens":0}}\n\n)

  defp tool_sse do
    code = ~S[File.write!("/tmp/anthropic-perm", "x")]

    payload =
      Jason.encode!(%{
        type: "content_block_start",
        index: 0,
        content_block: %{
          type: "tool_use",
          id: "tool-1",
          name: "elixir_repl",
          input: %{code: code}
        }
      })

    "event: content_block_start\ndata: #{payload}\n\n" <>
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\n\n)
  end

  defp streamed_tool_sse,
    do:
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tool-stream","name":"elixir_repl","input":{}}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"co"}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"de\\":\\"1 + 1\\"}"}}\n\n)

  defp thinking_tool_sse,
    do:
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"reason"}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"signed"}}\n\nevent: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"thought-tool","name":"elixir_repl","input":{"code":"1 + 1"}}}\n\n)

  test "enables ephemeral cache_control on system and rolling conversation tail for agent turns" do
    parent = self()

    transport = fn request ->
      round = Process.get(:anth_cache_round, 0)
      Process.put(:anth_cache_round, round + 1)
      send(parent, {:anth_cache_req, round, request})

      body = if round == 0, do: thinking_tool_sse(), else: text_sse()
      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done", next_input: next_input}} =
             Anthropic.complete(
               [%{role: "user", text: "first prompt"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               agent_id: "anth-cache-agent",
               instructions: "stable system prompt"
             )

    assert_receive {:anth_cache_req, 0, first}
    assert_receive {:anth_cache_req, 1, second}

    assert first[:json][:system] == [
             %{
               type: "text",
               text: "stable system prompt",
               cache_control: %{type: "ephemeral"}
             }
           ]

    assert [
             %{
               "role" => "user",
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "first prompt",
                   "cache_control" => %{"type" => "ephemeral"}
                 }
               ]
             }
           ] = first[:json][:messages]

    assert second[:json][:system] == first[:json][:system]

    # Round 2 advances the breakpoint to the trailing tool_result and strips it
    # from the earlier user message so we never accumulate stale breakpoints.
    [user_1, asst_1, user_2] = second[:json][:messages]
    refute Enum.any?(user_1["content"], &Map.has_key?(&1, "cache_control"))
    refute Enum.any?(asst_1["content"], &Map.has_key?(&1, "cache_control"))

    assert [
             %{
               "type" => "tool_result",
               "tool_use_id" => "thought-tool",
               "cache_control" => %{"type" => "ephemeral"}
             }
           ] = user_2["content"]

    # Stored next_input stays clean (no outbound cache_control persisted into state.input).
    refute inspect(next_input) =~ "cache_control"
    GenServer.stop(repl)
  end

  test "tool_choice: :none keeps live tools for prefix caching while forbidding tool execution" do
    parent = self()

    transport = fn request ->
      send(parent, {:anth_none_req, request})
      request[:into].({:data, text_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Anthropic.complete(
               [%{role: "user", text: "summarize"}],
               repl,
               fn _ -> :ok end,
               fn event -> send(parent, {:unexpected_tool, event}) end,
               fn -> [] end,
               request: transport,
               agent_id: "anth-none-agent",
               instructions: "stable system",
               tool_choice: :none
             )

    assert_receive {:anth_none_req, request}
    assert length(request[:json][:tools]) == 1
    assert request[:json][:tool_choice] == %{type: "none"}
    refute_receive {:unexpected_tool, %{event: "tool.started"}}
    GenServer.stop(repl)
  end

  defp text_sse,
    do:
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\nevent: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"done"}}\n\nevent: message_delta\ndata: {"type":"message_delta","usage":{"input_tokens":2},"delta":{"stop_reason":"end_turn"}}\n\n)
end
