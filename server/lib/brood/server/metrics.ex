defmodule Brood.Server.Metrics do
  @moduledoc """
  In-memory aggregation of the daemon's `:telemetry` events.

  Brood Agent ships no metrics backend and has no HTTP server: the operator surface
  is the same authenticated JSON-RPC socket the terminal already speaks, via
  the `server.metrics` method. This process owns that aggregation.

  Counters and bounded histograms live in public ETS so the emitting process
  writes them inline (telemetry handlers run in the caller), and the report is
  built on read. Nothing is persisted - a restarted daemon starts from zero,
  which is the honest thing for a process-lifetime gauge.
  """

  use GenServer

  @counters :brood_metrics_counters
  @samples :brood_metrics_samples
  @handler_id "brood-metrics"

  # Ring-buffered samples per histogram: enough for a stable p95 over a
  # session, small enough that an idle daemon never grows a memory tail.
  @histogram_size 256

  @events [
    [:brood, :eval, :stop],
    [:brood, :provider, :turn],
    [:brood, :agent, :start],
    [:brood, :prompt, :compose],
    [:brood, :transcript, :load],
    [:brood, :conversation, :open],
    [:brood, :conversation, :first_token],
    [:brood, :worktree_lock, :contended],
    [:brood, :conversation, :crashed]
  ]

  def events, do: @events

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Snapshot of every counter and histogram gathered since boot."
  def report do
    if tables_ready?() do
      counters = :ets.tab2list(@counters) |> Map.new()

      %{
        uptime_ms: uptime_ms(counters),
        eval: eval_report(counters),
        provider: provider_report(counters),
        agent: agent_report(counters),
        prompt: prompt_report(counters),
        transcript: transcript_report(counters),
        worktree_lock: lock_report(counters),
        conversation: conversation_report(counters)
      }
    else
      %{error: "metrics_unavailable"}
    end
  end

  @doc "Clears every counter and sample. Test and operator affordance."
  def reset do
    if tables_ready?() do
      :ets.delete_all_objects(@counters)
      :ets.delete_all_objects(@samples)
      :ets.insert(@counters, {:started_at, System.monotonic_time(:millisecond)})
    end

    :ok
  end

  @impl true
  def init(:ok) do
    ensure_tables()
    :ets.insert(@counters, {:started_at, System.monotonic_time(:millisecond)})

    # A previous incarnation that crashed never ran terminate/2, so its
    # handler id may still be attached to a dead table. Detaching first makes
    # attachment idempotent across restarts instead of a silent no-op.
    :telemetry.detach(@handler_id)
    :ok = :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil)

    {:ok, %{}}
  end

  @impl true
  def terminate(_reason, _state) do
    :telemetry.detach(@handler_id)
    :ok
  end

  @doc false
  def handle_event(event, measurements, metadata, _config) do
    record(event, measurements, metadata)
  rescue
    # A metrics write must never take down the process that was doing real
    # work, and a raising handler is detached by :telemetry for the rest of
    # the daemon's life. Swallow and keep the seam alive.
    ArgumentError -> :ok
  end

  defp record([:brood, :eval, :stop], measurements, metadata) do
    bump({:eval, :count})
    bump({:eval, :status, status_key(metadata[:status])})
    if measurements[:truncated], do: bump({:eval, :truncated})
    add({:eval, :output_bytes}, measurements[:output_bytes])
    observe({:eval, :duration_ms}, duration_ms(measurements))
  end

  defp record([:brood, :provider, :turn], measurements, metadata) do
    provider = to_string(metadata[:provider] || "unknown")
    bump({:provider, provider, :turns})

    for key <- [:input_tokens, :cache_read_tokens, :cache_creation_tokens, :output_tokens] do
      add({:provider, provider, key}, measurements[key])
    end

    observe({:provider, provider, :ttft_ms}, measurements[:ttft_ms])
    observe({:provider, provider, :duration_ms}, measurements[:duration_ms])
    observe({:provider, provider, :output_tokens_per_sec}, tokens_per_second(measurements))

    :ok
  end

  defp record([:brood, :agent, :start], measurements, metadata) do
    lifecycle = lifecycle_key(metadata[:lifecycle])
    bump({:agent, :starts})
    bump({:agent, lifecycle})
    observe({:agent, :start_duration_ms}, duration_ms(measurements))
  end

  defp record([:brood, :prompt, :compose], measurements, _metadata) do
    bump({:prompt, :compositions})
    add({:prompt, :bytes}, measurements[:bytes])
    observe({:prompt, :compose_duration_ms}, duration_ms(measurements))
  end

  defp record([:brood, :transcript, :load], measurements, metadata) do
    bump({:transcript, :loads})
    bump({:transcript, :status, transcript_status(metadata[:status])})
    add({:transcript, :bytes}, measurements[:bytes])
    observe({:transcript, :load_duration_ms}, duration_ms(measurements))
  end

  defp record([:brood, :conversation, :open], measurements, metadata) do
    bump({:conversation, :opens})
    if metadata[:woke?], do: bump({:conversation, :wakes})
    observe({:conversation, :open_duration_ms}, duration_ms(measurements))
  end

  defp record([:brood, :conversation, :first_token], measurements, _metadata) do
    bump({:conversation, :first_tokens})
    observe({:conversation, :submit_to_first_token_ms}, duration_ms(measurements))
  end

  defp record([:brood, :worktree_lock, :contended], measurements, _metadata) do
    bump({:worktree_lock, :contended})
    observe({:worktree_lock, :held_ms}, measurements[:held_ms])
  end

  defp record([:brood, :conversation, :crashed], _measurements, _metadata) do
    bump({:conversation, :crashed})
  end

  defp record(_event, _measurements, _metadata), do: :ok

  # Derived, not counted by the adapters: output tokens spread over the
  # settled wire duration. Nil stays nil so a round without timing never
  # reports a rate.
  defp tokens_per_second(measurements) do
    output = measurements[:output_tokens]
    duration = measurements[:duration_ms]

    if is_integer(output) and is_integer(duration) and duration > 0 do
      round(output * 1000 / duration)
    end
  end

  defp status_key(nil), do: "unknown"
  defp status_key(status) when is_atom(status) or is_binary(status), do: to_string(status)
  defp status_key(status), do: inspect(status)

  defp duration_ms(%{duration_ms: ms}) when is_integer(ms), do: ms

  defp duration_ms(%{duration: native}) when is_integer(native),
    do: System.convert_time_unit(native, :native, :millisecond)

  defp duration_ms(_measurements), do: nil

  defp bump(key), do: add(key, 1)

  defp add(_key, nil), do: :ok
  defp add(_key, 0), do: :ok

  defp add(key, value) when is_integer(value) do
    :ets.update_counter(@counters, key, value, {key, 0})
    :ok
  end

  defp add(_key, _value), do: :ok

  defp observe(_name, nil), do: :ok

  defp observe(name, value) when is_integer(value) do
    position =
      :ets.update_counter(
        @counters,
        {:histogram_position, name},
        1,
        {{:histogram_position, name}, 0}
      )

    :ets.insert(@samples, {{name, rem(position - 1, @histogram_size)}, value})
    :ok
  end

  defp observe(_name, _value), do: :ok

  defp eval_report(counters) do
    by_status =
      counters
      |> Enum.flat_map(fn
        {{:eval, :status, status}, value} -> [{status, value}]
        _ -> []
      end)
      |> Map.new()

    %{
      count: count(counters, {:eval, :count}),
      by_status: by_status,
      truncated: count(counters, {:eval, :truncated}),
      output_bytes: count(counters, {:eval, :output_bytes}),
      duration_ms: summary(counters, {:eval, :duration_ms})
    }
  end

  defp provider_report(counters) do
    counters
    |> Enum.flat_map(fn
      {{:provider, provider, key}, value} -> [{provider, {key, value}}]
      _ -> []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {provider, pairs} ->
      figures = Map.new(pairs)

      input = Map.get(figures, :input_tokens, 0)
      cache_read = Map.get(figures, :cache_read_tokens, 0)
      cache_creation = Map.get(figures, :cache_creation_tokens, 0)
      billed_input = input + cache_read + cache_creation

      {provider,
       %{
         turns: Map.get(figures, :turns, 0),
         input_tokens: input,
         cache_read_tokens: cache_read,
         cache_creation_tokens: cache_creation,
         output_tokens: Map.get(figures, :output_tokens, 0),
         cache_hit_rate: ratio(cache_read, billed_input),
         ttft_ms: summary(counters, {:provider, provider, :ttft_ms}),
         duration_ms: summary(counters, {:provider, provider, :duration_ms}),
         output_tokens_per_sec: summary(counters, {:provider, provider, :output_tokens_per_sec})
       }}
    end)
  end

  defp conversation_report(counters) do
    %{
      crashed: count(counters, {:conversation, :crashed}),
      opens: count(counters, {:conversation, :opens}),
      wakes: count(counters, {:conversation, :wakes}),
      first_tokens: count(counters, {:conversation, :first_tokens}),
      open_duration_ms: summary(counters, {:conversation, :open_duration_ms}),
      submit_to_first_token_ms: summary(counters, {:conversation, :submit_to_first_token_ms})
    }
  end

  defp prompt_report(counters) do
    %{
      compositions: count(counters, {:prompt, :compositions}),
      bytes: count(counters, {:prompt, :bytes}),
      compose_duration_ms: summary(counters, {:prompt, :compose_duration_ms})
    }
  end

  defp transcript_report(counters) do
    %{
      loads: count(counters, {:transcript, :loads}),
      loaded: count(counters, {:transcript, :status, :loaded}),
      missing: count(counters, {:transcript, :status, :missing}),
      errors: count(counters, {:transcript, :status, :error}),
      bytes: count(counters, {:transcript, :bytes}),
      load_duration_ms: summary(counters, {:transcript, :load_duration_ms})
    }
  end

  defp agent_report(counters) do
    %{
      starts: count(counters, {:agent, :starts}),
      creates: count(counters, {:agent, :create}),
      wakes: count(counters, {:agent, :wake}),
      start_duration_ms: summary(counters, {:agent, :start_duration_ms})
    }
  end

  defp lifecycle_key(:wake), do: :wake
  defp lifecycle_key(_), do: :create

  defp transcript_status(status) when status in [:loaded, :missing, :error], do: status
  defp transcript_status(_status), do: :error

  defp lock_report(counters) do
    %{
      contended: count(counters, {:worktree_lock, :contended}),
      held_ms: summary(counters, {:worktree_lock, :held_ms})
    }
  end

  defp count(counters, key), do: Map.get(counters, key, 0)

  defp ratio(_numerator, 0), do: 0.0
  defp ratio(numerator, denominator), do: Float.round(numerator / denominator, 4)

  defp summary(counters, name) do
    observed = count(counters, {:histogram_position, name})

    values =
      @samples
      |> :ets.match_object({{name, :_}, :_})
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort()

    case values do
      [] ->
        %{count: 0, p50: nil, p95: nil, max: nil, samples: 0}

      values ->
        %{
          count: observed,
          p50: percentile(values, 0.5),
          p95: percentile(values, 0.95),
          max: List.last(values),
          samples: length(values)
        }
    end
  end

  defp percentile(sorted, fraction) do
    index = round(fraction * (length(sorted) - 1))
    Enum.at(sorted, index)
  end

  defp uptime_ms(counters) do
    case Map.get(counters, :started_at) do
      nil -> 0
      started -> System.monotonic_time(:millisecond) - started
    end
  end

  defp tables_ready?, do: :ets.whereis(@counters) != :undefined

  defp ensure_tables do
    if :ets.whereis(@counters) == :undefined do
      :ets.new(@counters, [:named_table, :public, :set, write_concurrency: true])
    end

    if :ets.whereis(@samples) == :undefined do
      :ets.new(@samples, [:named_table, :public, :set, write_concurrency: true])
    end

    :ok
  end
end
