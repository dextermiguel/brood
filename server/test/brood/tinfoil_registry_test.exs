defmodule Brood.Server.TinfoilRegistryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.{Curated, Router}

  setup do
    state =
      Path.join(
        System.tmp_dir!(),
        "brood-tinfoil-registry-#{System.unique_integer([:positive])}"
      )

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TINFOIL_API_KEY")

    System.put_env("BROOD_STATE_DIR", state)
    System.delete_env("TINFOIL_API_KEY")

    on_exit(fn ->
      File.rm_rf(state)
      restore_env("BROOD_STATE_DIR", previous_state)
      restore_env("TINFOIL_API_KEY", previous_key)
    end)

    :ok
  end

  test "stored Tinfoil credentials override ambient keys without leaking into status" do
    System.put_env("TINFOIL_API_KEY", "ambient-tinfoil-key")

    assert {:ok, %{key: "ambient-tinfoil-key", source: :environment}} =
             Credentials.resolve("tinfoil")

    assert :ok = Credentials.put("tinfoil", "stored-tinfoil-key")
    assert {:ok, %{key: "stored-tinfoil-key", source: :stored}} = Credentials.resolve("tinfoil")

    status = Credentials.provider_status("tinfoil")
    assert status.configured
    assert status.env == "TINFOIL_API_KEY"
    assert status.source == :stored
    refute inspect(status) =~ "stored-tinfoil-key"
  end

  test "Tinfoil is selectable offline with verified enclave defaults and curated capabilities" do
    assert Router.supported?("tinfoil")

    assert %{provider: "tinfoil", model: "kimi-k3-1-pro"} =
             Router.provider_default_model("tinfoil")

    assert Router.context_limit("tinfoil", "kimi-k3-1-pro") == 1_000_000
    assert Router.context_limit("tinfoil", "glm-5-3") == 1_000_000

    model =
      Enum.find(
        Router.known_models(),
        &(&1.provider == "tinfoil" and &1.model == "kimi-k3-1-pro")
      )

    assert model.context_limit == 1_000_000

    annotated = Curated.annotate(Map.put(model, :available, true))
    assert annotated.pinned
    assert annotated.default_effort == "high"
    assert annotated.effort_levels == ["low", "medium", "high", "xhigh"]
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
