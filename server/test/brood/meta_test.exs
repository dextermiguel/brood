defmodule Brood.Server.MetaTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Credentials, Meta}
  alias Brood.Server.Provider.Router

  setup do
    old_key = System.get_env("META_API_KEY")
    old_state = System.get_env("BROOD_STATE_DIR")
    state = Path.join(System.tmp_dir!(), "meta-test-#{System.unique_integer([:positive])}")
    System.put_env("BROOD_STATE_DIR", state)
    File.mkdir_p!(state)

    on_exit(fn ->
      if old_key,
        do: System.put_env("META_API_KEY", old_key),
        else: System.delete_env("META_API_KEY")

      if old_state,
        do: System.put_env("BROOD_STATE_DIR", old_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state)
    end)

    :ok
  end

  test "Credentials.resolve resolves META_API_KEY from environment" do
    System.put_env("META_API_KEY", "meta-secret-123")

    assert {:ok, cred} = Credentials.resolve("meta")
    assert cred.key == "meta-secret-123"
    assert cred.source == :environment
  end

  test "Router supports meta and provides default model" do
    assert Router.supported?("meta") == true
    assert %{model: "muse-spark-1.3"} = Router.provider_default_model("meta")
    assert Router.context_limit("meta", "muse-spark-1.3") == 1_048_576
  end

  test "list_models returns fallback catalog when API is not reachable" do
    System.put_env("META_API_KEY", "meta-dummy-key")

    assert {:ok, %{models: models, source: :environment}} = Meta.list_models(timeout: 0)
    assert Enum.any?(models, &(&1.model == "muse-spark-1.3"))
    assert Enum.any?(models, &(&1.model == "muse-spark-1.3-contributor"))
  end

  test "context_limit reports default limit for muse models" do
    assert Meta.context_limit("muse-spark-1.3") == 1_048_576
    assert Meta.context_limit("unknown") == 1_048_576
  end
end
