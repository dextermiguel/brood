defmodule Brood.Server.AgentMetadataDefaultTest do
  use ExUnit.Case, async: false

  alias Brood.Server.AgentMetadata

  defp with_state_dir(prefix, fun) do
    state_dir = Path.join(System.tmp_dir!(), "#{prefix}-#{System.unique_integer([:positive])}")
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    fun.()
  end

  test "per-agent model switches do not rewrite install defaults" do
    with_state_dir("brood-model-default", fn ->
      :ok = AgentMetadata.create("selected-agent")
      before = AgentMetadata.defaults()

      :ok =
        AgentMetadata.update("selected-agent", %{
          provider: "codex",
          model: "gpt-5.6-terra"
        })

      assert %{provider: "codex", model: "gpt-5.6-terra"} = AgentMetadata.load("selected-agent")
      assert AgentMetadata.defaults().model == before.model
    end)
  end

  test "update_defaults seeds model/mode for future agents and ignores leftover classifier keys" do
    with_state_dir("brood-defaults-update", fn ->
      :ok = AgentMetadata.create("existing-agent")
      existing_before = AgentMetadata.load("existing-agent")

      assert {:ok, payload} =
               AgentMetadata.update_defaults(%{
                 provider: "codex",
                 model: "gpt-5.6-terra",
                 effort: "high",
                 permission_mode: "approve",
                 classifier_provider: "conversation",
                 classifier_model: "conversation"
               })

      assert payload.provider == "codex"
      assert payload.model == "gpt-5.6-terra"
      assert payload.effort == "high"
      assert payload.permission_mode == "approve"
      refute Map.has_key?(payload, :permission_classifier)
      refute Map.has_key?(payload, :classifier_provider)

      assert AgentMetadata.load("existing-agent") == existing_before

      :ok = AgentMetadata.create("future-agent")

      assert %{
               provider: "codex",
               model: "gpt-5.6-terra",
               effort: "high",
               permission_mode: "approve"
             } = AgentMetadata.load("future-agent")

      refute Map.has_key?(AgentMetadata.load("future-agent"), :classifier_provider)
    end)
  end

  test "Fast Mode defaults are retained per model" do
    with_state_dir("brood-fast-mode-default", fn ->
      :ok = AgentMetadata.create("selected-agent")
      :ok = AgentMetadata.update("selected-agent", %{provider: "codex", model: "gpt-5.6-terra"})
      :ok = AgentMetadata.update("selected-agent", %{fast_mode: true})
      :ok = AgentMetadata.update("selected-agent", %{model: "gpt-5.6-luna"})

      assert %{model: "gpt-5.6-luna", fast_mode: false} = AgentMetadata.load("selected-agent")

      :ok = AgentMetadata.update("selected-agent", %{model: "gpt-5.6-terra"})
      assert %{model: "gpt-5.6-terra", fast_mode: true} = AgentMetadata.load("selected-agent")

      assert {:ok, _} =
               AgentMetadata.update_defaults(%{provider: "codex", model: "gpt-5.6-terra"})

      :ok = AgentMetadata.create("future-agent")
      assert %{model: "gpt-5.6-terra", fast_mode: true} = AgentMetadata.load("future-agent")
    end)
  end

  test "per-agent permission mode does not rewrite install defaults" do
    with_state_dir("brood-permission-default", fn ->
      :ok = AgentMetadata.create("selected-agent")
      before = AgentMetadata.defaults().permission_mode

      :ok =
        AgentMetadata.update("selected-agent", %{permission_mode: "approve"})

      assert AgentMetadata.load("selected-agent").permission_mode == "approve"
      assert AgentMetadata.defaults().permission_mode == before

      :ok = AgentMetadata.create("future-agent")
      assert AgentMetadata.load("future-agent").permission_mode == before
    end)
  end

  test "effort defaults are retained per model and otherwise follow the provider" do
    with_state_dir("brood-effort-default", fn ->
      :ok = AgentMetadata.create("selected-agent")
      :ok = AgentMetadata.update("selected-agent", %{provider: "codex", model: "gpt-5.6-sol"})
      :ok = AgentMetadata.update("selected-agent", %{effort: "low"})

      # Grok has no saved preference: inherit xAI's documented default (high),
      # not the previous model's low.
      :ok = AgentMetadata.update("selected-agent", %{provider: "xai", model: "grok-4.5"})
      assert %{model: "grok-4.5", effort: "high"} = AgentMetadata.load("selected-agent")

      # Kimi K3 always thinks: provider default is xhigh (vendor max).
      :ok =
        AgentMetadata.update("selected-agent", %{
          provider: "openrouter",
          model: "moonshotai/kimi-k3"
        })

      assert %{model: "moonshotai/kimi-k3", effort: "xhigh"} =
               AgentMetadata.load("selected-agent")

      # Returning to sol restores the saved low.
      :ok = AgentMetadata.update("selected-agent", %{provider: "codex", model: "gpt-5.6-sol"})
      assert %{model: "gpt-5.6-sol", effort: "low"} = AgentMetadata.load("selected-agent")

      # An explicit effort in the same update as the model switch wins.
      :ok = AgentMetadata.update("selected-agent", %{model: "gpt-5.6-sol", effort: "medium"})
      assert %{effort: "medium"} = AgentMetadata.load("selected-agent")

      :ok = AgentMetadata.update("selected-agent", %{model: "gpt-5.6-sol", effort: "low"})

      assert {:ok, _} =
               AgentMetadata.update_defaults(%{provider: "codex", model: "gpt-5.6-sol"})

      :ok = AgentMetadata.create("future-agent")
      assert %{model: "gpt-5.6-sol", effort: "low"} = AgentMetadata.load("future-agent")
    end)
  end

  test "defaults() uses provider effort/fast_mode when no preference is saved" do
    with_state_dir("brood-provider-runtime-defaults", fn ->
      # OpenAI documents medium as the default across the gpt-5.6 family.
      assert {:ok, _} =
               AgentMetadata.update_defaults(%{provider: "codex", model: "gpt-5.6-luna"})

      assert %{effort: "medium", fast_mode: false} = AgentMetadata.defaults()

      # xAI documents high as Grok 4.5's default.
      assert {:ok, _} =
               AgentMetadata.update_defaults(%{provider: "xai", model: "grok-4.5"})

      assert %{effort: "high", fast_mode: false} = AgentMetadata.defaults()

      # Kimi K3 defaults to vendor max (Brood xhigh).
      assert {:ok, _} =
               AgentMetadata.update_defaults(%{
                 provider: "openrouter",
                 model: "moonshotai/kimi-k3"
               })

      assert %{effort: "xhigh", fast_mode: false} = AgentMetadata.defaults()

      # An explicit choice still overrides the provider default.
      assert {:ok, _} = AgentMetadata.update_defaults(%{effort: "low"})

      assert %{model: "moonshotai/kimi-k3", effort: "low"} = AgentMetadata.defaults()
    end)
  end

  test "context limit is remembered per model and falls back to the catalog" do
    with_state_dir("brood-context-limit", fn ->
      catalog = Brood.Server.Provider.Router.context_limit("xai", "grok-4.6")
      :ok = AgentMetadata.create("selected-agent")
      :ok = AgentMetadata.update("selected-agent", %{provider: "xai", model: "grok-4.6"})

      assert AgentMetadata.context_limit("xai", "grok-4.6") == catalog
      assert AgentMetadata.context_limit_override("xai", "grok-4.6") == nil

      :ok = AgentMetadata.update("selected-agent", %{context_limit: 200_000})
      assert AgentMetadata.context_limit("xai", "grok-4.6") == 200_000
      assert AgentMetadata.context_limit_override("xai", "grok-4.6") == 200_000
      # Other models keep the catalog window.
      assert AgentMetadata.context_limit("xai", "grok-4.5") ==
               Brood.Server.Provider.Router.context_limit("xai", "grok-4.5")

      assert {:ok, payload} = AgentMetadata.update_defaults(%{})

      assert payload.context_limit == nil or payload.model != "grok-4.6" or
               payload.context_limit == 200_000

      :ok = AgentMetadata.update("selected-agent", %{context_limit: nil})
      assert AgentMetadata.context_limit("xai", "grok-4.6") == catalog
      assert AgentMetadata.context_limit_override("xai", "grok-4.6") == nil
    end)
  end

  test "update_defaults records a context limit against the default model" do
    with_state_dir("brood-context-limit-defaults", fn ->
      assert {:ok, _} =
               AgentMetadata.update_defaults(%{provider: "xai", model: "grok-4.6"})

      assert {:ok, payload} = AgentMetadata.update_defaults(%{context_limit: 128_000})
      assert payload.context_limit == 128_000

      assert payload.catalog_context_limit ==
               Brood.Server.Provider.Router.context_limit("xai", "grok-4.6")

      assert AgentMetadata.context_limit("xai", "grok-4.6") == 128_000

      assert {:error, "invalid defaults"} =
               AgentMetadata.update_defaults(%{context_limit: 100})

      assert {:ok, cleared} = AgentMetadata.update_defaults(%{context_limit: nil})
      assert cleared.context_limit == nil

      assert AgentMetadata.context_limit("xai", "grok-4.6") ==
               Brood.Server.Provider.Router.context_limit("xai", "grok-4.6")
    end)
  end

  test "compact ratio is install-wide and rejects out-of-range values" do
    with_state_dir("brood-compact-ratio", fn ->
      assert AgentMetadata.compact_ratio() == 0.9

      assert {:ok, payload} = AgentMetadata.update_defaults(%{compact_ratio: 0.8})
      assert payload.compact_ratio == 0.8
      assert AgentMetadata.compact_ratio() == 0.8

      assert {:ok, percent} = AgentMetadata.update_defaults(%{compact_ratio: 70})
      assert_in_delta percent.compact_ratio, 0.7, 0.0001
      assert_in_delta AgentMetadata.compact_ratio(), 0.7, 0.0001

      assert {:error, "invalid defaults"} = AgentMetadata.update_defaults(%{compact_ratio: 0.2})
      assert {:error, "invalid defaults"} = AgentMetadata.update_defaults(%{compact_ratio: 100})
      assert_in_delta AgentMetadata.compact_ratio(), 0.7, 0.0001

      assert {:ok, restored} = AgentMetadata.update_defaults(%{compact_ratio: nil})
      assert restored.compact_ratio == 0.9
      assert AgentMetadata.compact_ratio() == 0.9
    end)
  end

  test "legacy handoff_ratio is migrated one way to compact_ratio" do
    with_state_dir("brood-compact-ratio-legacy", fn ->
      defaults_path = Path.join(System.fetch_env!("BROOD_STATE_DIR"), "defaults.json")
      File.mkdir_p!(Path.dirname(defaults_path))
      File.write!(defaults_path, Jason.encode!(%{"handoff_ratio" => 0.75}))

      assert AgentMetadata.compact_ratio() == 0.75
      migrated = defaults_path |> File.read!() |> Jason.decode!()
      assert migrated["compact_ratio"] == 0.75
      refute Map.has_key?(migrated, "handoff_ratio")
    end)
  end

  test "persistent effort survives reload and model switching, rejects invalid updates, and keeps unrelated edits unblocked" do
    alias Brood.Server.Codex

    with_state_dir("brood-persistent-metadata", fn ->
      previous_probe = Application.get_env(:brood_server, :codex_auth_probe)

      Application.put_env(:brood_server, :codex_auth_probe, fn _path ->
        {:ok, "Logged in using ChatGPT\n"}
      end)

      Codex.clear_discovered_models()

      on_exit(fn ->
        Codex.clear_discovered_models()

        if previous_probe,
          do: Application.put_env(:brood_server, :codex_auth_probe, previous_probe),
          else: Application.delete_env(:brood_server, :codex_auth_probe)
      end)

      catalog_json =
        Jason.encode!(%{
          "models" => [
            %{
              "slug" => "gpt-6.2-sol",
              "visibility" => "list",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [
                %{"effort" => "medium"},
                %{"effort" => "persistent"}
              ]
            },
            %{
              "slug" => "gpt-6.2-luna",
              "visibility" => "list",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [%{"effort" => "low"}, %{"effort" => "medium"}]
            }
          ]
        })

      assert {:ok, _} =
               Codex.list_models(
                 codex_executable: "/fake/codex",
                 models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
                 remember_discovered: true
               )

      assert :ok = AgentMetadata.create("p1")
      defaults_path = Path.join(System.fetch_env!("BROOD_STATE_DIR"), "defaults.json")
      defaults_before = if File.exists?(defaults_path), do: File.read!(defaults_path), else: nil

      assert :ok =
               AgentMetadata.pin_model("p1", %{
                 provider: "codex",
                 model: "gpt-6.2-sol",
                 effort: "persistent"
               })

      assert AgentMetadata.load("p1").effort == "persistent"

      assert if(File.exists?(defaults_path), do: File.read!(defaults_path), else: nil) ==
               defaults_before

      # Invalid persistent update leaves metadata unchanged
      assert {:error, msg} =
               AgentMetadata.update("p1", %{
                 provider: "codex",
                 model: "gpt-6.2-luna",
                 effort: "persistent"
               })

      assert msg =~ "does not advertise persistent"
      loaded = AgentMetadata.load("p1")
      assert loaded.model == "gpt-6.2-sol"
      assert loaded.effort == "persistent"

      # Record an ordinary effort preference first, then enable persistent on p1.
      # Persistent MUST remain strictly per-agent and NOT overwrite global effort_by_model.
      assert :ok =
               AgentMetadata.update("p1", %{
                 provider: "codex",
                 model: "gpt-6.2-sol",
                 effort: "high"
               })

      assert :ok =
               AgentMetadata.update("p1", %{
                 provider: "codex",
                 model: "gpt-6.2-sol",
                 effort: "persistent"
               })

      defaults_after_persist = defaults_path |> File.read!() |> Jason.decode!()
      assert get_in(defaults_after_persist, ["effort_by_model", "codex/gpt-6.2-sol"]) == "high"

      # Another agent switching to gpt-6.2-sol gets ordinary "high" (not "persistent"),
      # even when the Codex catalog is cold/cleared.
      assert :ok = AgentMetadata.create("p2")
      Codex.clear_discovered_models()
      assert :ok = AgentMetadata.update("p2", %{provider: "codex", model: "gpt-6.2-sol"})
      assert AgentMetadata.load("p2").effort == "high"

      # Defensive fallback: a legacy hand-edited "persistent" in effort_by_model is ignored
      # on model switch so switching does not fail or silently inherit persistent.
      legacy =
        Map.put(defaults_after_persist, "effort_by_model", %{"codex/gpt-6.2-sol" => "persistent"})

      File.write!(defaults_path, Jason.encode!(legacy))

      assert :ok =
               AgentMetadata.update("p2", %{provider: "anthropic", model: "claude-sonnet-4-6"})

      assert :ok = AgentMetadata.update("p2", %{provider: "codex", model: "gpt-6.2-sol"})
      refute AgentMetadata.load("p2").effort == "persistent"

      # Unrelated metadata edits remain allowed even after catalog clears
      Codex.clear_discovered_models()
      assert :ok = AgentMetadata.update("p1", %{description: "still editable"})
      assert AgentMetadata.load("p1").description == "still editable"

      # Provider Router rejects persistent on non-codex callers bypassing AgentMetadata
      assert {:error, router_msg} =
               Brood.Server.Provider.Router.complete(
                 "anthropic",
                 [%{role: "user", text: "hi"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 model: "claude-sonnet-4-6",
                 effort: "persistent"
               )

      assert router_msg =~ "persistent effort is only supported on Codex"
    end)
  end
end
