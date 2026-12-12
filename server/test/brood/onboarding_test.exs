defmodule Brood.Server.OnboardingTest do
  use ExUnit.Case, async: false
  alias Brood.Server.Onboarding

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "brood-onboarding-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    prior = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", dir)
    File.mkdir_p!(dir)

    on_exit(fn ->
      case prior do
        nil ->
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

        value ->
          System.put_env("BROOD_STATE_DIR", value)
      end

      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  test "starts incomplete and records a completion stamp", %{dir: dir} do
    refute Onboarding.completed?()
    assert Onboarding.status() == %{completed: false, path: Path.join(dir, "onboarding.json")}

    assert :ok = Onboarding.complete()
    assert Onboarding.completed?()

    {:ok, contents} = File.read(Onboarding.path())
    assert {:ok, %{"completed_at" => stamp}} = Jason.decode(contents)
    assert stamp != ""
  end

  test "curation needs affirmative, readable consent for this feature version", %{dir: dir} do
    alias Brood.Server.Curator
    original = Application.fetch_env!(:brood_server, :curator)
    on_exit(fn -> Application.put_env(:brood_server, :curator, original) end)
    Application.put_env(:brood_server, :curator, true)

    refute Curator.enabled?()
    :ok = Onboarding.decide(:curator, true, true)
    assert Curator.enabled?()
    :ok = Onboarding.decide(:curator, false, false)
    refute Curator.enabled?()

    for contents <- ["{", ~s({"version":0,"enabled":true}), ~s({"version":1,"enabled":"true"})] do
      File.write!(Path.join(dir, "onboarding-curator.json"), contents)
      refute Curator.enabled?()
    end
  end

  test "complete is idempotent and keeps the original stamp" do
    assert :ok = Onboarding.complete()
    {:ok, first} = File.read(Onboarding.path())

    assert :ok = Onboarding.complete()
    {:ok, second} = File.read(Onboarding.path())
    assert first == second
  end
end
