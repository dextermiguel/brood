defmodule Brood.Server.ProviderTurnTelemetryTest do
  @moduledoc """
  The cache split is the whole point of the provider turn event: `input_tokens/1`
  in the Claude Code provider sums the three input counters into one number for
  the context meter, and the Responses family folds cached tokens *inside*
  `input_tokens`. Neither shape can answer "is the cache working", so these
  tests pin the split that the telemetry event reports.
  """
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Anthropic, OpenAI}

  setup do
    previous = %{
      "ANTHROPIC_API_KEY" => System.get_env("ANTHROPIC_API_KEY"),
      "OPENAI_API_KEY" => System.get_env("OPENAI_API_KEY"),
      "BROOD_STATE_DIR" => System.get_env("BROOD_STATE_DIR")
    }

    state = Path.join(System.tmp_dir!(), "turn-telemetry-#{System.unique_integer([:positive])}")
    System.put_env("ANTHROPIC_API_KEY", "test-key")
    System.put_env("OPENAI_API_KEY", "test-key")
    System.put_env("BROOD_STATE_DIR", state)

    # Provider requests run inline in the test process, so pinning the emitter
    # keeps a turn emitted by anything else (notably a conversation task left
    # running by an earlier test) out of these assertions.
    handler = Brood.TelemetryProbe.attach([[:brood, :provider, :turn]])

    on_exit(fn ->
      Enum.each(previous, fn
        {"BROOD_STATE_DIR", nil} ->
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

        {key, nil} ->
          System.delete_env(key)

        {key, value} ->
          System.put_env(key, value)
      end)

      File.rm_rf(state)
    end)

    %{handler: handler, turns: [:brood, :provider, :turn]}
  end

  defp transport(body) do
    fn request ->
      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end
  end

  test "an anthropic turn reports cache reads and writes beside fresh input", %{turns: turns} do
    provider = self()

    sse =
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n) <>
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"done"}}\n\n) <>
        ~s(event: message_delta\ndata: {"type":"message_delta","usage":{"input_tokens":120,"output_tokens":40,"cache_read_input_tokens":9000,"cache_creation_input_tokens":300},"delta":{"stop_reason":"end_turn"}}\n\n)

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, result} =
             Anthropic.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport(sse),
               model: "claude-sonnet-5"
             )

    assert result.text == "done"
    assert is_integer(result.ttft_ms)
    assert is_integer(result.duration_ms)

    assert_receive {:telemetry, ^turns, measurements, metadata, ^provider}, 2_000
    assert metadata == %{provider: "anthropic", model: "claude-sonnet-5"}
    assert measurements.input_tokens == 120
    assert measurements.cache_read_tokens == 9_000
    assert measurements.cache_creation_tokens == 300
    assert measurements.output_tokens == 40
    assert is_integer(measurements.ttft_ms)
    assert is_integer(measurements.duration_ms)
    assert measurements.duration_ms >= measurements.ttft_ms

    # Exactly one event per settled HTTP round: the Loop calls the metadata
    # builder more than once for some rounds, which would double-count.
    refute_receive {:telemetry, ^turns, _, _, ^provider}, 100
  end

  test "a responses turn separates cached tokens out of the reported input", %{turns: turns} do
    provider = self()

    completed =
      Jason.encode!(%{
        "type" => "response.completed",
        "response" => %{
          "model" => "gpt-5.2",
          "usage" => %{
            "input_tokens" => 2048,
            "input_tokens_details" => %{"cached_tokens" => 1024},
            "output_tokens" => 64
          },
          "output" => [
            %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "done"}]}
          ]
        }
      })

    body = "data: " <> completed <> "\n\n"

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{input_tokens: 2048, cached_input_tokens: 1024}} =
             OpenAI.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport(body)
             )

    assert_receive {:telemetry, ^turns, measurements, metadata, ^provider}, 2_000
    assert metadata.provider == "openai"
    assert metadata.model == "gpt-5.2"
    # 2048 reported input includes the 1024 cached tokens; the event reports
    # the fresh remainder so input + cache_read stays "billed input".
    assert measurements.input_tokens == 1024
    assert measurements.cache_read_tokens == 1024
    assert measurements.cache_creation_tokens == 0
    assert measurements.output_tokens == 64
    # Completed-only fixtures never stream a text delta, so TTFT stays absent.
    assert measurements.ttft_ms == nil
    assert is_integer(measurements.duration_ms)
  end

  test "a turn with no cache usage reports zeros rather than crashing", %{turns: turns} do
    provider = self()

    completed =
      Jason.encode!(%{
        "type" => "response.completed",
        "response" => %{
          "model" => "gpt-5.2",
          "usage" => %{"input_tokens" => 40},
          "output" => [
            %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "done"}]}
          ]
        }
      })

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, _} =
             OpenAI.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport("data: " <> completed <> "\n\n")
             )

    assert_receive {:telemetry, ^turns, measurements, _metadata, ^provider}, 2_000
    assert measurements.input_tokens == 40
    assert measurements.cache_read_tokens == 0
    assert measurements.output_tokens == 0
    assert measurements.ttft_ms == nil
    assert is_integer(measurements.duration_ms)
  end

  test "a responses turn with an output-text delta reports ttft_ms", %{turns: turns} do
    provider = self()

    body =
      ~s(data: {"type":"response.output_text.delta","delta":"done"}\n\ndata: {"type":"response.completed","response":{"model":"gpt-5.2","usage":{"input_tokens":2,"output_tokens":4},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, result} =
             OpenAI.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport(body)
             )

    assert is_integer(result.ttft_ms)
    assert is_integer(result.duration_ms)

    assert_receive {:telemetry, ^turns, measurements, _metadata, ^provider}, 2_000
    assert measurements.output_tokens == 4
    assert is_integer(measurements.ttft_ms)
    assert is_integer(measurements.duration_ms)
    assert measurements.duration_ms >= measurements.ttft_ms
  end

  # The reported failure: a turn emitted by work an earlier test left running
  # (its provider was "xai", which no test in this file ever sends) landed in
  # this file's receive window and satisfied a bare `refute_receive`, so the
  # suite failed at some seeds and passed at others. Reproduced deterministically
  # here by emitting from a foreign process.
  test "a turn emitted by another process cannot satisfy this test's assertions", %{turns: turns} do
    provider = self()

    foreign =
      spawn(fn ->
        :telemetry.execute(
          [:brood, :provider, :turn],
          %{
            input_tokens: 9_449,
            cache_read_tokens: 512,
            cache_creation_tokens: 0,
            output_tokens: 56
          },
          %{provider: "xai", model: "grok-4.5"}
        )
      end)

    # The probe does observe it - it is scoping, not filtering by luck.
    assert_receive {:telemetry, ^turns, _measurements, %{provider: "xai"}, ^foreign}, 2_000

    # ...and it can neither satisfy a wait for this test's own turn nor trip
    # the "exactly one event per settled round" check.
    refute_receive {:telemetry, ^turns, _measurements, _metadata, ^provider}, 100
  end

  # Handlers are global, so one that outlives its test keeps forwarding into a
  # dead mailbox forever and leaks a handler per test. Every earlier test in
  # this file has already finished, so exactly one probe - this test's - may be
  # attached.
  test "each test's probe is detached when that test ends", %{handler: handler} do
    assert Brood.TelemetryProbe.attached?(handler)

    live =
      :telemetry.list_handlers([])
      |> Enum.map(& &1.id)
      |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "brood-telemetry-probe-")))
      |> Enum.uniq()

    assert live == [handler]
  end
end
