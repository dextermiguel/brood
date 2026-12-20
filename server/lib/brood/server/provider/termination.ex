defmodule Brood.Server.Provider.Termination do
  @moduledoc """
  Why a provider round ended, normalized across every provider adapter.

  Providers do not report a tripped safeguard as an HTTP error. Anthropic
  answers 200 with `stop_reason: "refusal"` and an empty content array; the
  OpenAI Responses API answers 200 with `status: "incomplete"` and
  `incomplete_details.reason: "content_filter"`; Claude Code exits 0 with a
  result event carrying `is_error`. An adapter that reads only the body's text
  therefore sees the same thing in all three cases - nothing - and reports the
  generic "returned no text", which is indistinguishable from a transient
  empty round and gets retried against a trigger that is deterministic.

  This module is the one place that decides what a native terminating signal
  means. `normalize/2` maps a provider's own vocabulary onto a `:kind`,
  `retryable?/1` says whether re-requesting the identical payload could ever
  produce a different answer, and `message/1` renders the reason for the
  transcript so a refusal reads as a refusal.
  """

  @enforce_keys [:provider, :kind]
  defstruct [:provider, :kind, :raw, :detail]

  @type kind ::
          :refusal
          | :content_filter
          | :max_tokens
          | :context_overflow
          | :error
          | :empty

  @type t :: %__MODULE__{
          provider: String.t(),
          kind: kind(),
          raw: String.t() | nil,
          detail: String.t() | nil
        }

  # Native terminating signals, per provider vocabulary. Anything absent from
  # this table is an empty round of unknown cause, which is the only kind worth
  # retrying.
  @signals %{
    # Anthropic Messages API: message_delta.delta.stop_reason
    "refusal" => :refusal,
    "model_context_window_exceeded" => :context_overflow,
    "max_tokens" => :max_tokens,
    # OpenAI Responses API: incomplete_details.reason / response.status
    "content_filter" => :content_filter,
    "max_output_tokens" => :max_tokens,
    # OpenAI Chat Completions API: choices[].finish_reason
    "length" => :max_tokens,
    "failed" => :error,
    "cancelled" => :error,
    # Claude Code CLI: result event subtype
    "error_max_turns" => :error,
    "error_during_execution" => :error,
    # Gemini GenerateContent: finishReason / promptFeedback.blockReason
    "SAFETY" => :content_filter,
    "PROHIBITED_CONTENT" => :content_filter,
    "BLOCKLIST" => :content_filter,
    "SPII" => :content_filter,
    "RECITATION" => :content_filter,
    "MAX_TOKENS" => :max_tokens,
    "MALFORMED_FUNCTION_CALL" => :error
  }

  @doc """
  Builds a termination from a provider's native signal.

  `raw` is the provider's own token (`"refusal"`, `"content_filter"`,
  `"error_max_turns"`, ...) or nil when the round simply came back empty with
  no signal at all. `detail` carries any provider-supplied prose.

  `fallback` is the kind to assume when the provider's token is absent from the
  table above. It defaults to `:empty`, which keeps an unrecognized signal
  retryable - correct for a provider that simply went quiet. An adapter that
  already knows the round failed (Claude Code's `is_error`, say) passes
  `:error` instead, so a token this table has not learned yet cannot be
  mistaken for a transient blank round. The provider's real token is preserved
  in `raw` either way.
  """
  @spec normalize(String.t(), String.t() | nil, String.t() | nil, kind()) :: t()
  def normalize(provider, raw, detail \\ nil, fallback \\ :empty) when is_binary(provider) do
    %__MODULE__{
      provider: provider,
      kind: kind_of(raw, fallback),
      raw: normalize_raw(raw),
      detail: normalize_detail(detail)
    }
  end

  defp kind_of(raw, fallback) when is_binary(raw), do: Map.get(@signals, raw, fallback)
  defp kind_of(_raw, fallback), do: fallback

  defp normalize_raw(raw) when is_binary(raw) and raw != "", do: raw
  defp normalize_raw(_raw), do: nil

  defp normalize_detail(detail) when is_binary(detail) do
    case String.trim(detail) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, 500)
    end
  end

  defp normalize_detail(_detail), do: nil

  @doc """
  Whether re-sending the identical payload could produce a different result.

  Only `:empty` is retryable. A refusal, a content filter, a context overflow
  or a hard provider error is a deterministic function of the input: retrying
  burns a round, re-trips the same safeguard, and buries the reason under a
  repeated generic failure.
  """
  @spec retryable?(t()) :: boolean()
  def retryable?(%__MODULE__{kind: :empty}), do: true
  def retryable?(%__MODULE__{}), do: false

  @doc """
  The reason as it should read in the transcript.
  """
  @spec message(t()) :: String.t()
  def message(%__MODULE__{} = termination) do
    [headline(termination), raw_suffix(termination), detail_suffix(termination)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("")
  end

  defp headline(%{provider: provider, kind: :refusal}),
    do: "#{provider} refused the request"

  defp headline(%{provider: provider, kind: :content_filter}),
    do: "#{provider} stopped the response on a content filter"

  defp headline(%{provider: provider, kind: :max_tokens}),
    do: "#{provider} hit its output token limit"

  defp headline(%{provider: provider, kind: :context_overflow}),
    do: "#{provider} rejected the request: context window exceeded"

  defp headline(%{provider: provider, kind: :error}),
    do: "#{provider} ended the turn with an error"

  defp headline(%{provider: provider, kind: :empty}),
    do: "#{provider} returned no text"

  @doc """
  Reads a loop error reason as a termination, or nil when it is not one.

  Adapters that have been taught to report a native signal return a struct.
  A legacy adapter still returns the bare "<provider> returned no text"
  string, which is preserved here as an unknown-cause empty round so its
  retry behaviour does not change until that adapter is converted.
  """
  @spec coerce(term()) :: t() | nil
  def coerce(%__MODULE__{} = termination), do: termination

  def coerce(reason) when is_binary(reason) do
    if String.contains?(reason, "returned no text") do
      %__MODULE__{provider: legacy_provider(reason), kind: :empty, raw: nil, detail: nil}
    end
  end

  def coerce(_reason), do: nil

  defp legacy_provider(reason) do
    case String.split(reason, " returned no text", parts: 2) do
      [provider | _] when provider != "" -> provider
      _ -> "provider"
    end
  end

  @doc """
  Renders any loop error reason as transcript prose.
  """
  @spec describe(term()) :: String.t()
  def describe(%__MODULE__{} = termination), do: message(termination)
  def describe(reason) when is_binary(reason), do: reason
  def describe(reason), do: inspect(reason)

  defp raw_suffix(%{raw: nil}), do: nil
  defp raw_suffix(%{kind: :empty}), do: nil
  defp raw_suffix(%{raw: raw}), do: " (#{raw})"

  defp detail_suffix(%{detail: nil}), do: nil
  defp detail_suffix(%{detail: detail}), do: ": " <> detail
end
