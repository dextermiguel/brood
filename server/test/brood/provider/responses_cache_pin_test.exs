defmodule Brood.Server.Provider.ResponsesCachePinTest do
  @moduledoc """
  xAI and OpenRouter cache hits depend on a stable conversation pin: the same
  agent must keep landing on the same cache-warm server across tool rounds.
  xAI wants `x-grok-conv-id` (and the Responses `prompt_cache_key`); OpenRouter
  wants `x-session-id` so sticky routing activates before the first cache hit.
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
      Path.join(System.tmp_dir!(), "brood-cache-pin-#{System.unique_integer([:positive])}")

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

  test "xAI pins x-grok-conv-id and prompt_cache_key to the agent" do
    request = capture_request(&XAI.complete/6, agent_id: "xai-agent-1")

    assert request[:json][:prompt_cache_key] == "brood-xai-agent-1"
    assert {"x-grok-conv-id", "brood-xai-agent-1"} in request[:headers]
    refute header?(request, "x-session-id")
  end

  test "OpenRouter pins x-session-id and prompt_cache_key to the agent" do
    request = capture_request(&OpenRouter.complete/6, agent_id: "or-agent-1")

    assert request[:json][:prompt_cache_key] == "brood-or-agent-1"
    assert {"x-session-id", "brood-or-agent-1"} in request[:headers]
    refute header?(request, "x-grok-conv-id")
  end

  test "the pin stays stable across tool-loop rounds for the same agent" do
    requests = capture_rounds(&XAI.complete/6, agent_id: "stable-agent")

    assert length(requests) == 2

    pins =
      Enum.map(requests, fn request ->
        {header(request, "x-grok-conv-id"), request[:json][:prompt_cache_key]}
      end)

    assert pins == [
             {"brood-stable-agent", "brood-stable-agent"},
             {"brood-stable-agent", "brood-stable-agent"}
           ]
  end

  test "OpenRouter keeps the same session header on every tool-loop round" do
    requests = capture_rounds(&OpenRouter.complete/6, agent_id: "or-stable")

    assert Enum.map(requests, &header(&1, "x-session-id")) == [
             "brood-or-stable",
             "brood-or-stable"
           ]
  end

  test "different agents receive different pins" do
    first = capture_request(&XAI.complete/6, agent_id: "agent-a")
    second = capture_request(&XAI.complete/6, agent_id: "agent-b")

    assert header(first, "x-grok-conv-id") == "brood-agent-a"
    assert header(second, "x-grok-conv-id") == "brood-agent-b"
    refute header(first, "x-grok-conv-id") == header(second, "x-grok-conv-id")
  end

  test "blank or missing agent ids send no pin" do
    missing = capture_request(&XAI.complete/6, [])
    blank = capture_request(&OpenRouter.complete/6, agent_id: "")

    refute Map.has_key?(missing[:json], :prompt_cache_key)
    refute header?(missing, "x-grok-conv-id")
    refute header?(missing, "x-session-id")

    refute Map.has_key?(blank[:json], :prompt_cache_key)
    refute header?(blank, "x-session-id")
  end

  test "a classifier namespace does not share the conversation pin" do
    conversation = capture_request(&XAI.complete/6, agent_id: "shared-agent")

    classifier =
      capture_request(&XAI.complete/6,
        agent_id: "shared-agent",
        cache_namespace: "classifier"
      )

    compact =
      capture_request(&OpenRouter.complete/6,
        agent_id: "shared-agent",
        cache_namespace: "compact"
      )

    assert header(conversation, "x-grok-conv-id") == "brood-shared-agent"
    assert conversation[:json][:prompt_cache_key] == "brood-shared-agent"

    assert header(classifier, "x-grok-conv-id") == "brood-shared-agent-classifier"
    assert classifier[:json][:prompt_cache_key] == "brood-shared-agent-classifier"

    assert header(compact, "x-session-id") == "brood-shared-agent-compact"
    assert compact[:json][:prompt_cache_key] == "brood-shared-agent-compact"
    refute header(compact, "x-session-id") == header(conversation, "x-grok-conv-id")
  end

  test "OpenAI keeps the body cache key but does not send vendor pin headers" do
    request = capture_request(&OpenAI.complete/6, agent_id: "openai-agent")

    assert request[:json][:prompt_cache_key] == "brood-openai-agent"
    refute header?(request, "x-session-id")
    refute header?(request, "x-grok-conv-id")
  end

  defp capture_request(complete, opts) do
    [request] = capture_rounds(complete, opts, rounds: 1)
    request
  end

  defp capture_rounds(complete, opts, extra \\ []) do
    test_pid = self()
    rounds = Keyword.get(extra, :rounds, 2)
    Process.delete(:cache_pin_round)

    transport = fn request ->
      send(test_pid, {:pin_request, request})
      seen = Process.get(:cache_pin_round, 0)
      Process.put(:cache_pin_round, seen + 1)

      body =
        if rounds > 1 and seen == 0 do
          tool_response()
        else
          final_response()
        end

      request[:into].({:data, body}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "done"}} =
             complete.(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               Keyword.merge(opts, request: transport)
             )

    GenServer.stop(repl)

    for _ <- 1..rounds do
      assert_receive {:pin_request, request}
      request
    end
  end

  defp header(request, name) do
    case List.keyfind(request[:headers] || [], name, 0) do
      {^name, value} -> value
      nil -> nil
    end
  end

  defp header?(request, name), do: not is_nil(header(request, name))

  defp tool_response do
    ~s(data: {"type":"response.completed","response":{"model":"test","usage":{"input_tokens":1},"output":[{"type":"function_call","name":"elixir_repl","call_id":"call_1","arguments":"{\\"code\\":\\"1 + 1\\"}"}]}}\n\n)
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"done"}\n\ndata: {"type":"response.completed","response":{"model":"test","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"done"}]}]}}\n\n)
  end
end
