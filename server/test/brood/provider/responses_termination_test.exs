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
end
