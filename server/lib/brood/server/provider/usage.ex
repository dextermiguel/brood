defmodule Brood.Server.Provider.Usage do
  @moduledoc """
  Canonical per-step and per-turn token usage normalization at the provider
  adapter boundary.

  Explicitly separates two quantities that stateful CLI runtimes often conflate:

    * **Context occupancy** (`context_tokens` / `cached_input_tokens`) — the
      prompt size of the *latest* LLM request, which drives the context meter
      and automatic handoff threshold.
    * **Turn billing** (`accumulate/1`) — the sum of tokens consumed across the
      LLM steps executed during *this* turn only, never cumulative across prior
      resumed turns in a CLI session.
  """

  defstruct context_tokens: 0,
            uncached_input_tokens: 0,
            cached_input_tokens: 0,
            cache_creation_tokens: 0,
            output_tokens: 0

  @type t :: %__MODULE__{
          context_tokens: non_neg_integer(),
          uncached_input_tokens: non_neg_integer(),
          cached_input_tokens: non_neg_integer(),
          cache_creation_tokens: non_neg_integer(),
          output_tokens: non_neg_integer()
        }

  @doc """
  Normalizes a single Antigravity (`agy`) usage payload.

  `agy` reports uncached prompt tokens in `"input_tokens"`, cached prompt
  tokens separately in `"cache_read_tokens"`, and sets `"total_tokens"` to
  `input_tokens + output_tokens` (excluding `cache_read_tokens`). Full prompt
  occupancy for a step is therefore `input_tokens + cache_read_tokens`.
  """
  @spec from_antigravity(map() | nil) :: t()
  def from_antigravity(usage) when is_map(usage) do
    uncached = non_neg(Map.get(usage, "input_tokens"))
    cache_read = non_neg(Map.get(usage, "cache_read_tokens"))
    output = non_neg(Map.get(usage, "output_tokens"))

    %__MODULE__{
      context_tokens: uncached + cache_read,
      uncached_input_tokens: uncached,
      cached_input_tokens: cache_read,
      cache_creation_tokens: 0,
      output_tokens: output
    }
  end

  def from_antigravity(_), do: %__MODULE__{}

  @doc """
  Normalizes a Claude Code usage payload, preferring the final iteration when
  `"iterations"` is present so context occupancy reflects the latest request.
  """
  @spec from_claude_code(map() | nil) :: t()
  def from_claude_code(usage) when is_map(usage) do
    step =
      case Map.get(usage, "iterations") do
        iterations when is_list(iterations) and iterations != [] -> List.last(iterations)
        _ -> usage
      end

    uncached = non_neg(Map.get(step, "input_tokens"))
    cache_read = non_neg(Map.get(step, "cache_read_input_tokens"))
    cache_creation = non_neg(Map.get(step, "cache_creation_input_tokens"))
    output = non_neg(Map.get(step, "output_tokens"))

    %__MODULE__{
      context_tokens: uncached + cache_read + cache_creation,
      uncached_input_tokens: uncached,
      cached_input_tokens: cache_read,
      cache_creation_tokens: cache_creation,
      output_tokens: output
    }
  end

  def from_claude_code(_), do: %__MODULE__{}

  @doc """
  Normalizes a Codex CLI (`codex exec --json` `turn.completed`) usage payload.

  Codex sums `input_tokens` across every model request inside a turn (and in
  some builds across resumed turns), so it represents turn billing rather than
  single-request context window occupancy. `context_tokens` is therefore left
  at `0` while `uncached_input_tokens`, `cached_input_tokens`, and
  `output_tokens` preserve the exact billing/telemetry split.
  """
  @spec from_codex(map() | nil) :: t()
  def from_codex(usage) when is_map(usage) do
    total_input = non_neg(Map.get(usage, "input_tokens"))
    cached = non_neg(Map.get(usage, "cached_input_tokens"))
    uncached = max(total_input - cached, 0)

    output =
      case non_neg(Map.get(usage, "output_tokens")) do
        0 -> non_neg(Map.get(usage, "reasoning_output_tokens"))
        n -> n
      end

    %__MODULE__{
      context_tokens: 0,
      uncached_input_tokens: uncached,
      cached_input_tokens: cached,
      cache_creation_tokens: 0,
      output_tokens: output
    }
  end

  def from_codex(_), do: %__MODULE__{}

  @doc """
  Sums a list of per-step usages from a single turn for telemetry / billing.
  """
  @spec accumulate([t()]) :: t()
  def accumulate(steps) when is_list(steps) do
    Enum.reduce(steps, %__MODULE__{}, fn %__MODULE__{} = step, acc ->
      %__MODULE__{
        context_tokens: step.context_tokens,
        uncached_input_tokens: acc.uncached_input_tokens + step.uncached_input_tokens,
        cached_input_tokens: acc.cached_input_tokens + step.cached_input_tokens,
        cache_creation_tokens: acc.cache_creation_tokens + step.cache_creation_tokens,
        output_tokens: acc.output_tokens + step.output_tokens
      }
    end)
  end

  @doc "Returns true when the usage carries any measured token count."
  @spec present?(t() | map() | nil) :: boolean()
  def present?(%__MODULE__{} = u) do
    u.context_tokens > 0 or u.output_tokens > 0
  end

  def present?(usage) when is_map(usage) and map_size(usage) > 0 do
    Enum.any?(
      [
        "input_tokens",
        "cached_input_tokens",
        "cache_read_tokens",
        "cache_read_input_tokens",
        "output_tokens",
        "reasoning_output_tokens"
      ],
      fn k -> non_neg(Map.get(usage, k)) > 0 end
    )
  end

  def present?(_), do: false

  @doc "Converts a canonical step usage into Conversation metadata fields."
  @spec to_metadata(t()) :: map()
  def to_metadata(%__MODULE__{} = u) do
    %{
      input_tokens: u.context_tokens,
      cached_input_tokens: u.cached_input_tokens,
      output_tokens: u.output_tokens
    }
  end

  @doc "Converts a canonical turn usage into telemetry measurement fields."
  @spec to_telemetry(t(), map()) :: map()
  def to_telemetry(%__MODULE__{} = u, timings \\ %{}) do
    base = %{
      input_tokens: u.uncached_input_tokens,
      cache_read_tokens: u.cached_input_tokens,
      output_tokens: u.output_tokens
    }

    base =
      if u.cache_creation_tokens > 0,
        do: Map.put(base, :cache_creation_tokens, u.cache_creation_tokens),
        else: base

    Map.merge(base, timings)
  end

  defp non_neg(n) when is_integer(n) and n > 0, do: n
  defp non_neg(_), do: 0
end
