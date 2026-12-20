defmodule Brood.Server.ZAITest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Prompt, ZAI}
  alias Brood.Server.Provider.ZAI, as: ZAIProvider

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "brood-zai-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)

    File.write!(
      Path.join(state, "auth.json"),
      ~s({"zai":{"type":"api_key","key":"test-zai-key"}})
    )

    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_state do
        System.put_env("BROOD_STATE_DIR", previous_state)
      else
        System.put_env(
          "BROOD_STATE_DIR",
          Application.fetch_env!(:brood_server, :test_state_dir)
        )
      end

      File.rm_rf(state)
    end)

    :ok
  end

  test "uses the general API contract, assembles reasoning and tool arguments, and continues results" do
    parent = self()

    transport = fn request ->
      round = Process.get(:zai_round, 0)
      Process.put(:zai_round, round + 1)
      send(parent, {:request, round, request})

      chunks = if round == 0, do: tool_round_chunks(), else: final_round_chunks()
      response = %Req.Response{status: 200}
      Enum.each(chunks, &request[:into].({:data, &1}, {request, response}))
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{
              text: "done",
              model: "glm-5.2",
              context_limit: 1_000_000,
              input_tokens: 12,
              cached_input_tokens: 3,
              output_tokens: 4,
              context_items: items
            }} =
             ZAI.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               &send(parent, {:delta, &1}),
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport,
               effort: "xhigh"
             )

    assert_receive {:request, 0, first_request}
    assert first_request[:url] == "https://api.z.ai/api/paas/v4/chat/completions"
    assert {"authorization", "Bearer test-zai-key"} in first_request[:headers]

    body = first_request[:json]
    assert body.model == "glm-5.2"

    assert body.messages == [
             %{"role" => "system", "content" => Prompt.compose()},
             %{"role" => "user", "content" => "calculate"}
           ]

    assert body.stream == true
    assert body.tool_stream == true
    assert body.tool_choice == "auto"
    assert body.thinking == %{type: "enabled"}
    assert body.reasoning_effort == "max"
    refute Map.has_key?(body, :stream_options)
    refute get_in(body, [:tools, Access.at(0), :function]) |> Map.has_key?(:strict)

    assert_receive {:tool, %{event: "reasoning.part"}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "Think "}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "carefully."}}

    assert_receive {:tool, %{event: "tool.call.delta", call_id: "call_1", code: first_arguments}}

    assert first_arguments =~ ~s("description":"Calculating")
    assert_receive {:tool, %{event: "tool.call.delta", call_id: "call_1", code: second_arguments}}
    assert second_arguments =~ ~s("code":"1 + 1")

    assert_receive {:tool, %{event: "tool.started", call_id: "call_1", code: "1 + 1"}}

    assert_receive {:tool,
                    %{event: "tool.completed", call_id: "call_1", status: "success", output: "2"}}

    assert_receive {:request, 1, second_request}
    [system | continuation] = second_request[:json].messages
    assert system["role"] == "system"

    assert Enum.any?(continuation, fn message ->
             message["role"] == "assistant" and
               message["reasoning_content"] == "Think carefully." and
               get_in(message, ["tool_calls", Access.at(0), "function", "arguments"]) ==
                 ~s({"description":"Calculating","code":"1 + 1"})
           end)

    assert Enum.any?(continuation, fn message ->
             message["role"] == "tool" and message["tool_call_id"] == "call_1" and
               message["content"] == "2"
           end)

    assert_receive {:delta, "do"}
    assert_receive {:delta, "ne"}
    assert Enum.any?(items, &(&1["role"] == "tool" and &1["content"] == "2"))
    GenServer.stop(repl)
  end

  test "provider wrapper delegates tool-free control calls with thinking enabled" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      response = %Req.Response{status: 200}
      request[:into].({:data, content_chunk("ok", usage())}, {request, response})
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "ok"}} =
             ZAIProvider.complete(
               [%{role: "user", text: "classify"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               tools: [],
               effort: "high",
               pool_tag: :classifier
             )

    assert_receive {:request, request}
    assert request[:finch] == [pool_tag: :classifier]
    assert request[:json].tools == []
    assert request[:json].thinking == %{type: "enabled"}
    assert request[:json].reasoning_effort == "high"
    refute Map.has_key?(request[:json], :tool_choice)
    GenServer.stop(repl)
  end

  test "failed streamed attempts do not leak callbacks before a retry succeeds" do
    parent = self()

    transport = fn request ->
      attempt = Process.get(:zai_retry_attempt, 0)
      Process.put(:zai_retry_attempt, attempt + 1)

      if attempt == 0 do
        response = %Req.Response{status: 500}
        request[:into].({:data, failed_attempt_chunk()}, {request, response})
        {:ok, response}
      else
        response = %Req.Response{status: 200}
        request[:into].({:data, content_chunk("good", usage())}, {request, response})
        {:ok, response}
      end
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "good"}} =
             ZAI.complete(
               [%{role: "user", text: "retry"}],
               repl,
               &send(parent, {:delta, &1}),
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport,
               backoff: fn retry_after, attempt ->
                 send(parent, {:backoff, retry_after, attempt})
               end
             )

    assert_receive {:backoff, nil, 1}
    assert_receive {:delta, "good"}
    refute_received {:delta, "discard me"}
    refute_received {:tool, %{event: "reasoning.delta", text: "discard thought"}}
    refute_received {:tool, %{event: "tool.call.delta", code: "discard args"}}
    GenServer.stop(repl)
  end

  test "surfaces bounded non-retryable streamed errors without callbacks" do
    parent = self()

    transport = fn request ->
      response = %Req.Response{status: 400, body: ""}
      request[:into].({:data, ~s({"error":{"message":"invalid request"}})}, {request, response})
      {:ok, response}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             ZAI.complete(
               [%{role: "user", text: "bad"}],
               repl,
               &send(parent, {:delta, &1}),
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    assert error =~ "Z.ai returned HTTP 400"
    assert error =~ "invalid request"
    refute error =~ "brood login"
    refute_received {:delta, _}
    refute_received {:tool, _}
    GenServer.stop(repl)
  end

  test "retries transient request failures four times then reports the cause" do
    parent = self()

    transport = fn _request ->
      send(parent, :attempt)
      {:error, %RuntimeError{message: "offline"}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             ZAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               backoff: fn _, _ -> :ok end
             )

    assert error == "Z.ai request failed after 4 attempts: offline"
    refute error =~ "brood login"
    assert_receive :attempt
    assert_receive :attempt
    assert_receive :attempt
    assert_receive :attempt
    refute_received :attempt
    GenServer.stop(repl)
  end

  test "a Z.ai HTTP 500 after retries contains no login remediation" do
    transport = fn _request ->
      {:ok, %{status: 500, body: "temporary failure"}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             ZAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               backoff: fn _, _ -> :ok end
             )

    assert error =~ "HTTP 500"
    refute error =~ "brood login"
    refute error =~ "ZAI_API_KEY"
    GenServer.stop(repl)
  end

  test "a Z.ai HTTP 401 names Z.ai and the login remediation" do
    transport = fn _request ->
      {:ok, %{status: 401, body: "unauthorized"}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             ZAI.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert error =~ "Z.ai"
    assert error =~ "ZAI_API_KEY"
    assert error =~ "(unauthorized)"
    assert length(String.split(error, "brood login zai")) == 2
    GenServer.stop(repl)
  end

  test "returns a seeded general model catalog only after credential resolution" do
    assert {:ok, %{source: :stored, models: [model]}} =
             ZAI.list_models(http_get: fn _url, _headers, _opts -> {:error, :offline} end)

    assert model.provider == "zai"
    assert model.model == "glm-5.2"
    assert model.context_limit == 1_000_000
  end

  test "list_models discovers live models, filters non-chat IDs, and normalizes fields" do
    parent = self()

    http_get = fn url, headers, _opts ->
      send(parent, {:models_request, url, headers})

      {:ok,
       %{
         "data" => [
           %{"id" => "glm-5.2"},
           %{"id" => "glm-5.5-air", "context_length" => 256_000},
           %{"id" => "embedding-3"},
           %{"id" => "cogview-4"},
           %{"id" => "cogvideox-2"},
           %{"id" => ""}
         ]
       }}
    end

    assert {:ok, %{source: :stored, models: models}} = ZAI.list_models(http_get: http_get)

    assert_received {:models_request, "https://api.z.ai/api/paas/v4/models", headers}
    assert {"authorization", "Bearer test-zai-key"} in headers

    assert Enum.map(models, & &1.model) == ["glm-5.2", "glm-5.5-air"]

    assert [
             %{
               provider: "zai",
               model: "glm-5.2",
               display_name: "GLM-5.2",
               hint: "Z.ai general API",
               context_limit: 1_000_000
             },
             %{
               provider: "zai",
               model: "glm-5.5-air",
               display_name: "GLM-5.5-air",
               hint: "Z.ai general API",
               context_limit: 256_000
             }
           ] = models
  end

  test "list_models falls back to glm-5.2 on HTTP error, timeout, or empty data" do
    transport_error = fn _req -> {:ok, %Req.Response{status: 503, body: "unavailable"}} end
    assert {:ok, %{models: [fallback_1]}} = ZAI.list_models(transport: transport_error)
    assert fallback_1.model == "glm-5.2"

    transport_timeout = fn _req -> {:error, %Req.TransportError{reason: :timeout}} end
    assert {:ok, %{models: [fallback_2]}} = ZAI.list_models(transport: transport_timeout)
    assert fallback_2.model == "glm-5.2"

    empty_http = fn _url -> {:ok, %{"data" => [%{"id" => "embedding-3"}, %{"id" => ""}]}} end
    assert {:ok, %{models: [fallback_3]}} = ZAI.list_models(http_get: empty_http)
    assert fallback_3.model == "glm-5.2"
  end

  defp tool_round_chunks do
    [
      sse(%{
        "id" => "chatcmpl-tool",
        "model" => "glm-5.2",
        "choices" => [
          %{"index" => 0, "delta" => %{"reasoning_content" => "Think "}, "finish_reason" => nil}
        ]
      }),
      sse(%{
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{
              "reasoning_content" => "carefully.",
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "call_1",
                  "type" => "function",
                  "function" => %{
                    "name" => "elixir_",
                    "arguments" => ~s({"description":"Calculating",)
                  }
                }
              ]
            },
            "finish_reason" => nil
          }
        ]
      }),
      sse(%{
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{
              "tool_calls" => [
                %{
                  "index" => 0,
                  "function" => %{
                    "name" => "repl",
                    "arguments" => ~s("code":"1 + 1"})
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{"prompt_tokens" => 8, "completion_tokens" => 2}
      })
    ]
  end

  defp final_round_chunks do
    [
      content_chunk("do", nil),
      content_chunk("ne", usage())
    ]
  end

  defp failed_attempt_chunk do
    sse(%{
      "choices" => [
        %{
          "index" => 0,
          "delta" => %{
            "content" => "discard me",
            "reasoning_content" => "discard thought",
            "tool_calls" => [
              %{
                "index" => 0,
                "id" => "bad_call",
                "function" => %{"name" => "elixir_repl", "arguments" => "discard args"}
              }
            ]
          },
          "finish_reason" => nil
        }
      ]
    })
  end

  defp content_chunk(text, usage) do
    event = %{
      "model" => "glm-5.2",
      "choices" => [
        %{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => "stop"}
      ]
    }

    sse(if(usage, do: Map.put(event, "usage", usage), else: event))
  end

  defp usage do
    %{
      "prompt_tokens" => 12,
      "completion_tokens" => 4,
      "prompt_tokens_details" => %{"cached_tokens" => 3}
    }
  end

  test "ChatCompletions recovers from length cap (with and without partial prose) and ignores truncated tool calls" do
    parent = self()

    length_partial_chunks = [
      sse(%{
        "model" => "glm-5.2",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{
              "content" => "Cut off here.",
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "call_trunc",
                  "function" => %{"name" => "elixir_repl", "arguments" => ~s({"code":"raise)}
                }
              ]
            },
            "finish_reason" => "length"
          }
        ],
        "usage" => %{"prompt_tokens" => 20, "completion_tokens" => 50}
      })
    ]

    transport = fn request ->
      round = Process.get(:zai_cap_round, 0)
      Process.put(:zai_cap_round, round + 1)
      send(parent, {:zai_req, round, request[:json]})

      chunks = if round == 0, do: length_partial_chunks, else: final_round_chunks()

      Enum.each(chunks, fn chunk ->
        request[:into].({:data, chunk}, {nil, %Req.Response{status: 200}})
      end)

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{
              text: "Cut off here.done",
              committed_prefix: "Cut off here.",
              next_input: next_input
            }} =
             ZAI.complete(
               [%{role: "user", text: "write answer"}],
               repl,
               fn _ -> :ok end,
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    refute_receive {:tool, %{event: "tool.started"}}, 0
    assert_receive {:tool, %{event: "message.completed", text: "Cut off here."}}
    assert_receive {:zai_req, 1, second_body}

    # Wire messages: system, user, canonical partial assistant (no tool_calls), user steering.
    assert [
             %{"role" => "system"},
             %{"role" => "user", "content" => "write answer"},
             %{"role" => "assistant", "content" => "Cut off here."},
             %{"role" => "user", "content" => steering}
           ] = second_body[:messages]

    assert is_binary(steering) and steering != ""
    # Steering stays out of next_input.
    assert Enum.map(next_input, & &1["role"]) == ["user", "assistant", "assistant"]
    GenServer.stop(repl)
  end

  test "ChatCompletions folds committed cap prose into the following tool-call assistant message" do
    parent = self()

    capped =
      sse(%{
        "model" => "glm-5.2",
        "choices" => [
          %{"index" => 0, "delta" => %{"content" => "Cut off here."}, "finish_reason" => "length"}
        ],
        "usage" => %{"prompt_tokens" => 20, "completion_tokens" => 50}
      })

    transport = fn request ->
      round = Process.get(:zai_cap_tool_round, 0)
      Process.put(:zai_cap_tool_round, round + 1)
      send(parent, {:zai_req, round, request[:json]})

      chunks =
        case round do
          0 -> [capped]
          1 -> tool_round_chunks()
          _ -> final_round_chunks()
        end

      Enum.each(chunks, fn chunk ->
        request[:into].({:data, chunk}, {nil, %Req.Response{status: 200}})
      end)

      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             ZAI.complete(
               [%{role: "user", text: "write answer"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert_receive {:zai_req, 2, third_body}

    # No bare back-to-back assistant turns: the committed prose leads the tool
    # call's assistant message, whose reasoning and tool_calls survive intact.
    assert [
             %{"role" => "system"},
             %{"role" => "user", "content" => "write answer"},
             %{
               "role" => "assistant",
               "content" => "Cut off here.",
               "reasoning_content" => "Think carefully.",
               "tool_calls" => [%{"id" => "call_1"}]
             },
             %{"role" => "tool", "tool_call_id" => "call_1"}
           ] = third_body[:messages]

    GenServer.stop(repl)
  end

  test "ChatCompletions exhausts after two length-capped rounds and surfaces length token" do
    {:ok, requests} = Agent.start_link(fn -> 0 end)

    length_empty =
      sse(%{
        "model" => "glm-5.2",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{"reasoning_content" => "thinking..."},
            "finish_reason" => "length"
          }
        ],
        "usage" => %{"prompt_tokens" => 15, "completion_tokens" => 40}
      })

    transport = fn request ->
      Agent.update(requests, &(&1 + 1))
      request[:into].({:data, length_empty}, {nil, %Req.Response{status: 200}})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, reason} =
             ZAI.complete(
               [%{role: "user", text: "go"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert Agent.get(requests, & &1) == 2
    assert reason =~ "length"
    GenServer.stop(repl)
  end

  defp sse(event), do: "data: #{Jason.encode!(event)}\n\n"
end
