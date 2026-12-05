defmodule Brood.Server.ProviderModelCatalogTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Anthropic, Codex, Ollama, OpenAI, OpenRouter, XAI}
  alias Brood.Server.Provider.Router

  setup do
    state =
      Path.join(
        System.tmp_dir!(),
        "brood-model-catalog-#{System.unique_integer([:positive])}"
      )

    previous =
      Map.take(System.get_env(), [
        "BROOD_STATE_DIR",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "OLLAMA_HOST",
        "HOME",
        "CODEX_HOME",
        "GROK_HOME",
        "CLAUDE_CONFIG_DIR"
      ])

    home = Path.join(state, "home")
    File.mkdir_p!(home)
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("HOME", home)
    # Suite-wide CODEX_HOME would otherwise hide a login written at $HOME/.codex.
    System.delete_env("CODEX_HOME")
    System.delete_env("GROK_HOME")
    System.delete_env("CLAUDE_CONFIG_DIR")
    Router.clear_remembered_limits()

    Enum.each(
      [
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "ZAI_API_KEY",
        "TINFOIL_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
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
          "ZAI_API_KEY",
          "TINFOIL_API_KEY",
          "XAI_API_KEY",
          "OPENROUTER_API_KEY",
          "OLLAMA_HOST",
          "HOME",
          "CODEX_HOME",
          "GROK_HOME",
          "CLAUDE_CONFIG_DIR"
        ],
        &System.delete_env/1
      )

      Enum.each(previous, fn {key, value} -> System.put_env(key, value) end)
    end)

    %{state: state, home: home}
  end

  test "openai list_models keeps chat models and drops embeddings/audio" do
    System.put_env("OPENAI_API_KEY", "openai-test-key")

    transport = fn request ->
      assert request[:url] == "https://api.openai.com/v1/models"
      assert {"authorization", "Bearer openai-test-key"} in request[:headers]

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{"id" => "gpt-5.2"},
             %{"id" => "gpt-4o-mini"},
             %{"id" => "o3-mini"},
             %{"id" => "text-embedding-3-large"},
             %{"id" => "whisper-1"},
             %{"id" => "dall-e-3"},
             %{"id" => "gpt-4o-realtime-preview"}
           ]
         }
       }}
    end

    assert {:ok, %{source: :environment, models: models}} =
             OpenAI.list_models(request: transport)

    ids = Enum.map(models, & &1.model)
    assert ids == ["gpt-4o-mini", "gpt-5.2", "o3-mini"]
    assert Enum.find(models, &(&1.model == "gpt-5.2")).context_limit == 272_000
    assert Enum.find(models, &(&1.model == "gpt-4o-mini")).context_limit == 128_000
  end

  test "anthropic list_models pages and keeps display_name plus max_input_tokens" do
    System.put_env("ANTHROPIC_API_KEY", "anthropic-test-key")
    test_pid = self()

    transport = fn request ->
      send(test_pid, {:anthropic_url, request[:url]})
      assert {"x-api-key", "anthropic-test-key"} in request[:headers]
      assert {"anthropic-version", "2023-06-01"} in request[:headers]

      cond do
        String.contains?(request[:url], "after_id=claude-page-1") ->
          {:ok,
           %{
             status: 200,
             body: %{
               "data" => [
                 %{
                   "id" => "claude-sonnet-4-5",
                   "display_name" => "Claude Sonnet 4.5",
                   "max_input_tokens" => 200_000,
                   "type" => "model"
                 }
               ],
               "has_more" => false,
               "last_id" => "claude-sonnet-4-5"
             }
           }}

        true ->
          {:ok,
           %{
             status: 200,
             body: %{
               "data" => [
                 %{
                   "id" => "claude-opus-5",
                   "display_name" => "Claude Opus 5",
                   "max_input_tokens" => 1_000_000,
                   "type" => "model"
                 }
               ],
               "has_more" => true,
               "last_id" => "claude-page-1"
             }
           }}
      end
    end

    assert {:ok, %{source: :environment, models: models}} =
             Anthropic.list_models(request: transport)

    assert_received {:anthropic_url, first_url}
    assert first_url =~ "limit=100"
    assert_received {:anthropic_url, second_url}
    assert second_url =~ "after_id=claude-page-1"

    assert Enum.map(models, & &1.model) == ["claude-opus-5", "claude-sonnet-4-5"]
    opus = Enum.find(models, &(&1.model == "claude-opus-5"))
    assert opus.display_name == "Claude Opus 5"
    assert opus.hint == "Claude Opus 5"
    assert opus.context_limit == 1_000_000
  end

  test "openrouter list_models keeps tool-capable text models and context_length" do
    System.put_env("OPENROUTER_API_KEY", "openrouter-test-key")

    transport = fn request ->
      assert request[:url] == "https://openrouter.ai/api/v1/models"
      assert {"authorization", "Bearer openrouter-test-key"} in request[:headers]

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{
               "id" => "openai/gpt-5.2",
               "name" => "OpenAI: GPT-5.2",
               "context_length" => 400_000,
               "architecture" => %{
                 "modality" => "text->text",
                 "output_modalities" => ["text"]
               },
               "supported_parameters" => ["tools", "tool_choice", "temperature"]
             },
             %{
               "id" => "vendor/image-only",
               "name" => "Image Only",
               "context_length" => 8_000,
               "architecture" => %{
                 "modality" => "text+image->image",
                 "output_modalities" => ["image"]
               },
               "supported_parameters" => ["temperature"]
             },
             %{
               "id" => "vendor/no-tools",
               "name" => "No Tools",
               "context_length" => 32_000,
               "architecture" => %{
                 "modality" => "text->text",
                 "output_modalities" => ["text"]
               },
               "supported_parameters" => ["temperature"]
             }
           ]
         }
       }}
    end

    assert {:ok, %{models: models}} = OpenRouter.list_models(request: transport)
    assert Enum.map(models, & &1.model) == ["openai/gpt-5.2"]
    assert hd(models).context_limit == 400_000
    assert hd(models).hint == "OpenAI: GPT-5.2"
  end

  test "xai list_models keeps grok ids and context_length" do
    System.put_env("XAI_API_KEY", "xai-test-key")

    transport = fn request ->
      assert request[:url] == "https://api.x.ai/v1/models"
      assert {"authorization", "Bearer xai-test-key"} in request[:headers]

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{"id" => "grok-4.5", "context_length" => 256_000},
             %{"id" => "grok-4.20-0309-non-reasoning", "context_length" => 1_000_000},
             %{"id" => "not-grok", "context_length" => 8_000}
           ]
         }
       }}
    end

    assert {:ok, %{models: models}} = XAI.list_models(request: transport)
    assert Enum.map(models, & &1.model) == ["grok-4.20-0309-non-reasoning", "grok-4.5"]
    assert Enum.find(models, &(&1.model == "grok-4.5")).context_limit == 256_000
  end

  test "codex list_models fetches the authenticated ChatGPT catalog", %{home: home} do
    codex_dir = Path.join(home, ".codex")
    File.mkdir_p!(codex_dir)

    File.write!(
      Path.join(codex_dir, "auth.json"),
      Jason.encode!(%{
        "auth_mode" => "chatgpt",
        "tokens" => %{"access_token" => "tok", "account_id" => "acct"}
      })
    )

    transport = fn request ->
      {"user-agent", "codex_cli_rs/" <> version} =
        Enum.find(request[:headers], &match?({"user-agent", "codex_cli_rs/" <> _}, &1))

      assert request[:url] ==
               "https://chatgpt.com/backend-api/codex/models?client_version=#{version}"

      assert {"authorization", "Bearer tok"} in request[:headers]
      assert {"chatgpt-account-id", "acct"} in request[:headers]

      {:ok,
       %{
         status: 200,
         body: %{
           "models" => [
             %{
               "slug" => "gpt-5.6-luna",
               "display_name" => "GPT-5.6 Luna",
               "description" => "Fast Codex model",
               "max_context_window" => 272_000,
               "visibility" => "list"
             },
             %{
               "slug" => "gpt-5.6-terra",
               "display_name" => "GPT-5.6 Terra",
               "context_window" => 400_000,
               "visibility" => "list"
             },
             %{
               "slug" => "gpt-6-astra",
               "display_name" => "GPT-6-Astra",
               "max_context_window" => 872_000,
               "visibility" => "list"
             },
             %{
               "slug" => "internal-model",
               "visibility" => "hidden"
             }
           ]
         }
       }}
    end

    assert {:ok, %{source: :codex_login, models: models}} = Codex.list_models(request: transport)
    assert Enum.map(models, & &1.model) == ["gpt-5.6-luna", "gpt-5.6-terra", "gpt-6-astra"]
    assert Enum.find(models, &(&1.model == "gpt-5.6-luna")).context_limit == 272_000
    assert Enum.find(models, &(&1.model == "gpt-5.6-terra")).context_limit == 400_000
    assert Enum.find(models, &(&1.model == "gpt-6-astra")).context_limit == 872_000
    refute Enum.any?(models, &(&1.model == "internal-model"))
  end

  test "router available_models merges live provider catalogs with availability" do
    System.put_env("OPENAI_API_KEY", "openai-test-key")
    System.put_env("ANTHROPIC_API_KEY", "anthropic-test-key")

    transport = fn request ->
      cond do
        request[:url] == "https://api.openai.com/v1/models" ->
          {:ok,
           %{
             status: 200,
             body: %{"data" => [%{"id" => "gpt-5.2"}, %{"id" => "o3-mini"}]}
           }}

        String.starts_with?(to_string(request[:url]), "https://api.anthropic.com/v1/models") ->
          {:ok,
           %{
             status: 200,
             body: %{
               "data" => [
                 %{
                   "id" => "claude-sonnet-4-5",
                   "display_name" => "Claude Sonnet 4.5",
                   "max_input_tokens" => 200_000
                 },
                 %{
                   "id" => "claude-opus-5",
                   "display_name" => "Claude Opus 5",
                   "max_input_tokens" => 1_000_000
                 }
               ],
               "has_more" => false
             }
           }}

        true ->
          {:error, "unexpected #{inspect(request[:url])}"}
      end
    end

    models = Router.available_models(request: transport, timeout: 5_000)
    openai = Enum.filter(models, &(&1.provider == "openai"))
    anthropic = Enum.filter(models, &(&1.provider == "anthropic"))
    xai = Enum.filter(models, &(&1.provider == "xai"))
    openrouter = Enum.filter(models, &(&1.provider == "openrouter"))

    assert Enum.map(openai, & &1.model) == ["gpt-5.2", "o3-mini"]
    assert Enum.all?(openai, & &1.available)

    assert Enum.map(anthropic, & &1.model) |> Enum.sort() ==
             ["claude-opus-5", "claude-sonnet-4-5"]

    assert Enum.find(anthropic, &(&1.model == "claude-opus-5")).context_limit == 1_000_000
    assert Enum.find(anthropic, &(&1.model == "claude-opus-5")).hint == "Claude Opus 5"

    # Missing credentials keep seed rows visible but unavailable - every one of
    # them, however many models the seed pins for the provider.
    assert length(xai) == Enum.count(Router.known_models(), &(&1.provider == "xai"))
    assert Enum.all?(xai, &(not &1.available))
    assert Enum.all?(xai, &(&1.reason =~ "XAI_API_KEY"))
    # The seed now carries the curated openrouter picks alongside gpt-5.2;
    # all stay visible-but-unavailable without credentials.
    assert length(openrouter) == 5
    assert Enum.all?(openrouter, &(not &1.available))

    assert Enum.find(openrouter, &(&1.model == "moonshotai/kimi-k3")).pinned
    refute Enum.find(openrouter, &(&1.model == "openai/gpt-5.2")).pinned

    assert Router.context_limit("anthropic", "claude-opus-5") == 1_000_000
    assert %{provider: "openai", model: "gpt-5.2"} = Router.default_model()
  end

  test "credential failures stay unavailable and fetch failures fall back to seed" do
    System.put_env("OPENAI_API_KEY", "bad-key")

    transport = fn request ->
      if request[:url] == "https://api.openai.com/v1/models" do
        {:ok, %{status: 401, body: %{"error" => %{"message" => "invalid api key"}}}}
      else
        {:error, "nope"}
      end
    end

    models = Router.available_models(request: transport, timeout: 5_000)
    openai = Enum.filter(models, &(&1.provider == "openai"))
    assert Enum.map(openai, & &1.model) == ["gpt-5.2"]
    assert hd(openai).available
    assert hd(openai).credential_source == :resolved

    anthropic = Enum.find(models, &(&1.provider == "anthropic"))
    refute anthropic.available
    assert anthropic.reason =~ "ANTHROPIC_API_KEY"
  end

  test "ollama list_models surfaces pulled tags as pinned local models" do
    assert :ok =
             Brood.Server.Credentials.put_local_host("ollama", "http://ollama.internal:11434", %{
               default_model: "qwen3:8b"
             })

    transport = fn request ->
      cond do
        request[:url] == "http://ollama.internal:11434/api/tags" ->
          {:ok,
           %{
             status: 200,
             body: %{"models" => [%{"name" => "qwen3:8b"}, %{"name" => "gemma3:4b"}]}
           }}

        true ->
          {:ok, %{status: 200, body: %{"data" => [], "models" => []}}}
      end
    end

    assert {:ok, %{models: models}} = Ollama.list_models(request: transport)
    assert Enum.map(models, & &1.model) == ["gemma3:4b", "qwen3:8b"]

    available = Router.available_models(request: transport, timeout: 5_000)
    ollama = Enum.filter(available, &(&1.provider == "ollama"))
    assert Enum.map(ollama, & &1.model) |> Enum.sort() == ["gemma3:4b", "qwen3:8b"]
    assert Enum.all?(ollama, &(&1.available and &1.pinned))
  end
end
