defmodule Brood.Server.OllamaTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Credentials, Ollama}
  alias Brood.Server.Provider.Router

  setup do
    state =
      Path.join(System.tmp_dir!(), "brood-ollama-#{System.unique_integer([:positive])}")

    previous =
      Map.take(System.get_env(), [
        "BROOD_STATE_DIR",
        "OLLAMA_HOST",
        "LLAMA_CPP_HOST",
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
        "OLLAMA_HOST",
        "LLAMA_CPP_HOST",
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
          "OLLAMA_HOST",
          "LLAMA_CPP_HOST",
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

  test "normalize_local_host accepts URLs, host:port, and empty default" do
    assert {:ok, "http://127.0.0.1:11434"} = Credentials.normalize_local_host("")
    assert {:ok, "http://127.0.0.1:11434"} = Credentials.normalize_local_host("   ")

    assert {:ok, "http://host.docker.internal:11434"} =
             Credentials.normalize_local_host("host.docker.internal:11434")

    assert {:ok, "http://192.168.1.10:11434"} =
             Credentials.normalize_local_host("http://192.168.1.10:11434/")

    assert {:ok, "https://ollama.internal"} =
             Credentials.normalize_local_host("https://ollama.internal")

    assert {:error, message} = Credentials.normalize_local_host("ftp://nope")
    assert message =~ "http(s)"
  end

  test "resolve reads a stored host and OLLAMA_HOST, never defaulting ambiently" do
    assert {:error, reason} = Credentials.resolve("ollama")
    assert reason =~ "OLLAMA_HOST"
    assert reason =~ "not configured"
    refute reason =~ "brood login"

    System.put_env("OLLAMA_HOST", "host.docker.internal:11434")

    assert {:ok, %{type: :local, host: "http://host.docker.internal:11434", source: :environment}} =
             Credentials.resolve("ollama")

    assert :ok = Credentials.put("ollama", "http://192.168.1.20:11434")

    assert {:ok,
            %{type: :local, host: "http://192.168.1.20:11434", source: :stored, key: "ollama"}} =
             Credentials.resolve("ollama")
  end

  test "list_models maps /api/tags and configure probes before storing" do
    transport = fn request ->
      assert request[:url] == "http://host.docker.internal:11434/api/tags"

      {:ok,
       %{
         status: 200,
         body: %{
           "models" => [
             %{"name" => "qwen2.5-coder:32b"},
             %{"name" => "llama3.2:latest"}
           ]
         }
       }}
    end

    assert {:ok, %{host: host, default_model: default, models: models}} =
             Ollama.configure("host.docker.internal:11434", request: transport)

    assert host == "http://host.docker.internal:11434"
    assert default == "llama3.2:latest"
    assert Enum.map(models, & &1.model) == ["llama3.2:latest", "qwen2.5-coder:32b"]

    assert {:ok, %{models: listed, source: :stored}} = Ollama.list_models(request: transport)
    assert Enum.map(listed, & &1.model) == ["llama3.2:latest", "qwen2.5-coder:32b"]
    assert Enum.all?(listed, &is_nil(&1.context_limit))

    assert %{provider: "ollama", model: "llama3.2:latest"} = Ollama.default_selection()

    assert %{provider: "ollama", model: "llama3.2:latest"} =
             Router.provider_default_model("ollama")

    assert %{provider: "ollama", model: "llama3.2:latest"} = Router.default_model()
  end

  test "configure refuses an unreachable host and does not store it" do
    transport = fn _request -> {:error, "connection refused"} end

    assert {:error, message} =
             Ollama.configure("http://127.0.0.1:11434", request: transport)

    assert message =~ "could not reach Ollama at http://127.0.0.1:11434"
    assert message =~ "host.docker.internal"
    assert {:error, _} = Credentials.resolve("ollama")
  end

  test "configure refuses a reachable host with no models" do
    transport = fn _request -> {:ok, %{status: 200, body: %{"models" => []}}} end

    assert {:error, message} = Ollama.configure("http://127.0.0.1:11434", request: transport)
    assert message =~ "has no models"
    assert {:error, _} = Credentials.resolve("ollama")
  end

  test "complete posts to the configured host Responses endpoint without include" do
    assert :ok =
             Credentials.put_local_host("ollama", "http://192.168.1.9:11434", %{
               default_model: "qwen3:8b"
             })

    parent = self()

    transport = fn request ->
      send(parent, {:request, request})
      request[:into].({:data, final_response()}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])

    assert {:ok, %{text: "hello"}} =
             Ollama.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               request: transport,
               model: "qwen3:8b",
               tools: []
             )

    assert_receive {:request, request}
    assert request[:url] == "http://192.168.1.9:11434/v1/responses"
    assert {"authorization", "Bearer ollama"} in request[:headers]
    assert request[:json][:model] == "qwen3:8b"
    assert is_binary(request[:json][:instructions])
    refute Map.has_key?(request[:json], :include)
    refute Map.has_key?(request[:json], "include")
    GenServer.stop(repl)
  end

  test "unconfigured ollama contributes no catalog rows" do
    models = Router.available_models(request: fn _ -> {:ok, %{status: 503, body: "offline"}} end)
    refute Enum.any?(models, &(&1.provider == "ollama"))
  end

  defp final_response do
    ~s(data: {"type":"response.output_text.delta","delta":"hello"}\n\ndata: {"type":"response.completed","response":{"model":"qwen3:8b","usage":{"input_tokens":2},"output":[{"type":"message","content":[{"type":"output_text","text":"hello"}]}]}}\n\n)
  end
end
