defmodule Brood.Server.Provider.TimingTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Provider.Timing

  test "measure yields nil when either stamp is missing" do
    assert Timing.measure(nil, nil, nil) == %{ttft_ms: nil, duration_ms: nil}
    assert Timing.measure(10, nil, 25) == %{ttft_ms: nil, duration_ms: 15}
    assert Timing.measure(10, 18, nil) == %{ttft_ms: 8, duration_ms: nil}
  end

  test "measure clamps inverted stamps to zero rather than going negative" do
    assert Timing.measure(20, 10, 15) == %{ttft_ms: 0, duration_ms: 0}
  end

  test "stamp_first writes t_first when the key is missing or nil" do
    stamped = Timing.stamp_first(%{t_start: 1})
    assert is_integer(stamped.t_first)

    seeded = Timing.stamp_first(%{t_first: nil, t_start: 1})
    assert is_integer(seeded.t_first)

    again = Timing.stamp_first(seeded)
    assert again.t_first == seeded.t_first
  end
end
