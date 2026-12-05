defmodule Brood.Server.Provider.ModelManifestTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Provider.{Curated, ModelManifest, Router}

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "brood-manifest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    System.put_env("BROOD_STATE_DIR", state)

    manifest_path = Path.join(state, "model-manifest.json")
    ModelManifest.clear_cache(path: manifest_path)
    Router.clear_remembered_limits()

    on_exit(fn ->
      ModelManifest.clear_cache(path: manifest_path)
      Router.clear_remembered_limits()

      if previous_state do
        System.put_env("BROOD_STATE_DIR", previous_state)
      else
        System.put_env(
          "BROOD_STATE_DIR",
          Application.fetch_env!(:brood_server, :test_state_dir)
        )
      end

      File.rm_rf(state)
    end)

    {:ok, state: state, manifest_path: manifest_path}
  end

  test "parse_manifest normalizes context limits, reasoning effort levels, and release dates" do
    raw = %{
      "openai" => %{
        "models" => %{
          "gpt-6-preview" => %{
            "limit" => %{"context" => 512_000, "output" => 64_000},
            "reasoning" => true,
            "release_date" => "2026-08-01"
          },
          "gpt-4o-mini-legacy" => %{
            "limit" => %{"context" => 128_000},
            "reasoning" => false,
            "release_date" => "2024-07-18"
          }
        }
      },
      "google-vertex" => %{
        "models" => %{
          "gemini-3.5-pro" => %{
            "limit" => %{"context" => 2_000_000},
            "reasoning" => true,
            "effort_levels" => ["low", "high"],
            "release_date" => "2026-09-01"
          }
        }
      }
    }

    parsed = ModelManifest.parse_manifest(raw)

    assert parsed["openai"]["gpt-6-preview"] == %{
             context_limit: 512_000,
             reasoning: true,
             effort_levels: ["low", "medium", "high"],
             release_date: "2026-08-01"
           }

    assert parsed["openai"]["gpt-4o-mini-legacy"] == %{
             context_limit: 128_000,
             reasoning: false,
             effort_levels: [],
             release_date: "2024-07-18"
           }

    assert parsed["google-vertex"]["gemini-3.5-pro"] == %{
             context_limit: 2_000_000,
             reasoning: true,
             effort_levels: ["low", "high"],
             release_date: "2026-09-01"
           }
  end

  test "maps Brood provider IDs to models.dev provider keys" do
    assert ModelManifest.provider_key("openai") == "openai"
    assert ModelManifest.provider_key("anthropic") == "anthropic"
    assert ModelManifest.provider_key("google") == "google"
    assert ModelManifest.provider_key("vertex") == "google-vertex"
    assert ModelManifest.provider_key("zai") == "zai"
    assert ModelManifest.provider_key("xai") == "xai"
    assert ModelManifest.provider_key("openrouter") == "openrouter"
    assert ModelManifest.provider_key("fireworks") == "fireworks-ai"
    assert ModelManifest.provider_key("codex") == "openai"
    assert ModelManifest.provider_key("claude_code") == "anthropic"
    assert ModelManifest.provider_key("antigravity") == "google"
    assert ModelManifest.provider_key("unknown") == nil
  end

  test "refresh persists atomically, lookup respects 24h TTL, and test env never auto-fetches", %{
    manifest_path: manifest_path
  } do
    parent = self()
    t0 = 1_700_000_000

    http_get = fn url ->
      send(parent, {:fetched, url})

      {:ok,
       %{
         "google-vertex" => %{
           "models" => %{
             "gemini-4-pro" => %{
               "limit" => %{"context" => 1_500_000},
               "reasoning" => true,
               "release_date" => "2026-08-15"
             }
           }
         }
       }}
    end

    # Never auto-fetches without http_get in :test env
    assert ModelManifest.lookup("vertex", "gemini-4-pro", path: manifest_path, now: t0) == nil
    refute_received {:fetched, _}

    # Explicit refresh fetches and persists to disk
    assert {:ok, _} = ModelManifest.refresh(path: manifest_path, now: t0, http_get: http_get)
    assert_received {:fetched, "https://models.dev/api.json"}
    assert File.exists?(manifest_path)

    # Clear memory cache to verify disk persistence + TTL hit without network
    ModelManifest.clear_cache(path: manifest_path)

    assert %{
             context_limit: 1_500_000,
             reasoning: true,
             effort_levels: ["low", "medium", "high"],
             release_date: "2026-08-15"
           } = ModelManifest.lookup("vertex", "gemini-4-pro", path: manifest_path, now: t0 + 3600)

    refute_received {:fetched, _}

    # After 24h TTL expires without http_get in test env, returns nil (no network call)
    assert ModelManifest.lookup("vertex", "gemini-4-pro", path: manifest_path, now: t0 + 86_400) ==
             nil

    refute_received {:fetched, _}

    # After 24h TTL expires with http_get, re-fetches
    assert %{context_limit: 1_500_000} =
             ModelManifest.lookup("vertex", "gemini-4-pro",
               path: manifest_path,
               now: t0 + 86_400,
               http_get: http_get
             )

    assert_received {:fetched, "https://models.dev/api.json"}
  end

  test "falls back to stale cache when refresh fails and returns nil when no cache exists", %{
    manifest_path: manifest_path
  } do
    t0 = 1_700_000_000
    failing_http = fn _url -> {:error, :timeout} end

    assert {:error, :timeout} =
             ModelManifest.refresh(path: manifest_path, now: t0, http_get: failing_http)

    assert ModelManifest.lookup("zai", "glm-6",
             path: manifest_path,
             now: t0,
             http_get: failing_http
           ) == nil

    # Seed cache
    good_http = fn _url ->
      {:ok,
       %{
         "zai" => %{
           "models" => %{
             "glm-6" => %{"limit" => %{"context" => 2_000_000}, "reasoning" => true}
           }
         }
       }}
    end

    assert {:ok, _} = ModelManifest.refresh(path: manifest_path, now: t0, http_get: good_http)

    # Expired TTL + failing refresh still returns stale cached data
    assert %{context_limit: 2_000_000, reasoning: true} =
             ModelManifest.lookup("zai", "glm-6",
               path: manifest_path,
               now: t0 + 100_000,
               http_get: failing_http
             )
  end

  test "Curated.annotate/1 uses ModelManifest for reasoning effort and recent-release auto-promotion" do
    today = Date.utc_today()
    recent_date = Date.to_iso8601(Date.add(today, -30))
    old_date = Date.to_iso8601(Date.add(today, -365))

    http_get = fn _url ->
      {:ok,
       %{
         "openai" => %{
           "models" => %{
             "gpt-6-recent-reasoning" => %{
               "limit" => %{"context" => 400_000},
               "reasoning" => true,
               "release_date" => recent_date
             },
             "gpt-4-old-reasoning" => %{
               "limit" => %{"context" => 128_000},
               "reasoning" => true,
               "release_date" => old_date
             },
             "gpt-6-recent-chat" => %{
               "limit" => %{"context" => 256_000},
               "reasoning" => false,
               "release_date" => recent_date
             }
           }
         }
       }}
    end

    assert {:ok, _} = ModelManifest.refresh(http_get: http_get)

    recent_reasoning =
      Curated.annotate(%{provider: "openai", model: "gpt-6-recent-reasoning"})

    assert recent_reasoning.pinned == true
    assert recent_reasoning.effort_levels == ["low", "medium", "high"]

    old_reasoning = Curated.annotate(%{provider: "openai", model: "gpt-4-old-reasoning"})
    assert old_reasoning.pinned == false
    assert old_reasoning.effort_levels == ["low", "medium", "high"]

    recent_chat = Curated.annotate(%{provider: "openai", model: "gpt-6-recent-chat"})
    assert recent_chat.pinned == true
    assert recent_chat.effort_levels == []
  end

  test "Router.context_limit/2 falls back to ModelManifest for newly released models" do
    http_get = fn _url ->
      {:ok,
       %{
         "zai" => %{
           "models" => %{
             "glm-5.9-turbo" => %{"limit" => %{"context" => 524_288}, "reasoning" => true}
           }
         },
         "google-vertex" => %{
           "models" => %{
             "gemini-4-ultra" => %{"limit" => %{"context" => 2_097_152}, "reasoning" => true}
           }
         }
       }}
    end

    assert {:ok, _} = ModelManifest.refresh(http_get: http_get)

    assert Router.context_limit("zai", "glm-5.9-turbo") == 524_288
    assert Router.context_limit("vertex", "gemini-4-ultra") == 2_097_152
    assert Router.context_limit("zai", "nonexistent-model") == nil
  end
end
