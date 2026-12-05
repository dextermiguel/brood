defmodule Brood.Server.ProviderAvailabilityTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Credentials}
  alias Brood.Server.Provider.Router

  setup do
    state =
      Path.join(
        System.tmp_dir!(),
        "brood-provider-availability-#{System.unique_integer([:positive])}"
      )

    previous =
      Map.take(System.get_env(), [
        "BROOD_STATE_DIR",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY",
        "VERTEX_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "FIREWORKS_API_KEY",
        "TEAMOROUTER_API_KEY",
        "META_API_KEY",
        "OLLAMA_HOST",
        "LLAMA_CPP_HOST",
        "ANTIGRAVITY_HOME",
        "HOME"
      ])

    home = Path.join(state, "home")
    File.mkdir_p!(home)
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("HOME", home)
    System.put_env("ANTIGRAVITY_HOME", Path.join(state, "antigravity-home"))
    Router.clear_remembered_limits()

    Enum.each(
      [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY",
        "VERTEX_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "TEAMOROUTER_API_KEY",
        "META_API_KEY",
        "OLLAMA_HOST",
        "LLAMA_CPP_HOST"
      ],
      &System.delete_env/1
    )

    on_exit(fn ->
      Router.clear_remembered_limits()
      File.rm_rf(state)

      Enum.each(
        [
          "BROOD_STATE_DIR",
          "OPENAI_API_KEY",
          "ANTHROPIC_API_KEY",
          "GEMINI_API_KEY",
          "VERTEX_API_KEY",
          "ZAI_API_KEY",
          "TINFOIL_API_KEY",
          "XAI_API_KEY",
          "OPENROUTER_API_KEY",
          "FIREWORKS_API_KEY",
          "TEAMOROUTER_API_KEY",
          "META_API_KEY",
          "OLLAMA_HOST",
          "LLAMA_CPP_HOST",
          "ANTIGRAVITY_HOME",
          "HOME"
        ],
        &System.delete_env/1
      )

      Enum.each(previous, fn {key, value} -> System.put_env(key, value) end)
    end)

    :ok
  end

  # Catalog fetches are stubbed offline so this stays a pure credential preflight.
  defp offline_transport do
    fn _request -> {:ok, %{status: 503, body: "offline"}} end
  end

  test "fresh state exposes exported API-key providers and seeds the first agent from one" do
    System.put_env("OPENAI_API_KEY", "openai-key")
    System.put_env("ANTHROPIC_API_KEY", "anthropic-key")
    System.put_env("GEMINI_API_KEY", "gemini-key")
    System.put_env("VERTEX_API_KEY", "vertex-key")
    System.put_env("ZAI_API_KEY", "zai-key")
    System.put_env("XAI_API_KEY", "xai-key")
    System.put_env("OPENROUTER_API_KEY", "openrouter-key")
    System.put_env("FIREWORKS_API_KEY", "fireworks-key")
    System.put_env("TEAMOROUTER_API_KEY", "teamorouter-key")
    System.put_env("META_API_KEY", "meta-key")
    System.put_env("TINFOIL_API_KEY", "tinfoil-key")

    models =
      Router.available_models(
        request: offline_transport(),
        ensure_proxy: fn -> {:ok, "http://127.0.0.1:3301"} end
      )

    api_models =
      Enum.reject(
        models,
        &(&1.provider in ["codex", "claude_code", "muse_code", "antigravity"])
      )

    assert Enum.all?(api_models, & &1.available)

    assert %{provider: "openai", model: "gpt-5.2"} =
             Router.default_model()

    # Persist the seed choice the same way a first /model selection would.
    File.write!(
      Path.join(System.get_env("BROOD_STATE_DIR"), "defaults.json"),
      Jason.encode!(%{provider: "openai", model: "gpt-5.2"})
    )

    assert %{provider: "openai", model: "gpt-5.2"} = AgentMetadata.defaults()
  end

  test "configured Anthropic API models remain visible as the direct provider" do
    System.put_env("ANTHROPIC_API_KEY", "anthropic-key")

    transport = fn request ->
      if String.starts_with?(request[:url], "https://api.anthropic.com/v1/models") do
        {:ok,
         %{
           status: 200,
           body: %{
             "data" => [
               %{
                 "id" => "claude-sonnet-5",
                 "display_name" => "Claude Sonnet 5",
                 "max_input_tokens" => 1_000_000
               }
             ],
             "has_more" => false
           }
         }}
      else
        {:ok, %{status: 503, body: "offline"}}
      end
    end

    models = Router.available_models(request: transport)
    direct = Enum.find(models, &(&1.provider == "anthropic" and &1.model == "claude-sonnet-5"))

    assert direct.available
    assert direct.pinned
    assert direct.credential_source == :environment
    assert direct.hint == "Claude Sonnet 5"
  end

  test "unconfigured entries give an actionable credential reason" do
    models = Router.available_models(request: offline_transport())
    openai = Enum.find(models, &(&1.provider == "openai"))

    claude_code =
      Enum.find(models, &(&1.provider == "claude_code" and &1.model == "claude-sonnet-5"))

    assert claude_code.available == is_binary(System.find_executable("claude"))
    refute openai.available
    # The reason names both ways out: the environment variable a user may already
    # have, and the command that stores one. The store path belongs to the
    # onboarding gate and `Credentials.report/0`, not to every provider row.
    assert openai.reason =~ "OPENAI_API_KEY"
    assert openai.reason =~ "not configured"
    refute openai.reason =~ "brood login"
    assert Credentials.report().store_path == Credentials.path()
  end
end
