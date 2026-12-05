defmodule Brood.Server.ZAIRegistryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.{Curated, Router}

  setup do
    state =
      Path.join(System.tmp_dir!(), "brood-zai-registry-#{System.unique_integer([:positive])}")

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("ZAI_API_KEY")

    System.put_env("BROOD_STATE_DIR", state)
    System.delete_env("ZAI_API_KEY")

    on_exit(fn ->
      File.rm_rf(state)
      restore_env("BROOD_STATE_DIR", previous_state)
      restore_env("ZAI_API_KEY", previous_key)
    end)

    :ok
  end

  test "stored Z.ai credentials override ambient keys without leaking into status" do
    System.put_env("ZAI_API_KEY", "ambient-zai-key")
    assert {:ok, %{key: "ambient-zai-key", source: :environment}} = Credentials.resolve("zai")

    assert :ok = Credentials.put("zai", "stored-zai-key")
    assert {:ok, %{key: "stored-zai-key", source: :stored}} = Credentials.resolve("zai")

    status = Credentials.provider_status("zai")
    assert status.configured
    assert status.env == "ZAI_API_KEY"
    assert status.source == :stored
    refute inspect(status) =~ "stored-zai-key"
  end

  test "Z.ai is selectable offline with its verified context and reasoning controls" do
    assert Router.supported?("zai")
    assert %{provider: "zai", model: "glm-5.2"} = Router.provider_default_model("zai")
    assert Router.context_limit("zai", "glm-5.2") == 1_000_000

    model = Enum.find(Router.known_models(), &(&1.provider == "zai" and &1.model == "glm-5.2"))
    assert model.context_limit == 1_000_000

    annotated = Curated.annotate(Map.put(model, :available, true))
    assert annotated.pinned
    assert annotated.default_effort == "xhigh"
    assert annotated.effort_levels == ["low", "medium", "high", "xhigh"]
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
