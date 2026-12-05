defmodule Brood.Server.MetricsTimingTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Metrics

  setup do
    Metrics.reset()
    on_exit(fn -> Metrics.reset() end)
    :ok
  end

  test "a timed provider turn lands in ttft, duration, and tok/s histograms" do
    provider = "timing-33666"

    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: 10,
        cache_read_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens: 40,
        ttft_ms: 80,
        duration_ms: 1000
      },
      %{provider: provider, model: "test-model"}
    )

    report = Metrics.report().provider[provider]
    assert report.ttft_ms.max == 80
    assert report.ttft_ms.count == 1
    assert report.duration_ms.max == 1000
    assert report.output_tokens_per_sec.max == 40
  end

  test "a turn without timings does not report a zero rate" do
    provider = "timing-33730"

    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: 10,
        cache_read_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens: 40
      },
      %{provider: provider, model: "test-model"}
    )

    report = Metrics.report().provider[provider]
    assert report.turns == 1
    assert report.output_tokens == 40
    assert report.ttft_ms.count == 0
    assert report.ttft_ms.p50 == nil
    assert report.duration_ms.count == 0
    assert report.output_tokens_per_sec.count == 0
    assert report.output_tokens_per_sec.p50 == nil
  end
end
