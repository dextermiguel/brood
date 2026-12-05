defmodule Brood.Server.TeamoRouterRegistryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Credentials
  alias Brood.Server.Provider.{Curated, Router}

  setup do
    state =
      Path.join(System.tmp_dir!(), "brood-teamo-registry-#{System.unique_integer([:positive])}")

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TEAMOROUTER_API_KEY")

    System.put_env("BROOD_STATE_DIR", state)
    System.delete_env("TEAMOROUTER_API_KEY")

    on_exit(fn ->
      File.rm_rf(state)
      restore_env("BROOD_STATE_DIR", previous_state)
      restore_env("TEAMOROUTER_API_KEY", previous_key)
    end)

    :ok
  end

  test "an ambient TeamoRouter key makes the provider resolve and appear in the catalog" do
    refute match?({:ok, _}, Credentials.resolve("teamorouter"))

    System.put_env("TEAMOROUTER_API_KEY", "ambient-teamo-key")

    assert {:ok, %{key: "ambient-teamo-key", source: :environment}} =
             Credentials.resolve("teamorouter")

    status = Credentials.provider_status("teamorouter")
    assert status.configured
    assert status.source == :environment
    refute inspect(status) =~ "ambient-teamo-key"

    assert :ok = Credentials.put("teamorouter", "stored-teamo-key")
    assert {:ok, %{key: "stored-teamo-key", source: :stored}} = Credentials.resolve("teamorouter")
    refute inspect(Credentials.provider_status("teamorouter")) =~ "stored-teamo-key"
  end

  test "TeamoRouter is selectable offline once a key is present" do
    System.put_env("TEAMOROUTER_API_KEY", "ambient-teamo-key")

    assert Router.supported?("teamorouter")

    assert %{provider: "teamorouter", model: "gpt-5.6-sol"} =
             Router.provider_default_model("teamorouter")

    model =
      Enum.find(
        Router.known_models(),
        &(&1.provider == "teamorouter" and &1.model == "gpt-5.6-sol")
      )

    assert model.context_limit == 1_050_000

    annotated = Curated.annotate(Map.put(model, :available, true))
    assert annotated.pinned
    assert annotated.fast_mode

    models =
      Router.available_models(request: fn _ -> {:ok, %{status: 503, body: "offline"}} end)

    assert Enum.any?(
             models,
             &(&1.provider == "teamorouter" and &1.available and &1.model == "gpt-5.6-sol")
           )
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
