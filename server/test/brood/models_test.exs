defmodule Brood.ModelsTest do
  use ExUnit.Case, async: true

  test "Brood.models/1 filters by provider or query and caps output size" do
    all = Brood.models(live: false, per_provider: 2, limit: 5)
    assert length(all.models) <= 5
    assert is_map(all.providers)
    refute Map.has_key?(all, :aliases)

    by_provider = Brood.models("claude_code", live: false)
    assert by_provider.models != []
    assert Enum.all?(by_provider.models, &(&1.provider == "claude_code"))

    by_query = Brood.models(live: false, query: "claude")
    assert by_query.models != []

    assert Enum.all?(by_query.models, fn m ->
             String.contains?(String.downcase(m.provider), "claude") or
               String.contains?(String.downcase(m.model), "claude") or
               String.contains?(String.downcase(m[:hint] || ""), "claude")
           end)
  end
end
