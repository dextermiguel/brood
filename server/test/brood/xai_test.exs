defmodule Brood.Server.XAITest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, XAI, Prompt}

  setup do
    previous_key = System.get_env("XAI_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "brood-xai-#{System.unique_integer([:positive])}")
    System.put_env("XAI_API_KEY", "test-xai-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_key,
        do: System.put_env("XAI_API_KEY", previous_key),
        else: System.delete_env("XAI_API_KEY")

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

  test "uses xAI API-key auth, streams callbacks, and continues tool calls" do
    test_pid = self()

    transport = fn request ->
      round = Process.get(:xai_test_round, 0)
      Process.put(:xai_test_round, round + 1)
      send(test_pid, {:request, request})

      request[:into].(
        {:data, if(round == 0, do: first_response(), else: final_response())},
        {nil, nil}
      )

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done", context_items: items, input_tokens: 2}} =
             XAI.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, first_request}
    assert first_request[:url] == "https://api.x.ai/v1/responses"
    assert {"authorization", "Bearer test-xai-key"} in first_request[:headers]
    assert first_request[:json][:service_tier] == "default"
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

  # Compaction and the permission-classifier fallback issue tool-free control
  # calls. xAI rejects tool_choice when no tools are present.
  test "a tool-free request omits tool_choice" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             XAI.complete(
               [%{role: "user", text: "summarize"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "summarizer only",
               tools: []
             )

    assert_receive {:request, request}
    assert request[:json][:tools] == []
    refute Map.has_key?(request[:json], :tool_choice)
    assert request[:json][:instructions] == "summarizer only"
    GenServer.stop(repl)
  end

  test "Fast Mode requests the priority service tier for grok-4.6" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             XAI.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               fast_mode: true
             )

    assert_receive {:request, request}
    assert request[:json][:model] == "grok-4.6"
    assert request[:json][:service_tier] == "priority"
    GenServer.stop(repl)
  end

  test "Fast Mode stays on the default tier for grok-4.5" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             XAI.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "grok-4.5",
               fast_mode: true
             )

    assert_receive {:request, request}
    assert request[:json][:model] == "grok-4.5"
    assert request[:json][:service_tier] == "default"
    GenServer.stop(repl)
  end

  test "a failed Grok refresh names xAI and the xAI login command" do
    previous_key = System.get_env("XAI_API_KEY")
    previous_grok = System.get_env("GROK_HOME")
    grok_home = Path.join(System.get_env("BROOD_STATE_DIR"), "grok-home")
    System.delete_env("XAI_API_KEY")
    System.put_env("GROK_HOME", grok_home)
    File.mkdir_p!(grok_home)

    File.write!(
      Path.join(grok_home, "auth.json"),
      Jason.encode!(%{
        "https://auth.x.ai::account" => %{
          "key" => "expired-access-token",
          "refresh_token" => "refresh-token",
          "expires_at" => "2020-01-01T00:00:00Z"
        }
      })
    )

    previous_refresh = Application.get_env(:brood_server, :grok_oauth_refresh)

    Application.put_env(:brood_server, :grok_oauth_refresh, fn _, _ ->
      {:error, "token endpoint returned HTTP 401"}
    end)

    on_exit(fn ->
      if previous_key,
        do: System.put_env("XAI_API_KEY", previous_key),
        else: System.delete_env("XAI_API_KEY")

      if previous_grok,
        do: System.put_env("GROK_HOME", previous_grok),
        else: System.delete_env("GROK_HOME")

      if previous_refresh,
        do: Application.put_env(:brood_server, :grok_oauth_refresh, previous_refresh),
        else: Application.delete_env(:brood_server, :grok_oauth_refresh)
    end)

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             XAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end
             )

    assert error =~ "xAI"
    assert error =~ "(could not refresh Grok Build credentials"
    assert length(String.split(error, "brood login xai")) == 2
  end

  test "prefers a stored xAI credential" do
    File.mkdir_p!(System.get_env("BROOD_STATE_DIR"))

    File.write!(
      Path.join(System.get_env("BROOD_STATE_DIR"), "auth.json"),
      ~s({"xai":{"type":"api_key","key":"stored-xai-key"}})
    )

    test_pid = self()

    transport = fn request ->
      send(test_pid, {:stored_request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             XAI.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:stored_request, request}
    assert {"authorization", "Bearer stored-xai-key"} in request[:headers]
  end

  defp first_response do
    ~s(data: {"type":"response.completed","response":{"model":"grok-4-1-fast-reasoning","usage":{"input_tokens":1},"output":[{"type":"function_call","name":"elixir_repl","call_id":"call_1","arguments":"{\\"code\\":\\"1 + 1\\"}"}]}}\n\n)
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"done"}\n\ndata: {"type":"response.completed","response":{"model":"grok-4-1-fast-reasoning","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)
  end
end
