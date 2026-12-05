defmodule Brood.Server.Provider.PinnedModelsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Dispatch
  alias Brood.Server.Provider.{Curated, ModelManifest, PinnedModels}

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "brood-pinned-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    System.put_env("BROOD_STATE_DIR", state)

    ModelManifest.clear_cache()

    on_exit(fn ->
      ModelManifest.clear_cache()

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

    {:ok, state: state}
  end

  test "persists pin and unpin overrides atomically", %{state: state} do
    assert PinnedModels.load() == %{"pinned" => [], "unpinned" => []}
    assert PinnedModels.override("openai", "gpt-5.2") == :default

    assert :ok = PinnedModels.set_pin("openai", "gpt-5.2", false)
    assert PinnedModels.override("openai", "gpt-5.2") == :unpinned
    assert File.exists?(Path.join(state, "pinned-models.json"))

    assert :ok = PinnedModels.set_pin("openai", "gpt-5.2", true)
    assert PinnedModels.override("openai", "gpt-5.2") == :pinned
    assert PinnedModels.load() == %{"pinned" => ["openai/gpt-5.2"], "unpinned" => []}
  end

  test "user pin/unpin overrides take precedence over static curated defaults and auto-promotion" do
    # Static curated model is pinned by default
    assert Curated.annotate(%{provider: "zai", model: "glm-5.2"}).pinned == true

    # Explicit unpin overrides static curated default
    assert :ok = PinnedModels.set_pin("zai", "glm-5.2", false)
    assert Curated.annotate(%{provider: "zai", model: "glm-5.2"}).pinned == false

    # Auto-promoted recent model in manifest
    recent_date = Date.to_iso8601(Date.add(Date.utc_today(), -5))

    ModelManifest.refresh(
      http_get: fn _ ->
        {:ok,
         %{
           "openai" => %{
             "models" => %{
               "gpt-6-auto" => %{
                 "limit" => %{"context" => 400_000},
                 "reasoning" => true,
                 "release_date" => recent_date
               }
             }
           }
         }}
      end
    )

    assert Curated.annotate(%{provider: "openai", model: "gpt-6-auto"}).pinned == true
    assert :ok = PinnedModels.set_pin("openai", "gpt-6-auto", false)
    assert Curated.annotate(%{provider: "openai", model: "gpt-6-auto"}).pinned == false

    # Uncurated model can be explicitly pinned
    assert Curated.annotate(%{provider: "openai", model: "gpt-custom-model"}).pinned == false
    assert :ok = PinnedModels.set_pin("openai", "gpt-custom-model", true)
    assert Curated.annotate(%{provider: "openai", model: "gpt-custom-model"}).pinned == true
  end

  test "models.pin RPC persists pin state and returns confirmation" do
    assert %{provider: "openai", model: "gpt-5.5-preview", pinned: true} =
             Dispatch.handle(%{
               "id" => "pin-1",
               "method" => "models.pin",
               "params" => %{
                 "provider" => "openai",
                 "model" => "gpt-5.5-preview",
                 "pinned" => true
               }
             })

    assert PinnedModels.override("openai", "gpt-5.5-preview") == :pinned
    assert Curated.annotate(%{provider: "openai", model: "gpt-5.5-preview"}).pinned == true

    assert %{provider: "openai", model: "gpt-5.5-preview", pinned: false} =
             Dispatch.handle(%{
               "id" => "pin-2",
               "method" => "models.pin",
               "params" => %{
                 "provider" => "openai",
                 "model" => "gpt-5.5-preview",
                 "pinned" => false
               }
             })

    assert PinnedModels.override("openai", "gpt-5.5-preview") == :unpinned
    assert Curated.annotate(%{provider: "openai", model: "gpt-5.5-preview"}).pinned == false
  end
end
