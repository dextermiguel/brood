defmodule Brood.Server.ProviderTimeoutRetryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Conversation, Google, Local}
  alias Brood.Server.Conversation.Messages

  setup do
    previous_gemini = System.get_env("GEMINI_API_KEY")
    previous_state = System.get_env("BROOD_STATE_DIR")

    state =
      Path.join(System.tmp_dir!(), "brood-timeout-retry-#{System.unique_integer([:positive])}")

    System.put_env("GEMINI_API_KEY", "test-gemini-key")
    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous_gemini,
        do: System.put_env("GEMINI_API_KEY", previous_gemini),
        else: System.delete_env("GEMINI_API_KEY")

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

  test "cloud provider retries a pre-first-byte timeout, emits a retry notice, and succeeds" do
    test_pid = self()
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    {:ok, repl} = AgentRepl.start_link([])

    transport = fn request ->
      attempt = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)

      if attempt == 1 do
        {:error, %Req.TransportError{reason: :timeout}}
      else
        request[:into].({:data, gemini_final_sse("recovered after timeout")}, {nil, nil})
        {:ok, %{status: 200}}
      end
    end

    assert {:ok, %{text: "recovered after timeout"}} =
             Google.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn event -> send(test_pid, {:tool_event, event}) end,
               fn -> [] end,
               request: transport
             )

    assert Agent.get(counter, & &1) == 2

    assert_received {:tool_event,
                     %{event: "provider.retry", attempt: 1, max_attempts: 4, text: text}}

    assert text =~ "Google AI Studio timed out (attempt 1/4)"
  end

  test "Conversation persists and broadcasts provider.retry notices as non-replayable system messages" do
    test_pid = self()

    inference = fn _messages, _on_delta, on_tool ->
      on_tool.(%{
        event: "provider.retry",
        provider: "Google AI Studio",
        attempt: 1,
        max_attempts: 4,
        reason: "timed out",
        text: "↻ Google AI Studio timed out (attempt 1/4) — retrying…"
      })

      {:ok, %{text: "done"}}
    end

    {:ok, conv} =
      Conversation.start_link(
        agent_id: "retry-notice-#{System.unique_integer([:positive])}",
        store?: false,
        inference: inference
      )

    :ok = Conversation.subscribe(test_pid, conv)
    assert {:ok, _} = Conversation.submit("hello", conv)

    assert_receive {:conversation_event,
                    %{
                      event: "message.created",
                      message: %{
                        role: "system",
                        text: "↻ Google AI Studio timed out (attempt 1/4) — retrying…"
                      }
                    }},
                   2_000

    assert_receive {:conversation_event, %{event: "assistant.completed"}}, 2_000

    snapshot = Conversation.snapshot(conv)
    assert Enum.any?(snapshot.messages, &(&1.role == "system" and &1.text =~ "timed out"))
    refute Enum.any?(Messages.replayable(snapshot.messages), &(&1[:role] == "system"))
  end

  test "cloud provider does not retry a mid-stream timeout after output has started" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    {:ok, repl} = AgentRepl.start_link([])

    transport = fn request ->
      Agent.update(counter, &(&1 + 1))
      request[:into].({:data, gemini_partial_sse("partial ")}, {nil, nil})
      {:error, %Req.TransportError{reason: :timeout}}
    end

    assert {:error, msg} =
             Google.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert msg =~ "failed after 1 attempts: timeout"
    assert Agent.get(counter, & &1) == 1
  end

  test "local provider (llamacpp) does not retry pre-first-byte timeouts" do
    prev_host = System.get_env("LLAMA_CPP_HOST")
    System.put_env("LLAMA_CPP_HOST", "http://127.0.0.1:8080")

    on_exit(fn ->
      if prev_host,
        do: System.put_env("LLAMA_CPP_HOST", prev_host),
        else: System.delete_env("LLAMA_CPP_HOST")
    end)

    {:ok, counter} = Agent.start_link(fn -> 0 end)
    {:ok, repl} = AgentRepl.start_link([])

    transport = fn _request ->
      Agent.update(counter, &(&1 + 1))
      {:error, %Req.TransportError{reason: :timeout}}
    end

    assert {:error, msg} =
             Local.complete(
               "llamacpp",
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport
             )

    assert msg =~ "failed after 1 attempts: timeout"
    assert Agent.get(counter, & &1) == 1
  end

  defp gemini_partial_sse(text) do
    "data: " <>
      Jason.encode!(%{
        "candidates" => [
          %{"content" => %{"role" => "model", "parts" => [%{"text" => text}]}}
        ]
      }) <> "

"
  end

  defp gemini_final_sse(text) do
    "data: " <>
      Jason.encode!(%{
        "candidates" => [
          %{
            "content" => %{"role" => "model", "parts" => [%{"text" => text}]},
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{"promptTokenCount" => 10, "candidatesTokenCount" => 4}
      }) <> "

"
  end
end
