defmodule Brood.Server.CredentialsTest do
  use ExUnit.Case, async: false
  alias Brood.Server.Credentials

  @provider_env [
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "VERTEX_API_KEY",
    "FIREWORKS_API_KEY",
    "TEAMOROUTER_API_KEY",
    "OPENROUTER_API_KEY",
    "ZAI_API_KEY",
    "TINFOIL_API_KEY",
    "XAI_API_KEY",
    "OLLAMA_HOST",
    "LLAMA_CPP_HOST",
    "META_API_KEY",
    "MUSE_AUTH_PATH",
    "ANTIGRAVITY_HOME",
    "AGY_EXECUTABLE",
    "XDG_CONFIG_HOME",
    "TYPESAFE_API_KEY"
  ]

  setup do
    dir =
      Path.join(System.tmp_dir!(), "brood-credentials-#{System.unique_integer([:positive])}")

    # Every ambient credential source is neutralized so a developer's real
    # environment cannot make these assertions pass or fail by accident.
    restore =
      Map.new(
        ["BROOD_STATE_DIR", "CODEX_HOME", "HOME"] ++ @provider_env,
        fn variable ->
          {variable, System.get_env(variable)}
        end
      )

    Enum.each(@provider_env, &System.delete_env/1)
    File.mkdir_p!(dir)
    System.put_env("HOME", dir)
    System.put_env("BROOD_STATE_DIR", dir)
    System.put_env("CODEX_HOME", Path.join(dir, "codex-home"))
    previous_codex_probe = Application.get_env(:brood_server, :codex_auth_probe)
    previous_codex_exec = System.get_env("CODEX_EXECUTABLE")
    Application.delete_env(:brood_server, :codex_auth_probe)
    System.delete_env("CODEX_EXECUTABLE")

    on_exit(fn ->
      if previous_codex_probe,
        do: Application.put_env(:brood_server, :codex_auth_probe, previous_codex_probe),
        else: Application.delete_env(:brood_server, :codex_auth_probe)

      if previous_codex_exec,
        do: System.put_env("CODEX_EXECUTABLE", previous_codex_exec),
        else: System.delete_env("CODEX_EXECUTABLE")

      Enum.each(restore, fn
        {variable, nil} -> System.delete_env(variable)
        {variable, value} -> System.put_env(variable, value)
      end)

      File.rm_rf(dir)
    end)

    :ok
  end

  test "stored credentials override the environment" do
    System.put_env("OPENAI_API_KEY", "environment")
    File.mkdir_p!(Path.dirname(Credentials.path()))
    File.write!(Credentials.path(), ~S'{"openai":{"type":"api_key","key":"stored"}}')
    assert {:ok, %{key: "stored", source: :stored}} = Credentials.resolve("openai")
  end

  test "a stored TypeSafe key wins over TYPESAFE_API_KEY" do
    System.put_env("TYPESAFE_API_KEY", "environment")
    File.mkdir_p!(Path.dirname(Credentials.path()))
    File.write!(Credentials.path(), ~S'{"typesafe":{"type":"api_key","key":"stored"}}')
    assert {:ok, %{key: "stored", source: :stored}} = Credentials.resolve("typesafe")
  end

  test "an env-only TypeSafe key resolves" do
    System.put_env("TYPESAFE_API_KEY", "from-environment")

    assert {:ok, %{key: "from-environment", source: :environment}} =
             Credentials.resolve("typesafe")
  end

  test "a TypeSafe-only store does not configure conversation providers" do
    install_claude(claude_status_json(%{"loggedIn" => false, "authMethod" => "none"}))
    assert :ok = Credentials.put("typesafe", "only-typesafe")

    refute Credentials.configured?()
    report = Credentials.report()
    refute report.configured

    typesafe = Enum.find(report.providers, &(&1.provider == "typesafe"))
    assert typesafe.configured
    assert typesafe.source == :stored
    assert typesafe.env == "TYPESAFE_API_KEY"
  end

  test "put stores a TypeSafe key that resolve reads back" do
    assert :ok = Credentials.put("typesafe", "  ts-secret  ")

    assert {:ok, %{type: :api_key, key: "ts-secret", source: :stored}} =
             Credentials.resolve("typesafe")

    assert :ok = Credentials.delete("typesafe")
    assert {:error, _} = Credentials.resolve("typesafe")
  end

  test "xai ignores Grok Build auth files in HOME/.grok and GROK_HOME" do
    home_grok = Path.join(System.get_env("HOME"), ".grok")
    File.mkdir_p!(home_grok)

    File.write!(
      Path.join(home_grok, "auth.json"),
      ~S'{"https://auth.x.ai::account":{"key":"oidc-bearer-home"}}'
    )

    custom_grok = Path.join(System.get_env("HOME"), "custom-grok-home")
    File.mkdir_p!(custom_grok)

    File.write!(
      Path.join(custom_grok, "auth.json"),
      ~S'{"https://auth.x.ai::account":{"key":"oidc-bearer-custom"}}'
    )

    previous_grok = System.get_env("GROK_HOME")

    on_exit(fn ->
      if previous_grok,
        do: System.put_env("GROK_HOME", previous_grok),
        else: System.delete_env("GROK_HOME")
    end)

    System.delete_env("GROK_HOME")
    assert {:error, reason} = Credentials.resolve("xai")
    assert reason =~ "XAI_API_KEY"
    refute Credentials.provider_status("xai").configured

    System.put_env("GROK_HOME", custom_grok)
    assert {:error, reason} = Credentials.resolve("xai")
    assert reason =~ "XAI_API_KEY"
    refute Credentials.provider_status("xai").configured
  end

  test "xai resolves from XAI_API_KEY and stored auth.json with stored precedence" do
    System.put_env("XAI_API_KEY", "xai-env-key")

    assert {:ok, %{type: :api_key, key: "xai-env-key", source: :environment}} =
             Credentials.resolve("xai")

    assert :ok = Credentials.put("xai", "xai-stored-key")

    assert {:ok, %{type: :api_key, key: "xai-stored-key", source: :stored}} =
             Credentials.resolve("xai")

    assert :ok = Credentials.delete("xai")

    assert {:ok, %{type: :api_key, key: "xai-env-key", source: :environment}} =
             Credentials.resolve("xai")
  end

  test "resolves Codex CLI ChatGPT subscription login via codex_auth_probe" do
    System.put_env("CODEX_EXECUTABLE", "/fake/codex")

    Application.put_env(:brood_server, :codex_auth_probe, fn "/fake/codex" ->
      {:ok, "WARNING: PATH aliases\nLogged in using ChatGPT\n"}
    end)

    assert {:ok,
            %{
              type: :external,
              executable: "/fake/codex",
              source: :codex_subscription,
              tier: "subscription",
              detail: "Codex signed in (ChatGPT subscription)"
            }} = Credentials.resolve("codex")
  end

  test "resolves Codex CLI API-key login distinctly with default tier" do
    System.put_env("CODEX_EXECUTABLE", "/fake/codex")

    Application.put_env(:brood_server, :codex_auth_probe, fn "/fake/codex" ->
      {:ok, "Logged in using an API key - sk-proj-***\n"}
    end)

    assert {:ok,
            %{
              type: :external,
              executable: "/fake/codex",
              source: :codex_api_key,
              tier: "default",
              detail: "Codex signed in (API key)"
            }} = Credentials.resolve("codex")
  end

  test "reports actionable sign-in error when Codex CLI is installed but signed out" do
    System.put_env("CODEX_EXECUTABLE", "/fake/codex")

    Application.put_env(:brood_server, :codex_auth_probe, fn "/fake/codex" ->
      {:error, :not_logged_in}
    end)

    assert {:error, "Codex is installed but not signed in; run `codex login`"} =
             Credentials.resolve("codex")
  end

  test "default codex auth probe captures stderr output from `codex login status`" do
    tmp_bin = Path.join(System.get_env("BROOD_STATE_DIR"), "fake-codex")

    File.write!(tmp_bin, """
    #!/bin/sh
    printf 'Logged in using ChatGPT\\n' >&2
    exit 0
    """)

    File.chmod!(tmp_bin, 0o700)
    System.put_env("CODEX_EXECUTABLE", tmp_bin)

    assert {:ok, %{source: :codex_subscription, executable: ^tmp_bin}} =
             Credentials.resolve("codex")
  end

  test "put stores a key readable only by its owner and resolve reports it as stored" do
    assert :ok = Credentials.put("anthropic", "  sk-ant-secret  ")

    assert {:ok, %{type: :api_key, key: "sk-ant-secret", source: :stored}} =
             Credentials.resolve("anthropic")

    assert {:ok, %File.Stat{mode: mode}} = File.stat(Credentials.path())
    assert Bitwise.band(mode, 0o777) == 0o600

    assert {:ok, %File.Stat{mode: directory_mode}} = File.stat(Path.dirname(Credentials.path()))
    assert Bitwise.band(directory_mode, 0o777) == 0o700
  end

  test "put keeps credentials for other providers" do
    assert :ok = Credentials.put("anthropic", "anthropic-key")
    assert :ok = Credentials.put("openai", "openai-key")

    assert {:ok, %{key: "anthropic-key"}} = Credentials.resolve("anthropic")
    assert {:ok, %{key: "openai-key"}} = Credentials.resolve("openai")
  end

  test "put refuses providers that authenticate with a subscription login" do
    assert {:error, message} = Credentials.put("codex", "sk-whatever")
    assert message =~ "subscription login"
    assert Credentials.store_status() == :missing
  end

  test "put stores an ollama host as a local credential" do
    assert :ok = Credentials.put("ollama", "host.docker.internal:11434")

    assert {:ok, %{type: :local, host: "http://host.docker.internal:11434", source: :stored}} =
             Credentials.resolve("ollama")

    assert :ok = Credentials.put("ollama", "")
    assert {:ok, %{host: "http://127.0.0.1:11434"}} = Credentials.resolve("ollama")

    by_provider = Map.new(Credentials.status(), &{&1.provider, &1})
    assert %{configured: true, type: :local, env: "OLLAMA_HOST"} = by_provider["ollama"]
    assert by_provider["ollama"].detail == "http://127.0.0.1:11434"
    assert by_provider["ollama"].console =~ "local Ollama"
  end

  test "put refuses an unknown provider and a blank key" do
    assert {:error, "unknown provider: gemini"} = Credentials.put("gemini", "key")
    assert {:error, message} = Credentials.put("openai", "   ")
    assert message =~ "cannot be empty"
  end

  test "delete removes the stored key and leaves the environment variable in place" do
    System.put_env("OPENAI_API_KEY", "environment")
    assert :ok = Credentials.put("openai", "stored")
    assert {:ok, %{source: :stored}} = Credentials.resolve("openai")

    assert :ok = Credentials.delete("openai")
    assert {:ok, %{key: "environment", source: :environment}} = Credentials.resolve("openai")
    assert {:error, message} = Credentials.delete("openai")
    assert message =~ "no stored credential"
  end

  test "store_status distinguishes a missing store from an unparseable one" do
    assert Credentials.store_status() == :missing

    File.mkdir_p!(Path.dirname(Credentials.path()))
    File.write!(Credentials.path(), "{not json")
    assert {:invalid, message} = Credentials.store_status()
    assert message =~ "is not valid JSON"

    File.write!(Credentials.path(), ~S'["array"]')
    assert {:invalid, message} = Credentials.store_status()
    assert message =~ "must contain a JSON object"
  end

  # The terminal refuses to start without a provider, so a corrupt store must not
  # be able to lock a user out: `brood login` has to remain the way back.
  test "put recovers from a corrupt store by preserving it alongside the new key" do
    File.mkdir_p!(Path.dirname(Credentials.path()))
    File.write!(Credentials.path(), ~S'{"openai":{"type":"api_key","key":"lost"')

    assert Enum.all?(Credentials.status(), &(&1.configured == false))

    assert :ok = Credentials.put("anthropic", "recovered")
    assert Credentials.store_status() == :ok
    assert {:ok, %{key: "recovered", source: :stored}} = Credentials.resolve("anthropic")

    preserved = Credentials.path() <> ".invalid"
    assert File.read!(preserved) =~ "lost"
    assert {:ok, %File.Stat{mode: mode}} = File.stat(preserved)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  # Subscription providers authenticated by another vendor's CLI are described
  # as data rather than prose so onboarding can offer those sign-ins.
  test "external_login describes the OAuth sign-in another CLI performs" do
    codex_login = Credentials.external_login("codex")
    assert %{tool: "codex", command: "codex login"} = codex_login
    refute Map.has_key?(codex_login, :path)

    claude_login = Credentials.external_login("claude_code")
    assert %{tool: "claude", command: "claude auth login"} = claude_login
    refute Map.has_key?(claude_login, :path)

    muse_login = Credentials.external_login("muse_code")
    assert %{tool: "muse", command: "muse login"} = muse_login
    refute Map.has_key?(muse_login, :path)

    # A provider reachable only by API key must not advertise a sign-in.
    assert Credentials.external_login("xai") == nil
    assert Credentials.external_login("anthropic") == nil
    assert Credentials.external_login("openai") == nil
    assert Credentials.external_login("openrouter") == nil
  end

  test "status reports API-key-only providers without an OAuth sign-in" do
    by_provider = Map.new(Credentials.status(), &{&1.provider, &1})

    assert by_provider["xai"].env == "XAI_API_KEY"
    assert by_provider["xai"].oauth == nil

    assert by_provider["codex"].env == nil
    assert by_provider["codex"].oauth.command == "codex login"

    assert by_provider["anthropic"].oauth == nil
  end

  test "report omits CLI-boundary providers without advertised credential paths from foreign_logins" do
    report = Credentials.report()

    tools = Enum.map(report.foreign_logins, & &1.tool)
    refute "codex" in tools
    refute "claude" in tools
    refute "muse" in tools
    refute "grok" in tools
  end

  test "report is protocol-shaped and never carries key material" do
    System.put_env("XAI_API_KEY", "environment-secret-value")
    assert :ok = Credentials.put("anthropic", "stored-secret-value")

    report = Credentials.report()
    assert report.configured
    assert report.store == "ok"
    assert report.store_error == nil
    assert report.store_path == Credentials.path()
    reported = Enum.map(report.providers, & &1.provider)
    assert Enum.all?(Credentials.providers(), &(&1 in reported))
    assert "typesafe" in reported

    encoded = Jason.encode!(report)
    refute encoded =~ "stored-secret-value"
    refute encoded =~ "environment-secret-value"

    # Atoms have to survive JSON as the strings the terminal matches on.
    decoded = Jason.decode!(encoded)
    by_provider = Map.new(decoded["providers"], &{&1["provider"], &1})
    assert by_provider["anthropic"]["source"] == "stored"
    assert by_provider["anthropic"]["type"] == "api_key"
    assert by_provider["xai"]["source"] == "environment"
    assert by_provider["openai"]["configured"] == false
  end

  test "report surfaces an unparseable store so the terminal can explain the fix" do
    File.mkdir_p!(Path.dirname(Credentials.path()))
    File.write!(Credentials.path(), "{not json")

    report = Credentials.report()
    refute report.configured
    assert report.store == "invalid"
    assert report.store_error =~ "is not valid JSON"
  end

  test "status reports the winning source per provider and configured? summarizes it" do
    # A stand-in CLI that cannot authenticate keeps this independent of whatever
    # Claude Code login the developer running the suite happens to have.
    install_claude(claude_status_json(%{"loggedIn" => false, "authMethod" => "none"}))

    statuses = Credentials.status()
    refute Credentials.configured?()
    assert Enum.all?(statuses, &(&1.configured == false))

    detail = Enum.find(statuses, &(&1.provider == "openai")).detail
    assert detail =~ "OPENAI_API_KEY"
    assert detail =~ "not configured"
    refute detail =~ "brood login"

    System.put_env("XAI_API_KEY", "from-environment")
    assert :ok = Credentials.put("anthropic", "from-store")

    by_provider = Map.new(Credentials.status(), &{&1.provider, &1})
    assert %{configured: true, source: :stored} = by_provider["anthropic"]
    assert %{configured: true, source: :environment} = by_provider["xai"]
    assert %{configured: false, source: nil} = by_provider["openai"]
    assert by_provider["openai"].env == "OPENAI_API_KEY"
    assert by_provider["anthropic"].console =~ "console.anthropic.com"
    assert Credentials.configured?()
  end

  test "report marks environment-only providers as configured with the env source" do
    System.put_env("OPENROUTER_API_KEY", "env-key")
    report = Credentials.report()
    assert report.configured
    assert report.store == "missing"

    status = Enum.find(report.providers, &(&1.provider == "openrouter"))
    assert status.configured
    assert status.source == :environment
    assert status.type == :api_key
    assert status.env == "OPENROUTER_API_KEY"

    # A provider with neither a stored key nor an environment key stays honest.
    openai = Enum.find(report.providers, &(&1.provider == "openai"))
    refute openai.configured
    assert openai.source == nil
  end

  # The claude_code gate: Brood used to call the provider "configured" because
  # `which claude` succeeded, which routed agents onto whatever ANTHROPIC_API_KEY
  # was in the daemon environment while claiming a subscription. These exercise
  # the real probe against a stand-in CLI on PATH -- subprocess, timeout, and
  # decoding included.
  defp install_claude(body) do
    dir = Path.join(System.tmp_dir!(), "claude-bin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    executable = Path.join(dir, "claude")
    File.write!(executable, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(executable, 0o755)

    previous_path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> previous_path)

    config = Path.join(dir, "config")
    previous_config = System.get_env("CLAUDE_CONFIG_DIR")
    System.put_env("CLAUDE_CONFIG_DIR", config)

    on_exit(fn ->
      System.put_env("PATH", previous_path)

      if previous_config,
        do: System.put_env("CLAUDE_CONFIG_DIR", previous_config),
        else: System.delete_env("CLAUDE_CONFIG_DIR")

      File.rm_rf(dir)
    end)

    %{dir: dir, executable: executable, config: config}
  end

  defp claude_status_json(status), do: "cat <<'JSON'\n" <> Jason.encode!(status) <> "\nJSON"

  test "an installed but signed-out Claude Code is not configured" do
    install_claude(claude_status_json(%{"loggedIn" => false, "authMethod" => "none"}))

    assert {:error, reason} = Credentials.resolve("claude_code")
    assert reason =~ "not signed in"
    refute reason =~ "claude auth login"

    status = Credentials.provider_status("claude_code")
    refute status.configured
    assert status.source == nil
    refute Credentials.configured?()
  end

  test "a signed-in Claude Code is configured and names the subscription account" do
    install_claude(
      claude_status_json(%{
        "loggedIn" => true,
        "authMethod" => "claude.ai",
        "email" => "user@example.com",
        "subscriptionType" => "max"
      })
    )

    assert {:ok,
            %{type: :external, key: nil, source: :claude_code_subscription, tier: "subscription"}} =
             Credentials.resolve("claude_code")

    status = Credentials.provider_status("claude_code")
    assert status.configured
    assert status.detail =~ "Claude Code signed in as user@example.com (max subscription)"
    assert Credentials.configured?()
  end

  test "an ambient API key is reported as a metered fallback, never as a subscription" do
    install_claude(
      claude_status_json(%{
        "loggedIn" => true,
        "authMethod" => "api_key",
        "apiKeySource" => "ANTHROPIC_API_KEY"
      })
    )

    assert {:ok, %{source: :claude_code_api_key, tier: "default"}} =
             Credentials.resolve("claude_code")

    status = Credentials.provider_status("claude_code")
    assert status.configured
    assert status.detail =~ "ANTHROPIC_API_KEY"
    assert status.detail =~ "metered"
    refute status.detail =~ "subscription"
  end

  test "a CLI too old to answer degrades to the credential sources it can identify" do
    %{config: config} = install_claude("echo 'unknown command: auth' >&2\nexit 1")

    assert {:error, reason} = Credentials.resolve("claude_code")
    assert reason =~ "no usable credential"

    System.put_env("ANTHROPIC_API_KEY", "sk-ant-ambient")

    assert {:ok, %{source: :claude_code_api_key, tier: "default"}} =
             Credentials.resolve("claude_code")

    System.delete_env("ANTHROPIC_API_KEY")
    File.mkdir_p!(config)
    File.write!(Path.join(config, ".credentials.json"), ~S'{"claudeAiOauth":{"accessToken":"x"}}')

    assert {:ok, %{source: :claude_code_credentials, tier: "subscription", detail: detail}} =
             Credentials.resolve("claude_code")

    assert detail =~ ".credentials.json"
  end

  test "a hanging CLI cannot wedge the auth-status path" do
    install_claude("sleep 30")
    Application.put_env(:brood_server, :claude_code_auth_timeout_ms, 250)
    on_exit(fn -> Application.delete_env(:brood_server, :claude_code_auth_timeout_ms) end)

    task = Task.async(fn -> Credentials.provider_status("claude_code") end)
    status = Task.await(task, 5_000)

    refute status.configured
    assert status.detail =~ "did not answer"
  end

  test "the auth probe is cached instead of respawned on every status call" do
    dir = Path.join(System.tmp_dir!(), "claude-probe-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    counter = Path.join(dir, "runs")

    install_claude(
      "echo run >> " <>
        counter <> "\n" <> claude_status_json(%{"loggedIn" => true, "authMethod" => "claude.ai"})
    )

    on_exit(fn -> File.rm_rf(dir) end)

    for _ <- 1..5, do: assert(Credentials.provider_status("claude_code").configured)

    runs = counter |> File.read!() |> String.split("\n", trim: true) |> length()
    assert runs == 1
  end

  test "put_custom_provider registers an OpenAI-compatible endpoint resolve reads back" do
    assert :ok =
             Credentials.put_custom_provider("vllm-a100", "http://10.0.0.5:8000",
               key: "sk-local-123",
               protocol: :chat_completions,
               default_model: "meta-llama/Llama-3.3-70B"
             )

    assert "vllm-a100" in Credentials.registered_providers()

    assert {:ok, credential} = Credentials.resolve("vllm-a100")
    assert credential.type == :openai
    assert credential.host == "http://10.0.0.5:8000"
    assert credential.key == "sk-local-123"
    assert credential.protocol == :chat_completions
    assert credential.models_path == "/v1/models"
    assert credential.default_model == "meta-llama/Llama-3.3-70B"
  end

  test "put_custom_provider rejects an id that collides with a built-in provider" do
    assert {:error, message} =
             Credentials.put_custom_provider("openai", "http://127.0.0.1:8000")

    assert message =~ "built-in"
    refute "openai" in Credentials.registered_providers()

    assert {:error, typesafe_message} =
             Credentials.put_custom_provider("typesafe", "http://127.0.0.1:8000")

    assert typesafe_message =~ "built-in"
    refute "typesafe" in Credentials.registered_providers()
  end

  test "a keyless custom provider defaults to the chat-completions protocol" do
    assert :ok = Credentials.put_custom_provider("lmstudio", "http://127.0.0.1:1234")
    assert {:ok, credential} = Credentials.resolve("lmstudio")
    assert credential.protocol == :chat_completions
    # No key stored: the dummy key falls back to the id, matching the local shape.
    assert credential.key == "lmstudio"
  end

  test "logout_cli signs out codex via the CLI and invalidates cached auth probes" do
    dir = Path.join(System.tmp_dir!(), "codex-logout-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    fake_codex = Path.join(dir, "codex")
    File.write!(fake_codex, "#!/bin/sh\nexit 0\n")
    File.chmod!(fake_codex, 0o700)

    previous_logout = Application.get_env(:brood_server, :codex_logout_runner)

    on_exit(fn ->
      if previous_logout,
        do: Application.put_env(:brood_server, :codex_logout_runner, previous_logout),
        else: Application.delete_env(:brood_server, :codex_logout_runner)

      File.rm_rf(dir)
    end)

    System.put_env("CODEX_EXECUTABLE", fake_codex)
    parent = self()

    Application.put_env(:brood_server, :codex_logout_runner, fn path ->
      send(parent, {:codex_logout, path})
      :ok
    end)

    assert :ok = Credentials.logout_cli("codex")
    assert_receive {:codex_logout, ^fake_codex}
    assert :unsupported = Credentials.logout_cli("xai")
    assert :unsupported = Credentials.logout_cli("openai")

    # Also verify the real default runner surfaces non-zero exit diagnostics.
    Application.delete_env(:brood_server, :codex_logout_runner)
    failing_codex = Path.join(dir, "failing-codex")
    File.write!(failing_codex, "#!/bin/sh\necho 'keychain locked' >&2\nexit 1\n")
    File.chmod!(failing_codex, 0o700)
    System.put_env("CODEX_EXECUTABLE", failing_codex)

    assert {:error, reason} = Credentials.logout_cli("codex")
    assert reason =~ "keychain locked"
  end
end
