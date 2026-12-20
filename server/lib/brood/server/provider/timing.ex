defmodule Brood.Server.Provider.Timing do
  @moduledoc """
  Wall-clock timing for one provider wire round: time to first streamed token
  (TTFT) and total round duration, in milliseconds.

  Adapters stamp `now/0` when the request begins, stamp first-token `now/0`
  when the first content delta arrives from the stream, and call `measure/3`
  when the round settles. Every input is nil-tolerant so a round whose
  stream produced nothing (or an adapter fallback with no stamp) yields nil
  fields rather than a bogus zero - absence and speed are different claims.

  Monotonic time is the only sane clock here: the figures are differences
  within one BEAM run and must not jump with wall-clock adjustments.
  """

  @doc "Monotonic millisecond stamp."
  def now, do: System.monotonic_time(:millisecond)

  @doc """
  Builds the `%{ttft_ms: t, duration_ms: d}` pair from the stamps. Either
  figure is nil when its stamps are missing.
  """
  def measure(started_at, first_at, finished_at) do
    %{
      ttft_ms: diff(started_at, first_at),
      duration_ms: diff(started_at, finished_at)
    }
  end

  @doc """
  Stamps `:t_first` into an accumulator map on the first content delta,
  leaving an already-stamped accumulator untouched (only the first token
  defines TTFT).
  """
  def stamp_first(state) do
    case Map.get(state, :t_first) do
      nil -> Map.put(state, :t_first, now())
      _ -> state
    end
  end

  @doc """
  Output tokens per second over a measured duration. Nil unless both a
  positive token count and a positive duration were measured: a missing
  figure is not a zero rate.
  """
  def tokens_per_second(output_tokens, duration_ms)
      when is_integer(output_tokens) and output_tokens > 0 and is_integer(duration_ms) and
             duration_ms > 0,
      do: round(output_tokens * 1000 / duration_ms)

  def tokens_per_second(_output_tokens, _duration_ms), do: nil

  defp diff(started_at, other) when is_integer(started_at) and is_integer(other),
    do: max(other - started_at, 0)

  defp diff(_started_at, _other), do: nil
end
