defmodule Brood.Server.GeminiTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Credentials, Google, Prompt, Vertex}
  alias Brood.Server.Provider.Router

  setup do
    previous_gemini = System.get_env("GEMINI_API_KEY")
    previous_vertex = System.get_env("VERTEX_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "brood-gemini-#{System.unique_integer([:positive])}")
    System.put_env("GEMINI_API_KEY", "test-gemini-key")
    System.put_env("VERTEX_API_KEY", "test-vertex-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_gemini,
        do: System.put_env("GEMINI_API_KEY", previous_gemini),
        else: System.delete_env("GEMINI_API_KEY")

      if previous_vertex,
        do: System.put_env("VERTEX_API_KEY", previous_vertex),
        else: System.delete_env("VERTEX_API_KEY")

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

  test "Google AI Studio streams thoughts, preserves thoughtSignature across tool rounds, and executes REPL" do
    test_pid = self()

    transport = fn request ->
      round = Process.get(:google_test_round, 0)
      Process.put(:google_test_round, round + 1)
      send(test_pid, {:request, round, request})

      payload =
        if round == 0 do
          tool_sse_with_thought_signature()
        else
          final_sse()
        end

      request[:into].({:data, payload}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{
              text: "done",
              context_items: items,
              input_tokens: 15,
              cached_input_tokens: 5,
              output_tokens: 7
            }} =
             Google.complete(
               [%{role: "user", text: "calculate 1 + 1"}],
               repl,
               &send(test_pid, {:delta, &1}),
               &send(test_pid, {:tool, &1}),
               fn -> [] end,
               model: "gemini-4-hydrogen",
               effort: "high",
               request: transport
             )

    assert_receive {:request, 0, first_req}

    assert first_req[:url] ==
             "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-hydrogen:streamGenerateContent?alt=sse"

    assert {"x-goog-api-key", "test-gemini-key"} in first_req[:headers]
    assert first_req[:json][:systemInstruction] == %{parts: [%{text: Prompt.compose()}]}

    assert first_req[:json][:generationConfig][:thinkingConfig] == %{
             includeThoughts: true,
             thinkingLevel: "HIGH"
           }

    assert_receive {:request, 1, second_req}

    # Verify the model turn echoed back the exact thoughtSignature on the functionCall part
    model_turn = Enum.find(second_req[:json][:contents], &(&1["role"] == "model"))

    assert Enum.any?(model_turn["parts"], fn part ->
             match?(%{"functionCall" => %{"name" => "elixir_repl"}}, part) and
               part["thoughtSignature"] == "sig-abc-123"
           end)

    user_tool_turn = List.last(second_req[:json][:contents])
    assert user_tool_turn["role"] == "user"

    assert Enum.any?(user_tool_turn["parts"], fn part ->
             match?(
               %{
                 "functionResponse" => %{
                   "name" => "elixir_repl",
                   "response" => %{"output" => "2"}
                 }
               },
               part
             )
           end)

    assert_receive {:tool, %{event: "reasoning.part"}}
    assert_receive {:tool, %{event: "reasoning.delta", text: "thinking..."}}
    assert_receive {:tool, %{event: "tool.started", code: "1 + 1"}}

    assert_receive {:tool,
                    %{
                      event: "tool.completed",
                      status: "success",
                      output: "2",
                      thought_signature: "sig-abc-123"
                    }}

    assert_receive {:delta, "done"}
    assert Enum.any?(items, &(&1["role"] == "model"))
    GenServer.stop(repl)
  end

  test "tool-free request omits tools from Gemini payload" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Google.complete(
               [%{role: "user", text: "classify"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               instructions: "classifier only",
               tools: []
             )

    assert_receive {:request, request}
    refute Map.has_key?(request[:json], :tools)
    assert request[:json][:systemInstruction] == %{parts: [%{text: "classifier only"}]}
    GenServer.stop(repl)
  end

  test "safety finishReason terminates without retrying as an empty round" do
    parent = self()

    transport = fn request ->
      send(parent, {:attempt})
      request[:into].({:data, safety_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, reason} =
             Google.complete(
               [%{role: "user", text: "blocked"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert reason =~ "content filter"
    assert_receive {:attempt}
    refute_receive {:attempt}
    GenServer.stop(repl)
  end

  test "Google list_models paginates and filters to generateContent models" do
    transport = fn request ->
      if String.contains?(request[:url], "pageToken=page2") do
        {:ok,
         %{
           status: 200,
           body: %{
             "models" => [
               %{
                 "name" => "models/gemini-4-neon",
                 "displayName" => "Gemini 4 Neon",
                 "inputTokenLimit" => 300_000,
                 "supportedGenerationMethods" => ["generateContent"]
               }
             ]
           }
         }}
      else
        {:ok,
         %{
           status: 200,
           body: %{
             "models" => [
               %{
                 "name" => "models/embedding-001",
                 "supportedGenerationMethods" => ["embedContent"]
               },
               %{
                 "name" => "models/gemini-4-hydrogen",
                 "displayName" => "Gemini 4 Hydrogen",
                 "inputTokenLimit" => 300_000,
                 "supportedGenerationMethods" => ["generateContent"]
               }
             ],
             "nextPageToken" => "page2"
           }
         }}
      end
    end

    assert {:ok, %{models: models, source: :environment}} =
             Google.list_models(request: transport)

    assert Enum.map(models, & &1.model) == ["gemini-4-hydrogen", "gemini-4-neon"]
    assert Enum.all?(models, &(&1.context_limit == 300_000))
  end

  test "Vertex AI uses Express Mode endpoint with API key and regional Bearer endpoint with OAuth + project" do
    parent = self()

    transport = fn request ->
      send(parent, {:vertex_req, request})
      request[:into].({:data, final_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    # Express Mode via VERTEX_API_KEY
    assert {:ok, %{text: "done"}} =
             Vertex.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-2.5-pro",
               request: transport
             )

    assert_receive {:vertex_req, express_req}

    assert express_req[:url] ==
             "https://aiplatform.googleapis.com/v1/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse"

    assert {"x-goog-api-key", "test-vertex-key"} in express_req[:headers]

    assert express_req[:json][:generationConfig][:thinkingConfig] == %{
             includeThoughts: true,
             thinkingBudget: 4_096
           }

    # Regional GCP project + OAuth bearer token
    System.put_env("VERTEX_API_KEY", "ya29.test-oauth-token")

    assert {:ok, %{text: "done"}} =
             Vertex.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-2.5-pro",
               project: "my-gcp-project",
               location: "europe-west4",
               request: transport
             )

    assert_receive {:vertex_req, regional_req}

    assert regional_req[:url] ==
             "https://europe-west4-aiplatform.googleapis.com/v1/projects/my-gcp-project/locations/europe-west4/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse"

    assert {"authorization", "Bearer ya29.test-oauth-token"} in regional_req[:headers]
    GenServer.stop(repl)
  end

  test "replaying canonical tool messages preserves thoughtSignature and falls back to skip sentinel" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    transcript = [
      %{role: "user", text: "first prompt"},
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "call_1",
        code: "1 + 1",
        description: "add",
        output: "2",
        thought_signature: "sig-persisted-1"
      },
      %{
        role: "tool",
        tool: "elixir_repl",
        call_id: "call_2",
        code: "2 + 2",
        description: "cancelled tool without signature",
        output: "cancelled"
      },
      %{role: "user", text: "continue"}
    ]

    assert {:ok, %{text: "done"}} =
             Google.complete(
               transcript,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert_receive {:request, req}

    model_parts =
      req[:json][:contents]
      |> Enum.filter(&(&1["role"] == "model"))
      |> Enum.flat_map(& &1["parts"])
      |> Enum.filter(&Map.has_key?(&1, "functionCall"))

    assert [
             %{
               "functionCall" => %{"name" => "elixir_repl", "args" => %{"code" => "1 + 1"}},
               "thoughtSignature" => "sig-persisted-1"
             },
             %{
               "functionCall" => %{"name" => "elixir_repl", "args" => %{"code" => "2 + 2"}},
               "thoughtSignature" => "skip_thought_signature_validator"
             }
           ] = model_parts

    GenServer.stop(repl)
  end

  test "replaying cross-provider and unsigned native function calls attaches skip sentinel without clobbering parallel native signatures" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    transcript = [
      %{role: "user", text: "start"},
      # Anthropic-style tool_use
      %{
        "role" => "assistant",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "tu_1",
            "name" => "elixir_repl",
            "input" => %{"code" => "1"}
          }
        ]
      },
      %{
        "role" => "user",
        "content" => [%{"type" => "tool_result", "tool_use_id" => "tu_1", "content" => "1"}]
      },
      # OpenAI Responses-style function_call
      %{type: "function_call", name: "elixir_repl", arguments: ~s({"code":"2"})},
      %{type: "function_call_output", output: "2"},
      # Native Gemini model turn missing thoughtSignature
      %{
        "role" => "model",
        "parts" => [%{"functionCall" => %{"name" => "elixir_repl", "args" => %{"code" => "3"}}}]
      },
      %{
        "role" => "user",
        "parts" => [
          %{
            "functionResponse" => %{
              "name" => "elixir_repl",
              "response" => %{"output" => "3"}
            }
          }
        ]
      },
      # Native Gemini parallel functionCall turn where only the first carries a thoughtSignature
      %{
        "role" => "model",
        "parts" => [
          %{
            "functionCall" => %{"name" => "elixir_repl", "args" => %{"code" => "4"}},
            "thoughtSignature" => "sig-parallel-first"
          },
          %{
            "functionCall" => %{"name" => "elixir_repl", "args" => %{"code" => "5"}}
          }
        ]
      },
      %{
        "role" => "user",
        "parts" => [
          %{"functionResponse" => %{"name" => "elixir_repl", "response" => %{"output" => "4"}}},
          %{"functionResponse" => %{"name" => "elixir_repl", "response" => %{"output" => "5"}}}
        ]
      },
      %{role: "user", text: "wrap up"}
    ]

    assert {:ok, %{text: "done"}} =
             Google.complete(
               transcript,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert_receive {:request, req}

    fc_parts =
      req[:json][:contents]
      |> Enum.filter(&(&1["role"] == "model"))
      |> Enum.flat_map(& &1["parts"])
      |> Enum.filter(&Map.has_key?(&1, "functionCall"))

    assert Enum.map(fc_parts, fn part ->
             {part["functionCall"]["args"]["code"], part["thoughtSignature"]}
           end) == [
             {"1", "skip_thought_signature_validator"},
             {"2", "skip_thought_signature_validator"},
             {"3", "skip_thought_signature_validator"},
             {"4", "sig-parallel-first"},
             {"5", nil}
           ]

    GenServer.stop(repl)
  end

  test "ConversationStore persists and restores thought_signature on canonical tool messages" do
    agent_id = "gemini-sig-#{System.unique_integer([:positive])}"

    tool_msg = %{
      role: "tool",
      tool: "elixir_repl",
      call_id: "call_store_1",
      code: "1 + 1",
      description: "add",
      status: "success",
      output: "2",
      thought_signature: "sig-stored-xyz"
    }

    assert :ok = Brood.Server.ConversationStore.append_message(tool_msg, agent_id)
    assert {:ok, [restored]} = Brood.Server.ConversationStore.load(agent_id)
    assert restored.thought_signature == "sig-stored-xyz"
  end

  test "Router and Credentials recognize google and vertex" do
    assert Router.supported?("google")
    assert Router.supported?("vertex")
    assert :ok = Credentials.put("google", "AIza-stored-key")
    assert {:ok, %{key: "AIza-stored-key", source: :stored}} = Credentials.resolve("google")
  end

  defp tool_sse_with_thought_signature do
    thought_chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [%{"thought" => true, "text" => "thinking..."}]
            }
          }
        ]
      })

    call_chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [
                %{
                  "functionCall" => %{
                    "name" => "elixir_repl",
                    "args" => %{"description" => "add numbers", "code" => "1 + 1"}
                  },
                  "thoughtSignature" => "sig-abc-123"
                }
              ]
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 4
        }
      })

    "data: #{thought_chunk}\n\ndata: #{call_chunk}\n\n"
  end

  defp final_sse do
    chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [%{"text" => "done"}]
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 15,
          "cachedContentTokenCount" => 5,
          "candidatesTokenCount" => 4,
          "thoughtsTokenCount" => 3
        }
      })

    "data: #{chunk}\n\n"
  end

  test "metadata reports total prompt tokens while telemetry splits uncached input" do
    test_pid = self()
    handler_id = "gemini-telemetry-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:brood, :provider, :turn],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:telemetry_turn, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    payload =
      "data: " <>
        Jason.encode!(%{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [%{"text" => "ok"}]},
              "finishReason" => "STOP"
            }
          ],
          "usageMetadata" => %{
            "promptTokenCount" => 25_000,
            "cachedContentTokenCount" => 22_000,
            "candidatesTokenCount" => 120,
            "thoughtsTokenCount" => 30
          }
        }) <> "\n\n"

    transport = fn request ->
      request[:into].({:data, payload}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{text: "ok", input_tokens: 25_000, cached_input_tokens: 22_000, output_tokens: 150}} =
             Google.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-4-hydrogen",
               request: transport
             )

    assert_receive {:telemetry_turn,
                    %{input_tokens: 3_000, cache_read_tokens: 22_000, output_tokens: 150},
                    %{provider: "google", model: "gemini-4-hydrogen"}}
  end

  test "replaying multimodal function_call_output converts input_image data URLs to inlineData instead of raw JSON text" do
    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])
    png_bytes = <<0x89, "PNG\r\n", 0x1A, "\n", 1, 2, 3, 4>>
    b64 = Base.encode64(png_bytes)
    data_url = "data:image/png;base64,#{b64}"

    transcript = [
      %{role: "user", text: "inspect screenshot"},
      %{
        type: "function_call",
        call_id: "call_see_1",
        name: "elixir_repl",
        arguments: Jason.encode!(%{description: "see screenshot", code: ~s[Brood.see("a.png")]})
      },
      %{
        type: "function_call_output",
        call_id: "call_see_1",
        output: [
          %{type: "input_text", text: "{:ok, %{bytes: 12}}"},
          %{type: "input_image", image_url: data_url}
        ]
      },
      %{
        "type" => "function_call",
        "call_id" => "call_see_2",
        "name" => "elixir_repl",
        "arguments" => Jason.encode!(%{code: ~s[Brood.see("b.png")]})
      },
      %{
        "type" => "function_call_output",
        "call_id" => "call_see_2",
        "output" => [
          %{"type" => "input_text", "text" => "{:ok, %{bytes: 12}}"},
          %{"type" => "input_image", "image_url" => data_url}
        ]
      }
    ]

    assert {:ok, _} =
             Google.complete(
               transcript,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert_receive {:request, req}
    contents = req[:json][:contents]

    user_tool_turns =
      Enum.filter(contents, fn
        %{"role" => "user", "parts" => [%{"functionResponse" => _} | _]} -> true
        _ -> false
      end)

    assert length(user_tool_turns) == 2

    for %{"parts" => parts} <- user_tool_turns do
      assert [
               %{
                 "functionResponse" => %{
                   "name" => "elixir_repl",
                   "response" => %{"output" => "{:ok, %{bytes: 12}}"}
                 }
               },
               %{
                 "inlineData" => %{
                   "mimeType" => "image/png",
                   "data" => ^b64
                 }
               }
             ] = parts
    end

    GenServer.stop(repl)
  end

  test "Gemini sets model-aware maxOutputTokens while preserving explicit overrides and tool-free thinking omission" do
    parent = self()

    transport = fn request ->
      send(parent, {:req, request[:json]})
      request[:into].({:data, final_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    cases = [
      {"gemini-4-neon", [], 65_536, %{includeThoughts: true, thinkingLevel: "MEDIUM"}},
      {"gemini-4-hydrogen", [], 65_536, %{includeThoughts: true, thinkingLevel: "MEDIUM"}},
      {"gemini-4-argon", [], 32_768, %{includeThoughts: true, thinkingLevel: "MEDIUM"}},
      {"gemini-4-carbon", [], 32_768, %{includeThoughts: true, thinkingLevel: "MEDIUM"}},
      {"gemini-2.5-pro", [], 65_536, %{includeThoughts: true, thinkingBudget: 4_096}},
      {"gemini-2.5-flash-preview-tts", [], 16_384,
       %{includeThoughts: true, thinkingBudget: 4_096}},
      {"gemini-2.5-flash-live-preview", [], 16_384,
       %{includeThoughts: true, thinkingBudget: 4_096}},
      {"gemini-2.5-flash-native-audio-preview", [], 16_384,
       %{includeThoughts: true, thinkingBudget: 4_096}},
      {"gemini-2.0-flash", [], 16_384, nil},
      {"gemini-2.5-pro", [max_tokens: 2_048, effort: "high"], 2_048,
       %{includeThoughts: true, thinkingBudget: 2_047}},
      {"gemini-4-neon", [tools: []], 65_536, nil}
    ]

    for {model, extra_opts, expected_max, expected_thinking} <- cases do
      assert {:ok, %{text: "done"}} =
               Google.complete(
                 [%{role: "user", text: "hi"}],
                 repl,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 Keyword.merge([model: model, request: transport], extra_opts)
               )

      assert_receive {:req, body}
      assert body[:generationConfig][:maxOutputTokens] == expected_max, "model=#{model}"
      assert body[:generationConfig][:thinkingConfig] == expected_thinking, "model=#{model}"
    end

    GenServer.stop(repl)
  end

  test "Gemini recovers from thinking-only MAX_TOKENS with a steered compact second request" do
    parent = self()

    transport = fn request ->
      round = Process.get(:gemini_cap_round, 0)
      Process.put(:gemini_cap_round, round + 1)
      send(parent, {:req, round, request[:json]})

      payload =
        if round == 0 do
          thinking_only_max_tokens_sse()
        else
          final_sse()
        end

      request[:into].({:data, payload}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done", next_input: next_input, context_items: context_items}} =
             Google.complete(
               [%{role: "user", text: "do a large refactor"}],
               repl,
               &send(parent, {:delta, &1}),
               &send(parent, {:tool, &1}),
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert_receive {:req, 0, first_body}
    assert_receive {:req, 1, second_body}

    # Round 0 usage (including thinking tokens) is emitted before recovery.
    assert_receive {:tool,
                    %{
                      event: "metadata.updated",
                      metadata: %{input_tokens: 40, output_tokens: 16_384}
                    }}

    # Second request merges the one-request steering part cleanly into the user turn
    # without duplicating roles on the wire, and differs from round 0.
    assert second_body[:contents] != first_body[:contents]
    assert [%{"role" => "user", "parts" => parts}] = second_body[:contents]
    assert length(parts) == 2

    # Steering never leaks into context_items or next_input, and no retry event fires.
    refute_receive {:tool, %{event: "provider.retry"}}, 0
    refute_receive {:tool, %{event: "message.completed"}}, 0
    assert length(next_input) == 2
    assert Enum.all?(context_items, &(&1["role"] == "model"))

    GenServer.stop(repl)
  end

  test "Gemini recovers from partial-prose MAX_TOKENS by settling boundary prose and continuing" do
    parent = self()

    transport = fn request ->
      round = Process.get(:gemini_partial_cap_round, 0)
      Process.put(:gemini_partial_cap_round, round + 1)
      send(parent, {:req, round, request[:json]})

      payload =
        if round == 0 do
          partial_prose_max_tokens_sse("First half of the answer.")
        else
          final_sse()
        end

      request[:into].({:data, payload}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{
              text: "First half of the answer.done",
              committed_prefix: "First half of the answer.",
              next_input: next_input,
              context_items: context_items
            }} =
             Google.complete(
               [%{role: "user", text: "explain in full"}],
               repl,
               &send(parent, {:delta, &1}),
               &send(parent, {:tool, &1}),
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert_receive {:tool, %{event: "message.completed", text: "First half of the answer."}}
    assert_receive {:req, 1, second_body}

    # Wire continuation keeps only canonical assistant text (no incomplete thoughts)
    # followed by one-request user steering.
    assert [
             %{"role" => "user", "parts" => [%{"text" => "explain in full"}]},
             %{"role" => "model", "parts" => [%{"text" => "First half of the answer."}]},
             %{"role" => "user", "parts" => [%{"text" => steering}]}
           ] = second_body[:contents]

    assert is_binary(steering) and steering != ""

    refute Enum.any?(second_body[:contents], fn turn ->
             Enum.any?(turn["parts"], &Map.get(&1, "thought", false))
           end)

    # next_input and context_items contain both canonical model messages and zero steering.
    assert Enum.map(next_input, & &1["role"]) == ["user", "model", "model"]
    assert Enum.map(context_items, & &1["role"]) == ["model", "model"]

    GenServer.stop(repl)
  end

  test "Gemini stops after persistent MAX_TOKENS exhaustion and never executes truncated tool calls" do
    parent = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    transport = fn request ->
      Agent.update(counter, &(&1 + 1))
      request[:into].({:data, truncated_tool_max_tokens_sse()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, reason} =
             Google.complete(
               [%{role: "user", text: "run code"}],
               repl,
               fn _ -> :ok end,
               &send(parent, {:tool, &1}),
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert Agent.get(counter, & &1) == 2
    assert reason =~ "MAX_TOKENS"
    refute_receive {:tool, %{event: "tool.started"}}, 0

    GenServer.stop(repl)
  end

  test "Gemini preserves thoughtSignature on a tool round that follows a MAX_TOKENS recovery" do
    parent = self()

    transport = fn request ->
      round = Process.get(:gemini_cap_tool_round, 0)
      Process.put(:gemini_cap_tool_round, round + 1)
      send(parent, {:req, round, request[:json]})

      payload =
        case round do
          0 -> thinking_only_max_tokens_sse()
          1 -> tool_sse_with_thought_signature()
          _ -> final_sse()
        end

      request[:into].({:data, payload}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             Google.complete(
               [%{role: "user", text: "calculate 1 + 1"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               model: "gemini-4-neon",
               request: transport
             )

    assert_receive {:req, 2, third_body}

    # Round 2 (after the recovered tool round) echoes the thoughtSignature verbatim
    # and does not carry the one-request steering suffix.
    assert [
             %{"role" => "user", "parts" => [%{"text" => "calculate 1 + 1"}]},
             model_turn,
             _tool_res
           ] =
             third_body[:contents]

    assert Enum.any?(model_turn["parts"], fn part ->
             match?(%{"functionCall" => %{"name" => "elixir_repl"}}, part) and
               part["thoughtSignature"] == "sig-abc-123"
           end)

    GenServer.stop(repl)
  end

  defp thinking_only_max_tokens_sse do
    chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [%{"thought" => true, "text" => "long internal reasoning..."}]
            },
            "finishReason" => "MAX_TOKENS"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 40,
          "candidatesTokenCount" => 0,
          "thoughtsTokenCount" => 16_384
        }
      })

    "data: #{chunk}\n\n"
  end

  defp partial_prose_max_tokens_sse(text) do
    chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [
                %{"thought" => true, "text" => "thinking before truncation"},
                %{"text" => text}
              ]
            },
            "finishReason" => "MAX_TOKENS"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 50,
          "candidatesTokenCount" => 120,
          "thoughtsTokenCount" => 200
        }
      })

    "data: #{chunk}\n\n"
  end

  defp truncated_tool_max_tokens_sse do
    chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{
              "role" => "model",
              "parts" => [
                %{
                  "functionCall" => %{
                    "id" => "call_trunc",
                    "name" => "elixir_repl",
                    "args" => %{"code" => "raise :should_never_run"}
                  }
                }
              ]
            },
            "finishReason" => "MAX_TOKENS"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 30,
          "candidatesTokenCount" => 100
        }
      })

    "data: #{chunk}\n\n"
  end

  defp safety_sse do
    chunk =
      Jason.encode!(%{
        "candidates" => [
          %{
            "finishReason" => "SAFETY"
          }
        ]
      })

    "data: #{chunk}\n\n"
  end
end
