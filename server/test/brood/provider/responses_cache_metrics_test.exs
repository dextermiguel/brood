defmodule Brood.Server.Provider.ResponsesCacheMetricsTest do
  @moduledoc """
  Cached prompt tokens must reach conversation metadata for every Responses
  provider, so the client can show a cache hit rate instead of guessing.

  The stubbed usage envelopes mirror payloads observed live on 2026-08-10:
  OpenRouter and xAI both report `usage.input_tokens_details.cached_tokens`
  on /v1/responses, and OpenRouter's usage-accounting docs name the same
  counter `prompt_tokens_details.cached_tokens` on the chat-completions shape.
  """
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, OpenAI, OpenRouter, XAI}

  setup do
    previous = %{
      "OPENAI_API_KEY" => System.get_env("OPENAI_API_KEY"),
      "OPENROUTER_API_KEY" => System.get_env("OPENROUTER_API_KEY"),
      "XAI_API_KEY" => System.get_env("XAI_API_KEY"),
      "BROOD_STATE_DIR" => System.get_env("BROOD_STATE_DIR")
    }

    state =
      Path.join(System.tmp_dir!(), "brood-cache-metrics-#{System.unique_integer([:positive])}")

    System.put_env("OPENAI_API_KEY", "test-openai-key")
    System.put_env("OPENROUTER_API_KEY", "test-openrouter-key")
    System.put_env("XAI_API_KEY", "test-xai-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} when key == "BROOD_STATE_DIR" ->
          System.put_env(key, Application.fetch_env!(:brood_server, :test_state_dir))

        {key, nil} ->
          System.delete_env(key)

        {key, value} ->
          System.put_env(key, value)
      end)

      File.rm_rf(state)
    end)

    :ok
  end

  defp stream(model, usage) do
    completed =
      Jason.encode!(%{
        "type" => "response.completed",
        "response" => %{
          "model" => model,
          "usage" => usage,
          "output" => [
            %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "done"}]}
          ]
        }
      })

    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"done\"}\n\n" <>
      "data: " <> completed <> "\n\n"
  end

  defp transport(body) do
    fn request ->
      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end
  end

  defp run(complete, body) do
    {:ok, repl} = AgentRepl.start_link([])

    complete.(
      [%{role: "user", text: "hi"}],
      repl,
      fn _delta -> :ok end,
      fn _event -> :ok end,
      fn -> [] end,
      request: transport(body)
    )
  end

  test "openrouter reports cached input tokens from input_tokens_details" do
    body =
      stream("deepseek/deepseek-v4-flash-0731", %{
        "input_tokens" => 6597,
        "input_tokens_details" => %{"cached_tokens" => 6596},
        "output_tokens" => 12
      })

    assert {:ok, %{input_tokens: 6597, cached_input_tokens: 6596}} =
             run(&OpenRouter.complete/6, body)
  end

  test "openrouter falls back to the chat-style prompt_tokens_details spelling" do
    body =
      stream("deepseek/deepseek-v4-flash-0731", %{
        "input_tokens" => 10_339,
        "prompt_tokens_details" => %{"cached_tokens" => 10_318, "cache_write_tokens" => 0}
      })

    assert {:ok, %{cached_input_tokens: 10_318}} = run(&OpenRouter.complete/6, body)
  end

  test "openai reports cached input tokens" do
    body =
      stream("gpt-5.2", %{
        "input_tokens" => 2048,
        "input_tokens_details" => %{"cached_tokens" => 1024}
      })

    assert {:ok, %{input_tokens: 2048, cached_input_tokens: 1024}} = run(&OpenAI.complete/6, body)
  end

  test "xai reports cached input tokens" do
    body =
      stream("grok-4-1-fast-reasoning", %{
        "input_tokens" => 6687,
        "input_tokens_details" => %{"cached_tokens" => 128},
        "output_tokens_details" => %{"reasoning_tokens" => 0}
      })

    assert {:ok, %{input_tokens: 6687, cached_input_tokens: 128}} = run(&XAI.complete/6, body)
  end

  test "a cache miss reports zero rather than nil" do
    body = stream("openai/gpt-5.2", %{"input_tokens" => 40, "input_tokens_details" => %{}})

    assert {:ok, %{cached_input_tokens: 0}} = run(&OpenRouter.complete/6, body)
  end

  # Metadata is persisted through an allowlist in ConversationStore, so a new
  # key that is not registered there silently vanishes on restart.
  test "cached input tokens survive a conversation process restart" do
    inference = fn _ ->
      {:ok, %{text: "done", input_tokens: 6597, cached_input_tokens: 6596}}
    end

    {:ok, conversation} =
      Brood.Server.Conversation.start_link(
        name: nil,
        agent_id: "cache-metrics-agent",
        inference: inference
      )

    assert {:ok, %{status: "running"}} = Brood.Server.Conversation.submit("hello", conversation)

    assert eventually(fn ->
             Brood.Server.Conversation.snapshot(conversation).status == "idle"
           end)

    assert Brood.Server.Conversation.snapshot(conversation).cached_input_tokens == 6596

    :ok = GenServer.stop(conversation)

    {:ok, restored} =
      Brood.Server.Conversation.start_link(
        name: nil,
        agent_id: "cache-metrics-agent",
        inference: inference
      )

    assert Brood.Server.Conversation.snapshot(restored).cached_input_tokens == 6596
    :ok = GenServer.stop(restored)
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts <= 0 -> false
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  test "usage without any details still reports zero" do
    body = stream("openai/gpt-5.2", %{"input_tokens" => 40})

    assert {:ok, %{cached_input_tokens: 0}} = run(&OpenRouter.complete/6, body)
  end
end
