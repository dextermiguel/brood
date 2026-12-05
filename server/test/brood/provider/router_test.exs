defmodule Brood.Server.Provider.RouterTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.Router

  test "known_models is the offline seed catalog, deterministic and network-free" do
    known = Router.known_models()

    # Seed entries are always present regardless of remembered live state.
    assert Enum.any?(known, &(&1.provider == "codex" and &1.model == "gpt-5.6-luna"))
    assert Enum.any?(known, &(&1.provider == "xai" and &1.model == "grok-4.5"))
    assert Enum.any?(known, &(&1.provider == "openai" and &1.model == "gpt-5.2"))
    assert Enum.any?(known, &(&1.provider == "openrouter" and &1.model == "openai/gpt-5.2"))

    # Pure function of seed + remembered state: repeated calls agree and the
    # catalog has no duplicate provider/model pairs.
    assert known == Router.known_models()
    assert Enum.uniq_by(known, &{&1.provider, &1.model}) |> length() == length(known)
  end

  test "only registered providers can be dispatched" do
    assert Router.supported?("codex")
    assert Router.supported?("openai")
    assert Router.supported?("anthropic")
    assert Router.supported?("xai")
    assert Router.supported?("openrouter")

    assert {:error, "unsupported provider: \"not-real\""} =
             Router.complete(
               "not-real",
               [],
               self(),
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               []
             )
  end
end
