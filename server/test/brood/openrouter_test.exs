defmodule Brood.Server.OpenRouterTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, OpenRouter, Prompt}

  setup do
    previous_key = System.get_env("OPENROUTER_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")

    state =
      Path.join(System.tmp_dir!(), "brood-openrouter-#{System.unique_integer([:positive])}")

    System.put_env("OPENROUTER_API_KEY", "test-openrouter-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_key,
        do: System.put_env("OPENROUTER_API_KEY", previous_key),
        else: System.delete_env("OPENROUTER_API_KEY")

      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state)
    end)

    :ok
  end

  test "uses OpenRouter API-key auth, streams callbacks, and continues tool calls" do
    test_pid = self()

    transport = fn request ->
      round = Process.get(:openrouter_test_round, 0)
      Process.put(:openrouter_test_round, round + 1)
      send(test_pid, {:request, request})

      request[:into].(
        {:data, if(round == 0, do: first_response(), else: final_response())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done", context_items: items, input_tokens: 2}} =
             OpenRouter.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, first_request}
    assert first_request[:url] == "https://openrouter.ai/api/v1/responses"
    # Requests must route to the highest-throughput provider for the model.
    assert first_request[:json]["provider"] == %{"sort" => "throughput"}
    assert {"authorization", "Bearer test-openrouter-key"} in first_request[:headers]
    refute Map.has_key?(first_request[:json], :service_tier)
    refute Map.has_key?(first_request[:json], "service_tier")
    assert first_request[:json][:instructions] == Prompt.compose()
    assert first_request[:json][:stream]

    assert_receive {:request, second_request}
    assert Enum.any?(second_request[:json][:input], &(&1[:type] == "function_call_output"))
    assert_receive {:tool, %{event: "tool.started", call_id: "call_1", code: "1 + 1"}}

    assert_receive {:tool,
                    %{event: "tool.completed", call_id: "call_1", status: "success", output: "2"}}

    assert_receive {:delta, "done"}
    assert Enum.any?(items, &(&1[:type] == "function_call_output"))
  end

  test "sets priority service_tier when fast_mode is enabled", %{test_pid: test_pid} do
    transport = fn request ->
      send(test_pid, {:request, request})

      request[:into].(
        {:data, final_response()},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _delta -> :ok end,
               fn _tool -> :ok end,
               fn -> [] end,
               request: transport,
               fast_mode: true
             )

    assert_receive {:request, req}
    assert req[:json]["provider"] == %{"sort" => "throughput"}
    assert req[:json]["service_tier"] == "priority"
  end

  test "settles mid-turn prose as message.completed and keeps it out of final text" do
    test_pid = self()

    transport = fn request ->
      round = Process.get(:openrouter_test_round, 0)
      Process.put(:openrouter_test_round, round + 1)

      request[:into].(
        {:data, if(round == 0, do: prose_tool_response(), else: final_response())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               fn _ -> :ok end,
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert_receive {:tool, %{event: "message.completed", text: "Let me compute."}}
    assert_receive {:tool, %{event: "tool.started", call_id: "call_1"}}
  end

  test "routes to the highest-throughput provider on every request" do
    test_pid = self()

    transport = fn request ->
      send(test_pid, {:routed_request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:routed_request, request}
    assert request[:json]["provider"] == %{"sort" => "throughput"}
  end

  test "prefers a stored OpenRouter credential" do
    File.mkdir_p!(System.get_env("BROOD_STATE_DIR"))

    File.write!(
      Path.join(System.get_env("BROOD_STATE_DIR"), "auth.json"),
      ~s({"openrouter":{"type":"api_key","key":"stored-openrouter-key"}})
    )

    test_pid = self()

    transport = fn request ->
      send(test_pid, {:stored_request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:stored_request, request}
    assert {"authorization", "Bearer stored-openrouter-key"} in request[:headers]
  end

  test "streams DeepSeek-style reasoning_text deltas into reasoning events" do
    test_pid = self()

    transport = fn request ->
      send(test_pid, {:request, request})
      request[:into].({:data, reasoning_text_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "4"}} =
             OpenRouter.complete(
               [%{role: "user", text: "2+2?"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport,
               model: "deepseek/deepseek-v4-flash"
             )

    assert_receive {:request, request}
    assert get_in(request, [:json, :reasoning, :effort]) == "medium"
    assert_receive {:tool, %{event: "reasoning.part"}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "Add the numbers. "}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "2+2 is 4."}}
    assert_receive {:delta, "4"}
  end

  test "DeepSeek v4 Pro whitespace tool rounds preserve provider events for Conversation filtering" do
    test_pid = self()

    transport = fn request ->
      round = Process.get(:deepseek_pro_test_round, 0)
      Process.put(:deepseek_pro_test_round, round + 1)

      request[:into].(
        {:data,
         if(round == 0, do: deepseek_pro_whitespace_tool_response(), else: final_response())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               [%{role: "user", text: "inspect the project"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport,
               model: "deepseek/deepseek-v4-pro"
             )

    assert_receive {:delta, "\n\n"}
    assert_receive {:tool, %{event: "message.completed", text: "\n\n"}}
    assert_receive {:tool, %{event: "tool.started", call_id: "deepseek_call"}}

    assert_receive {:tool,
                    %{event: "tool.completed", call_id: "deepseek_call", status: "success"}}

    assert_receive {:delta, "done"}
  end

  test "replays canonical tool records as native function_call and function_call_output pairs without synthetic user messages" do
    test_pid = self()

    transport = fn request ->
      send(test_pid, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    history = [
      %{role: "user", text: "what is 1+1?"},
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "c1",
        code: "1 + 1",
        description: "add numbers",
        status: "success",
        output: "2"
      }
    ]

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               history,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, request}
    input = request[:json][:input]

    assert [
             %{type: "message", role: "user"},
             %{"type" => "function_call"},
             %{"type" => "function_call_output"}
           ] = input

    refute Enum.any?(input, fn item ->
             case item[:content] do
               [%{text: text}] -> text =~ "[tool"
               _ -> false
             end
           end)

    call = Enum.find(input, &(&1["type"] == "function_call"))
    assert call["call_id"] == "c1"
    assert call["name"] == "elixir_repl"
    assert call["arguments"] =~ "1 + 1"

    output = Enum.find(input, &(&1["type"] == "function_call_output"))
    assert output["call_id"] == "c1"
    assert output["output"] == "2"
  end

  test "still streams OpenAI-style reasoning summary deltas" do
    test_pid = self()

    transport = fn request ->
      request[:into].({:data, reasoning_summary_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "ok"}} =
             OpenRouter.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert_receive {:tool, %{event: "reasoning.part"}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "summarized thought"}}
  end

  test "drops oldest input_image parts before POSTing when request exceeds max_request_bytes" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "brood-or-budget-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    png_a = Path.join(tmp_dir, "a.png")
    png_b = Path.join(tmp_dir, "b.png")
    File.write!(png_a, <<0x89, "PNG\r\n", 0x1A, "\n">> <> :binary.copy(<<1>>, 4_000))
    File.write!(png_b, <<0x89, "PNG\r\n", 0x1A, "\n">> <> :binary.copy(<<2>>, 4_000))

    messages = [
      %{
        role: "user",
        text: "first",
        attachments: [%{path: png_a, media_type: "image/png", sha256: "a"}]
      },
      %{
        role: "user",
        text: "second",
        attachments: [%{path: png_b, media_type: "image/png", sha256: "b"}]
      }
    ]

    parent = self()

    transport = fn req_opts ->
      send(parent, {:wire_body, req_opts[:json]})
      req_opts[:into].({:data, final_response()}, {%{}, %{status: 200}})
      {:ok, %{status: 200, body: ""}}
    end

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               messages,
               nil,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               instructions: "short",
               max_request_bytes: 9_000,
               request: transport
             )

    assert_receive {:wire_body, body}
    assert byte_size(Jason.encode!(body)) <= 9_000
    [first_msg, second_msg] = body.input
    refute Enum.any?(first_msg.content, &(&1[:type] == "input_image"))

    assert Enum.any?(
             first_msg.content,
             &(to_string(&1[:text]) =~ "image omitted to fit provider request size limit")
           )

    assert Enum.any?(second_msg.content, &(&1[:type] == "input_image"))
  end

  test "sends OpenRouter app attribution headers for Brood Agent on inference requests" do
    parent = self()

    transport = fn request ->
      send(parent, {:or_headers, request[:headers]})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             OpenRouter.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:or_headers, headers}
    assert {"http-referer", "https://broodagent.com"} in headers
    assert {"x-openrouter-title", "Brood Agent"} in headers
    assert {"x-openrouter-categories", "cli-agent,programming-app"} in headers
    GenServer.stop(repl)
  end

  defp first_response do
    ~s(data: {"type":"response.completed","response":{"model":"openai/gpt-5.2","usage":{"input_tokens":1},"output":[{"type":"function_call","name":"elixir_repl","call_id":"call_1","arguments":"{\\"code\\":\\"1 + 1\\"}"}]}}\n\n)
  end

  defp prose_tool_response do
    ~s(data: {"type":"response.completed","response":{"model":"openai/gpt-5.2","usage":{"input_tokens":1},"output":[{"type":"message","content":[{"type":"output_text","text":"Let me compute."}]},{"type":"function_call","name":"elixir_repl","call_id":"call_1","arguments":"{\\"code\\":\\"1 + 1\\"}"}]}}\n\n)
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"done"}\n\ndata: {"type":"response.completed","response":{"model":"openai/gpt-5.2","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)
  end

  defp reasoning_text_response do
    ~s(data: {"type":"response.output_item.added","item":{"type":"reasoning","id":"rs_1","summary":[]}}\n\ndata: {"type":"response.reasoning_text.delta","delta":"Add the numbers. ","item_id":"rs_1"}\n\ndata: {"type":"response.reasoning_text.delta","delta":"2+2 is 4.","item_id":"rs_1"}\n\ndata: {"type":"response.output_text.delta","delta":"4"}\n\ndata: {"type":"response.completed","response":{"model":"deepseek/deepseek-v4-flash","usage":{"input_tokens":1},"output":[{"type":"reasoning","id":"rs_1","summary":[],"content":[{"type":"reasoning_text","text":"Add the numbers. 2+2 is 4."}]},{"type":"message","content":[{"type":"output_text","text":"4"}]}]}}\n\n)
  end

  defp deepseek_pro_whitespace_tool_response do
    ~S"""
    data: {"type":"response.output_text.delta","delta":"\n\n"}

    data: {"type":"response.completed","response":{"model":"deepseek/deepseek-v4-pro","usage":{"input_tokens":1},"output":[{"type":"message","content":[{"type":"output_text","text":"\n\n"}]},{"type":"function_call","name":"elixir_repl","call_id":"deepseek_call","arguments":"{\"code\":\"1 + 1\"}"}]}}

    """
  end

  defp reasoning_summary_response do
    ~s(data: {"type":"response.reasoning_summary_part.added"}\n\ndata: {"type":"response.reasoning_summary_text.delta","delta":"summarized thought"}\n\ndata: {"type":"response.output_text.delta","delta":"ok"}\n\ndata: {"type":"response.completed","response":{"model":"openai/gpt-5.2","usage":{"input_tokens":1},"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}}\n\n)
  end
end
