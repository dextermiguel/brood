defmodule Brood.Server.Provider.ResponsesTerminationTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, OpenAI}

  setup do
    previous_key = System.get_env("OPENAI_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")

    state =
      Path.join(System.tmp_dir!(), "brood-responses-term-#{System.unique_integer([:positive])}")

    System.put_env("OPENAI_API_KEY", "test-api-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_key,
        do: System.put_env("OPENAI_API_KEY", previous_key),
        else: System.delete_env("OPENAI_API_KEY")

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

  # Drives a scripted sequence of SSE payloads through the real adapter and
  # reports how many wire rounds it took, which is what distinguishes a
  # deterministic stop from a retried transient one.
  defp complete(chunks) do
    {:ok, remaining} = Agent.start_link(fn -> chunks end)
    {:ok, requests} = Agent.start_link(fn -> 0 end)

    transport = fn request ->
      Agent.update(requests, &(&1 + 1))

      chunk =
        Agent.get_and_update(remaining, fn
          [chunk | rest] -> {chunk, rest}
          [] -> {nil, []}
        end)

      request[:into].({:data, chunk || ""}, {nil, %Req.Response{status: 200}})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    result =
      OpenAI.complete(
        [%{role: "user", text: "go"}],
        repl,
        fn _delta -> :ok end,
        fn _event -> :ok end,
        fn -> [] end,
        request: transport
      )

    {result, Agent.get(requests, & &1)}
  end

  defp sse(events), do: Enum.map_join(events, "", &("data: " <> Jason.encode!(&1) <> "\n\n"))

  defp completed(output) do
    %{
      "type" => "response.completed",
      "response" => %{"model" => "gpt-5.2", "usage" => %{"input_tokens" => 1}, "output" => output}
    }
  end

  defp reasoning_only, do: sse([completed([%{"type" => "reasoning", "summary" => []}])])

  defp text_round(text) do
    sse([
      %{"type" => "response.output_text.delta", "delta" => text},
      completed([
        %{"type" => "message", "content" => [%{"type" => "output_text", "text" => text}]}
      ])
    ])
  end

  test "an adapter can refresh a rejected credential and retry once" do
    {:ok, credential} = Agent.start_link(fn -> %{access_token: "stale"} end)
    {:ok, requests} = Agent.start_link(fn -> [] end)
    test_pid = self()

    config = %{
      name: "Test Responses",
      provider_id: "openai",
      endpoint: "https://example.test/responses",
      default_model: "test-model",
      credential: fn -> {:ok, Agent.get(credential, & &1)} end,
      refresh_credential: fn %{access_token: "stale"} ->
        Agent.update(credential, fn _ -> %{access_token: "fresh"} end)
        send(test_pid, :credential_refreshed)
        :ok
      end,
      headers: fn %{access_token: token} -> [{"authorization", "Bearer #{token}"}] end,
      payload_extras: fn _opts -> %{} end
    }

    transport = fn request ->
      authorization = request[:headers] |> Map.new() |> Map.fetch!("authorization")
      Agent.update(requests, &(&1 ++ [authorization]))

      case authorization do
        "Bearer stale" ->
          {:ok, %{status: 401, body: %{"error" => "expired"}}}

        "Bearer fresh" ->
          request[:into].(
            {:data, text_round("recovered")},
            {nil, %Req.Response{status: 200}}
          )

          {:ok, %{status: 200}}
      end
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "recovered"}} =
             Brood.Server.Provider.Responses.complete(
               config,
               [%{role: "user", text: "go"}],
               repl,
               fn _delta -> :ok end,
               fn _event -> :ok end,
               fn -> [] end,
               request: transport,
               tools: []
             )

    assert_receive :credential_refreshed
    assert Agent.get(requests, & &1) == ["Bearer stale", "Bearer fresh"]
  end

  test "a streamed refusal ends the run on the first round and carries its prose" do
    refusal =
      sse([
        %{"type" => "response.refusal.done", "refusal" => "I can't help with that."},
        completed([%{"type" => "message", "content" => [%{"type" => "refusal"}]}])
      ])

    # Two rounds are scripted, but a refusal must consume only the first: the
    # identical payload would re-trip the same safeguard.
    {{:error, reason}, requests} = complete([refusal, text_round("recovered")])

    assert requests == 1
    assert reason =~ "refused"
    assert reason =~ "I can't help with that."
    refute reason =~ "returned no text"
  end

  test "a refusal content part in the completed output is read as a refusal" do
    refusal =
      sse([
        completed([
          %{
            "type" => "message",
            "content" => [%{"type" => "refusal", "refusal" => "policy stop"}]
          }
        ])
      ])

    {{:error, reason}, requests} = complete([refusal, text_round("recovered")])

    assert requests == 1
    assert reason =~ "refused"
    assert reason =~ "policy stop"
  end

  test "each Responses provider names itself in its own refusal" do
    refusal =
      sse([completed([%{"type" => "message", "content" => [%{"type" => "refusal"}]}])])

    {{:error, reason}, 1} = complete([refusal])
    assert reason =~ "OpenAI"
  end

  test "a content filter stop is surfaced and never retried" do
    filtered =
      sse([
        %{
          "type" => "response.incomplete",
          "response" => %{
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "content_filter"}
          }
        }
      ])

    {{:error, reason}, requests} = complete([filtered, text_round("recovered")])

    assert requests == 1
    assert reason =~ "content_filter"
  end

  test "an empty round with no native signal keeps its single retry" do
    {{:ok, %{text: "recovered"}}, requests} =
      complete([reasoning_only(), text_round("recovered")])

    assert requests == 2
  end

  test "a persistently empty round still fails as an unknown-cause empty round" do
    {{:error, reason}, requests} = complete([reasoning_only(), reasoning_only()])

    assert requests == 2
    assert reason =~ "returned no text"
    assert reason =~ "reasoning"
  end

  test "max_output_tokens without text recovers on the steered second request" do
    capped =
      sse([
        %{
          "type" => "response.incomplete",
          "response" => %{
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "max_output_tokens"},
            "usage" => %{"input_tokens" => 20, "output_tokens" => 100},
            "output" => [%{"type" => "reasoning", "summary" => []}]
          }
        }
      ])

    {{:ok, %{text: "recovered", next_input: next_input}}, requests} =
      complete([capped, text_round("recovered")])

    assert requests == 2
    assert length(next_input) == 2
  end

  test "max_output_tokens with partial prose settles the draft, continues, and ignores incomplete tool calls" do
    parent = self()

    capped_partial =
      sse([
        %{"type" => "response.output_text.delta", "delta" => "Part one."},
        %{
          "type" => "response.incomplete",
          "response" => %{
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "max_output_tokens"},
            "usage" => %{"input_tokens" => 25, "output_tokens" => 90},
            "output" => [
              %{
                "type" => "message",
                "status" => "incomplete",
                "content" => [%{"type" => "output_text", "text" => "Part one."}]
              },
              %{
                "type" => "function_call",
                "status" => "incomplete",
                "call_id" => "call_trunc",
                "name" => "elixir_repl",
                "arguments" => ~s({"code":"raise :nope)
              }
            ]
          }
        }
      ])

    {:ok, remaining} = Agent.start_link(fn -> [capped_partial, text_round("Part two.")] end)

    transport = fn request ->
      send(parent, {:resp_req, request[:json]})

      chunk =
        Agent.get_and_update(remaining, fn
          [c | rest] -> {c, rest}
          [] -> {nil, []}
        end)

      request[:into].({:data, chunk || ""}, {nil, %Req.Response{status: 200}})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok,
            %{text: "Part one.Part two.", committed_prefix: "Part one.", next_input: next_input}} =
             OpenAI.complete(
               [%{role: "user", text: "go"}],
               repl,
               fn _ -> :ok end,
               &send(parent, {:tool, &1}),
               fn -> [] end,
               request: transport
             )

    refute_receive {:tool, %{event: "tool.started"}}, 0
    assert_receive {:tool, %{event: "message.completed", text: "Part one."}}
    assert_receive {:resp_req, _first}
    assert_receive {:resp_req, second}

    assert Enum.any?(second[:input], &(&1[:role] == "assistant"))
    refute Enum.any?(second[:input], &(&1["type"] == "function_call"))
    # Steering does not leak into next_input.
    assert Enum.count(next_input, &(&1[:role] == "user" or &1["role"] == "user")) == 1
    GenServer.stop(repl)
  end

  test "persistent max_output_tokens exhausts after two requests and preserves refusal precedence" do
    capped =
      sse([
        %{
          "type" => "response.incomplete",
          "response" => %{
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "max_output_tokens"},
            "output" => []
          }
        }
      ])

    {{:error, reason}, requests} = complete([capped, capped, text_round("too late")])
    assert requests == 2
    assert reason =~ "max_output_tokens"

    refusal_and_cap =
      sse([
        %{"type" => "response.refusal.done", "refusal" => "Cannot comply."},
        %{
          "type" => "response.incomplete",
          "response" => %{
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "max_output_tokens"},
            "output" => [
              %{
                "type" => "message",
                "content" => [%{"type" => "refusal", "refusal" => "Cannot comply."}]
              }
            ]
          }
        }
      ])

    {{:error, refusal_reason}, refusal_requests} =
      complete([refusal_and_cap, text_round("never")])

    assert refusal_requests == 1
    assert refusal_reason =~ "refused"
    assert refusal_reason =~ "Cannot comply."
  end
end
