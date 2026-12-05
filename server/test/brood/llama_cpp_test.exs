defmodule Brood.Server.LlamaCppTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Credentials, LlamaCpp}
  alias Brood.Server.Provider.Router

  setup do
    state =
      Path.join(System.tmp_dir!(), "brood-llamacpp-#{System.unique_integer([:positive])}")

    previous =
      Map.take(System.get_env(), [
        "BROOD_STATE_DIR",
        "LLAMA_CPP_HOST",
        "OLLAMA_HOST",
        "HOME",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "FIREWORKS_API_KEY",
        "GROK_HOME",
        "CODEX_HOME",
        "CLAUDE_CONFIG_DIR",
        "MUSE_AUTH_PATH",
        "ANTIGRAVITY_HOME",
        "GEMINI_API_KEY",
        "VERTEX_API_KEY",
        "META_API_KEY"
      ])

    File.mkdir_p!(state)
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("GROK_HOME", Path.join(state, "grok-home"))
    System.put_env("CODEX_HOME", Path.join(state, "codex-home"))
    System.put_env("CLAUDE_CONFIG_DIR", Path.join(state, "claude-config"))
    System.put_env("MUSE_AUTH_PATH", Path.join(state, "muse-auth.json"))
    System.put_env("ANTIGRAVITY_HOME", Path.join(state, "antigravity-home"))

    Enum.each(
      [
        "LLAMA_CPP_HOST",
        "OLLAMA_HOST",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "FIREWORKS_API_KEY",
        "GEMINI_API_KEY",
        "VERTEX_API_KEY",
        "META_API_KEY"
      ],
      &System.delete_env/1
    )

    Router.clear_remembered_limits()

    on_exit(fn ->
      Router.clear_remembered_limits()
      File.rm_rf(state)

      Enum.each(
        [
          "BROOD_STATE_DIR",
          "LLAMA_CPP_HOST",
          "OLLAMA_HOST",
          "OPENAI_API_KEY",
          "ANTHROPIC_API_KEY",
          "ZAI_API_KEY",
          "TINFOIL_API_KEY",
          "XAI_API_KEY",
          "OPENROUTER_API_KEY",
          "FIREWORKS_API_KEY",
          "GEMINI_API_KEY",
          "VERTEX_API_KEY",
          "META_API_KEY",
          "GROK_HOME",
          "CODEX_HOME",
          "CLAUDE_CONFIG_DIR",
          "MUSE_AUTH_PATH",
          "ANTIGRAVITY_HOME"
        ],
        &System.delete_env/1
      )

      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    :ok
  end

  test "configure probes /v1/models and stores the host" do
    transport = fn request ->
      assert request[:url] == "http://127.0.0.1:8081/v1/models"

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{
               "id" => "Qwen2.5-Coder-14B",
               "meta" => %{"n_ctx" => 98_304, "n_ctx_train" => 262_144}
             }
           ]
         }
       }}
    end

    assert {:ok, %{host: host, default_model: "Qwen2.5-Coder-14B", models: [model]}} =
             LlamaCpp.configure("http://127.0.0.1:8081", request: transport)

    assert host == "http://127.0.0.1:8081"
    # llama.cpp reports both the context allocated by this server and the
    # model's larger training window. Brood must budget against what the live
    # server can accept, not what the weights could support in another launch.
    assert model.context_limit == 98_304
    assert model.hint =~ "llama.cpp"
    assert %{provider: "llamacpp", model: "Qwen2.5-Coder-14B"} = LlamaCpp.default_selection()
    assert %{provider: "llamacpp", model: "Qwen2.5-Coder-14B"} = Router.default_model()

    assert Router.context_limit("llamacpp", "Qwen2.5-Coder-14B") == 98_304

    assert {:ok, credential} = Credentials.resolve("llamacpp")
    refute Map.has_key?(credential, :context_limits)
  end

  test "complete posts to the configured host Responses endpoint" do
    assert :ok =
             Credentials.put_local_host("llamacpp", "http://127.0.0.1:8081", %{
               default_model: "Qwen2.5-Coder-14B"
             })

    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "hello"}} =
             LlamaCpp.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "Qwen2.5-Coder-14B",
               tools: []
             )

    assert_receive {:request, request}
    assert request[:url] == "http://127.0.0.1:8081/v1/responses"
    assert {"authorization", "Bearer llamacpp"} in request[:headers]
    assert request[:json][:model] == "Qwen2.5-Coder-14B"
    refute Map.has_key?(request[:json], :include)
    assert request[:json][:reasoning][:budget] == 1024
    assert request[:json][:reasoning][:effort] == "medium"
    assert request[:json][:chat_template_kwargs][:enable_thinking] == true
    assert request[:receive_timeout] > 180_000
    GenServer.stop(repl)
  end

  test "complete does not retry a streaming idle timeout" do
    assert :ok =
             Credentials.put_local_host("llamacpp", "http://127.0.0.1:8081", %{
               default_model: "qwen3.8-flash-next"
             })

    attempts = :counters.new(1, [])

    transport = fn _request ->
      :counters.add(attempts, 1, 1)
      {:error, %Req.TransportError{reason: :timeout}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, message} =
             LlamaCpp.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "qwen3.8-flash-next",
               tools: []
             )

    assert :counters.get(attempts, 1) == 1
    assert message =~ "timeout"
    refute message =~ "after 4 attempts"
    GenServer.stop(repl)
  end

  test "complete maps Brood effort onto a llama.cpp thinking budget" do
    assert :ok =
             Credentials.put_local_host("llamacpp", "http://127.0.0.1:8081", %{
               default_model: "qwen3.8-27b"
             })

    {:ok, repl} = AgentRepl.start_link([])

    for {effort, budget, thinking?} <- [
          {"low", 256, true},
          {"medium", 1024, true},
          {"high", 2048, true},
          {"xhigh", 4096, true}
        ] do
      parent = self()

      transport = fn request ->
        send(parent, {:request, request})
        request[:into].({:data, final_response()}, {nil, nil})
        {:ok, %{status: 200}}
      end

      assert {:ok, %{text: "hello"}} =
               LlamaCpp.complete(
                 [%{role: "user", text: "hi"}],
                 repl,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 request: transport,
                 model: "qwen3.8-27b",
                 tools: [],
                 effort: effort
               )

      assert_receive {:request, request}
      assert request[:json][:reasoning][:effort] == effort
      assert request[:json][:reasoning][:budget] == budget
      assert request[:json][:chat_template_kwargs][:enable_thinking] == thinking?
    end

    GenServer.stop(repl)
  end

  test "configure_provider refuses an invalid custom id without touching the network" do
    assert {:error, message} = Brood.configure_provider("Not Valid", "http://127.0.0.1:1")
    assert message =~ "invalid provider id"
  end

  test "configure_provider refuses a built-in id as a custom endpoint without probing" do
    assert {:error, message} = Brood.configure_provider("openai", "http://127.0.0.1:1")
    assert message =~ "built-in"
  end

  test "configure_provider persists the endpoint without selecting it as the model" do
    transport = fn _request ->
      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{"id" => "Qwen2.5-Coder-14B", "meta" => %{"n_ctx_train" => 131_072}}
           ]
         }
       }}
    end

    assert {:ok, result} =
             Brood.configure_provider("llamacpp", "http://127.0.0.1:8081", request: transport)

    # The result is pure configuration data — never a model-selection side effect,
    # which is exactly what the old connect_local wrongly bolted on.
    assert Enum.sort(Map.keys(result)) == [:default_model, :host, :models, :provider]
    assert result.host == "http://127.0.0.1:8081"
    assert result.default_model == "Qwen2.5-Coder-14B"

    # Durable and model-neutral: the endpoint is stored with its default model so
    # the catalog can resolve it, without moving any conversation onto it.
    assert {:ok,
            %{host: "http://127.0.0.1:8081", default_model: "Qwen2.5-Coder-14B"} = credential} =
             Credentials.resolve("llamacpp")

    refute Map.has_key?(credential, :context_limits)
  end

  test "unconfigured llamacpp contributes no catalog rows" do
    models = Router.available_models(request: fn _ -> {:ok, %{status: 503, body: "offline"}} end)
    refute Enum.any?(models, &(&1.provider == "llamacpp"))
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"hello"}\n\ndata: {"type":"response.completed","response":{"model":"Qwen2.5-Coder-14B","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"hello"}]}]}}\n\n)
  end
end
