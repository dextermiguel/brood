defmodule Brood.Server.ProviderModelCatalogLiveTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Anthropic, OpenRouter, XAI}
  alias Brood.Server.Provider.Router

  @moduletag :live
  @moduletag timeout: 60_000

  setup do
    state =
      Path.join(System.tmp_dir!(), "brood-model-live-#{System.unique_integer([:positive])}")

    ambient = Application.get_env(:brood_server, :ambient_live_keys, %{})
    Enum.each(ambient, fn {var, val} -> System.put_env(var, val) end)

    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state)
    File.mkdir_p!(state)
    Router.clear_remembered_limits()

    on_exit(fn ->
      Enum.each(ambient, fn {var, _val} -> System.delete_env(var) end)
      Router.clear_remembered_limits()
      File.rm_rf(state)

      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)

    :ok
  end

  @tag :live_anthropic
  test "live anthropic catalog returns ids, display names, and max_input_tokens" do
    unless present?("ANTHROPIC_API_KEY"), do: flunk("ANTHROPIC_API_KEY not set")

    assert {:ok, %{models: models}} = Anthropic.list_models()
    assert length(models) >= 1

    assert Enum.all?(models, fn model ->
             is_binary(model.model) and is_binary(model.hint) and is_integer(model.context_limit) and
               model.context_limit > 0
           end)

    refute Enum.any?(models, &String.contains?(&1.model, " "))
  end

  @tag :live_openrouter
  test "live openrouter catalog returns tool-capable models with context_length" do
    unless present?("OPENROUTER_API_KEY"), do: flunk("OPENROUTER_API_KEY not set")

    assert {:ok, %{models: models}} = OpenRouter.list_models()
    assert length(models) >= 10
    assert Enum.all?(models, &String.contains?(&1.model, "/"))
    assert Enum.all?(models, &(&1.context_limit >= 1_000))
  end

  @tag :live_xai
  test "live xai catalog returns grok models with context_length" do
    unless present?("XAI_API_KEY"), do: flunk("XAI_API_KEY not set")

    assert {:ok, %{models: models}} = XAI.list_models()
    assert length(models) >= 1
    assert Enum.all?(models, &String.starts_with?(&1.model, "grok"))
    assert Enum.all?(models, &(&1.context_limit >= 1_000))
  end

  @tag :live_router
  test "live router available_models includes detailed rows for configured providers" do
    configured =
      [
        {"anthropic", "ANTHROPIC_API_KEY"},
        {"openrouter", "OPENROUTER_API_KEY"},
        {"xai", "XAI_API_KEY"}
      ]
      |> Enum.filter(fn {_provider, env} -> present?(env) end)
      |> Enum.map(&elem(&1, 0))

    if configured == [], do: flunk("no provider API keys set")

    models = Router.available_models(timeout: 30_000)

    Enum.each(configured, fn provider ->
      rows = Enum.filter(models, &(&1.provider == provider and &1.available))
      assert length(rows) >= 1, "#{provider} should contribute live models"
      assert Enum.all?(rows, &is_integer(&1.context_limit))
      assert Enum.all?(rows, &(is_binary(&1.hint) and &1.hint != ""))
    end)
  end

  defp present?(name) do
    case System.get_env(name) do
      key when is_binary(key) and key != "" -> true
      _ -> false
    end
  end
end
