defmodule Brood.Server.TeamoRouterTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, TeamoRouter}
  alias Brood.Server.Provider.Router

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TEAMOROUTER_API_KEY")
    state = Path.join(System.tmp_dir!(), "brood-teamo-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("TEAMOROUTER_API_KEY", "test-teamo-key")
    Router.clear_remembered_limits()

    on_exit(fn ->
      Router.clear_remembered_limits()
      File.rm_rf(state)
      restore_env("BROOD_STATE_DIR", previous_state)
      restore_env("TEAMOROUTER_API_KEY", previous_key)
    end)

    :ok
  end

  test "complete uses the official Chat Completions endpoint and the resolved key" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      response = %Req.Response{status: 200}

      event = %{
        "model" => "gpt-5.6-sol",
        "choices" => [
          %{"index" => 0, "delta" => %{"content" => "hello"}, "finish_reason" => "stop"}
        ]
      }

      request[:into].({:data, "data: #{Jason.encode!(event)}\n\n"}, {request, response})
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "hello"}} =
             TeamoRouter.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, request}
    assert request[:url] == "https://api.teamorouter.com/v1/chat/completions"
    assert {"authorization", "Bearer test-teamo-key"} in request[:headers]
    assert request[:json].model == "gpt-5.6-sol"
    refute Map.has_key?(request[:json], "service_tier")
    GenServer.stop(repl)
  end

  test "replays canonical tool records as native assistant tool_calls and tool result messages" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      response = %Req.Response{status: 200}

      event = %{
        "model" => "gpt-5.6-sol",
        "choices" => [
          %{"index" => 0, "delta" => %{"content" => "4"}, "finish_reason" => "stop"}
        ]
      }

      request[:into].({:data, "data: #{Jason.encode!(event)}\n\n"}, {request, response})
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    history = [
      %{role: "user", text: "calc 2+2"},
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "c1",
        code: "2 + 2",
        description: "add",
        status: "success",
        output: "4"
      }
    ]

    assert {:ok, %{text: "4"}} =
             TeamoRouter.complete(
               history,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:request, request}
    messages = request[:json].messages

    assert [_system_msg, user_msg, assistant_msg, tool_msg] = messages
    assert user_msg["role"] == "user"
    assert user_msg["content"] == "calc 2+2"

    assert assistant_msg["role"] == "assistant"
    assert [tool_call] = assistant_msg["tool_calls"]
    assert tool_call["id"] == "c1"
    assert tool_call["type"] == "function"
    assert tool_call["function"]["name"] == "elixir_repl"
    assert tool_call["function"]["arguments"] =~ "2 + 2"

    assert tool_msg["role"] == "tool"
    assert tool_msg["tool_call_id"] == "c1"
    assert tool_msg["content"] == "4"

    GenServer.stop(repl)
  end

  test "fast mode adds TeamoRouter service_tier and a stored key wins" do
    File.write!(
      Path.join(System.get_env("BROOD_STATE_DIR"), "auth.json"),
      ~s({"teamorouter":{"type":"api_key","key":"stored-teamo-key"}})
    )

    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      response = %Req.Response{status: 200}

      event = %{
        "model" => "gpt-5.6-sol",
        "choices" => [
          %{"index" => 0, "delta" => %{"content" => "ok"}, "finish_reason" => "stop"}
        ]
      }

      request[:into].({:data, "data: #{Jason.encode!(event)}\n\n"}, {request, response})
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "ok"}} =
             Router.complete(
               "teamorouter",
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               fast_mode: true
             )

    assert_receive {:request, request}
    assert {"authorization", "Bearer stored-teamo-key"} in request[:headers]
    assert request[:json]["service_tier"] == "fast"
    GenServer.stop(repl)
  end

  test "list_models fetches the live catalog and skips image models" do
    transport = fn request ->
      assert request[:url] == "https://api.teamorouter.com/v1/models"
      assert {"authorization", "Bearer test-teamo-key"} in request[:headers]

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{"id" => "gpt-5.6-sol", "context_length" => 1_050_000},
             %{"id" => "gpt-image-2"},
             %{"id" => "claude-sonnet-5"}
           ]
         }
       }}
    end

    assert {:ok, %{source: :environment, models: models}} =
             TeamoRouter.list_models(request: transport)

    ids = Enum.map(models, & &1.model)
    assert "gpt-5.6-sol" in ids
    assert "claude-sonnet-5" in ids
    refute "gpt-image-2" in ids
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
