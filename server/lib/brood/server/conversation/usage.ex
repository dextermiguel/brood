defmodule Brood.Server.Conversation.Usage do
  @moduledoc false
  # Pure metadata / usage / context-bar accounting for Conversation.

  alias Brood.Server.{AgentMetadata, ContextTokens, Todo}
  alias Brood.Server.Conversation.Projection

  @provider_usage_keys [:input_tokens, :cached_input_tokens, :output_tokens]

  def provider_usage_keys, do: @provider_usage_keys

  def merge_provider_metadata(current, incoming, provider) do
    carried =
      if provider && current[:provider] && provider != current[:provider],
        do: Map.drop(current, @provider_usage_keys ++ [:input_tokens_source]),
        else: current

    merged =
      Map.merge(carried, Map.drop(incoming, [:billed_input_tokens, :billed_cached_input_tokens]))

    # A provider-reported figure and this server's chars/4 estimate are not the
    # same kind of number, and the estimate silently replaces the measurement on
    # every context resync. Recording which one is in :input_tokens lets a
    # reader (Brood.context/0, the terminal) say "measured" or "estimated"
    # instead of implying precision the figure may not have.
    if is_integer(incoming[:input_tokens]),
      do: Map.put(merged, :input_tokens_source, :measured),
      else: merged
  end

  def merge_metadata_after_projection(state, incoming) do
    context_keys = @provider_usage_keys ++ [:input_tokens_source]
    projected_context = Map.take(state.metadata, context_keys)

    state.metadata
    |> merge_provider_metadata(
      Map.drop(incoming, context_keys),
      incoming[:provider] || state.settings.provider
    )
    |> Map.merge(projected_context)
    |> put_effective_context_limit(state)
  end

  def projection_invalidated?(%{task: task}) when is_map(task),
    do: Map.get(task, :projection_invalidated, false)

  def projection_invalidated?(_state), do: false

  def measured_usage?(incoming) when is_map(incoming) do
    is_integer(incoming[:input_tokens]) and
      incoming[:input_tokens_source] not in [:estimated, "estimated"]
  end

  def measured_usage?(_incoming), do: false

  def account_usage(metadata, incoming) do
    if measured_usage?(incoming) do
      input = incoming[:billed_input_tokens] || incoming[:input_tokens]
      cache = incoming[:billed_cached_input_tokens] || incoming[:cached_input_tokens] || 0
      output = incoming[:output_tokens] || 0
      # All providers report total prompt tokens (including cached) in
      # input_tokens so input >= cache; keep the fallback for legacy records.
      billed = if cache > 0 and input < cache, do: input + cache, else: input

      metadata
      |> Map.put(:usage_input_tokens, (metadata[:usage_input_tokens] || 0) + billed)
      |> Map.put(:usage_cache_tokens, (metadata[:usage_cache_tokens] || 0) + cache)
      |> Map.put(:usage_output_tokens, (metadata[:usage_output_tokens] || 0) + output)
      |> Map.put(:usage_turns, (metadata[:usage_turns] || 0) + 1)
    else
      metadata
    end
  end

  def strip_provider_context_limit(metadata) when is_map(metadata) do
    Map.drop(metadata, [:context_limit, "context_limit"])
  end

  def put_effective_context_limit(metadata, state) do
    {provider, model} = effective_provider_model(state)
    Map.put(metadata, :context_limit, AgentMetadata.context_limit(provider, model))
  end

  def effective_provider_model(%{task: %{provider: provider, model: model}})
      when is_binary(provider) and is_binary(model),
      do: {provider, model}

  def effective_provider_model(%{settings: settings}),
    do: {settings.provider, settings.model}

  def metadata_with_settings(metadata, settings) do
    metadata
    |> Map.merge(
      Map.take(settings, [
        :provider,
        :model,
        :effort,
        :service_tier,
        :fast_mode,
        :orchestrator
      ])
    )
    |> Map.put(:context_limit, AgentMetadata.context_limit(settings[:provider], settings[:model]))
  end

  def projected_tokens(state) do
    projected =
      Projection.projected_context(state.messages, Map.get(state.metadata, :projection))

    ContextTokens.estimate(projected)
  end

  def project_metadata(state, new_projection) do
    current_projection = Map.get(state.metadata, :projection)
    before_projected = Projection.projected_context(state.messages, current_projection)
    after_projected = Projection.projected_context(state.messages, new_projection)
    remaining = ContextTokens.estimate(after_projected)
    delta = ContextTokens.estimate(before_projected) - remaining

    {tokens, source} =
      case {state.metadata[:input_tokens], state.metadata[:input_tokens_source]} do
        {measured, source}
        when is_integer(measured) and measured > 0 and source in [:measured, "measured"] ->
          live_baseline =
            case Map.fetch(state, :context_measurement_message_count) do
              {:ok, count} when is_integer(count) ->
                measured + ContextTokens.estimate(Enum.drop(state.messages, count))

              _ ->
                measured
            end

          {max(live_baseline - delta, remaining), :measured}

        _ ->
          {remaining, :estimated}
      end

    metadata = Map.put(state.metadata, :projection, new_projection)

    metadata
    |> Map.drop([:cached_input_tokens, :output_tokens])
    |> Map.put(:input_tokens, tokens)
    |> Map.put(:input_tokens_source, source)
    |> put_effective_context_limit(state)
  end

  def resync_metadata(state) do
    tokens = tokens_after_latest_measurement(state)

    source =
      case state.metadata[:input_tokens_source] do
        s when s in [:measured, "measured"] -> :measured
        _ -> :estimated
      end

    state.metadata
    |> Map.put(:input_tokens, tokens)
    |> Map.put(:input_tokens_source, source)
    |> put_effective_context_limit(state)
  end

  def projection_within_context?(projection, state) do
    projected = Projection.projected_context(state.messages, projection)
    tokens = ContextTokens.estimate(projected)
    limit = AgentMetadata.context_limit(state.settings.provider, state.settings.model)

    if is_integer(limit) and limit > 0 do
      threshold = trunc(limit * AgentMetadata.compact_ratio())

      if tokens > threshold,
        do: {:error, {:would_exceed_context, tokens, threshold}},
        else: :ok
    else
      {:error, :context_limit_unknown}
    end
  end

  def measured_input_tokens(metadata) when is_map(metadata) do
    case metadata[:input_tokens] do
      n when is_integer(n) and n > 0 ->
        if metadata[:input_tokens_source] in [:estimated, "estimated"], do: nil, else: n

      _ ->
        nil
    end
  end

  def measured_input_tokens(_metadata), do: nil

  def context_report(state) do
    limit = AgentMetadata.context_limit(state.settings.provider, state.settings.model)
    measured = measured_input_tokens(state.metadata)
    estimated = projected_tokens(state)
    used = measured || estimated
    # Same figure the terminal bar shows: provider-measured usage while we
    # have it, otherwise the live transcript estimate. Taking max(measured,
    # estimated) triggered compaction at 70–85% of the bar when the estimator ran hot,
    # while trusting a stale :estimated snapshot froze the meter after compaction.
    deciding = used
    ratio = AgentMetadata.compact_ratio()
    compacts_at = if is_integer(limit) and limit > 0, do: trunc(limit * ratio), else: nil

    %{
      used: used,
      limit: limit,
      headroom: if(is_integer(limit), do: max(limit - used, 0), else: nil),
      used_pct: percent(used, limit),
      source: usage_source(state.metadata, measured),
      measured: measured,
      estimated: estimated,
      compacts_at: compacts_at,
      headroom_to_compact:
        if(is_integer(compacts_at), do: max(compacts_at - deciding, 0), else: nil),
      compact_imminent: auto_compact_needed?(state),
      compact_ratio: ratio,
      messages: length(state.messages),
      provider: state.settings.provider,
      model: state.settings.model
    }
  end

  def context_summary(state) do
    report = context_report(state)

    %{
      used: report.used,
      limit: report.limit,
      headroom: report.headroom,
      used_pct: report.used_pct,
      compacts_at: report.compacts_at,
      compact_ratio: report.compact_ratio,
      headroom_to_compact: report.headroom_to_compact,
      compact_imminent: report.compact_imminent,
      source: report.source
    }
  end

  def live_context_summary(state) do
    report = context_report(state)
    used = tokens_after_latest_measurement(state)
    limit = report.limit
    compacts_at = report.compacts_at

    %{
      used: used,
      limit: limit,
      headroom: if(is_integer(limit), do: max(limit - used, 0), else: nil),
      used_pct: percent(used, limit),
      compacts_at: compacts_at,
      compact_ratio: report.compact_ratio,
      headroom_to_compact: if(is_integer(compacts_at), do: max(compacts_at - used, 0), else: nil),
      compact_imminent: is_integer(compacts_at) and used > 0 and used >= compacts_at,
      source: report.source
    }
  end

  def usage_source(_metadata, nil), do: :estimated

  def usage_source(metadata, _measured) do
    case metadata[:input_tokens_source] do
      :measured -> :measured
      :estimated -> :estimated
      "measured" -> :measured
      "estimated" -> :estimated
      _ -> :unknown
    end
  end

  def percent(_used, limit) when not is_integer(limit) or limit <= 0, do: 0.0
  def percent(used, limit), do: Float.round(used / limit * 100, 1)

  def auto_compact_needed?(state, pending \\ nil) do
    limit = AgentMetadata.context_limit(state.settings.provider, state.settings.model)
    pending_tokens = if is_map(pending), do: ContextTokens.estimate([pending]), else: 0
    raw_tokens = deciding_tokens(state) + pending_tokens

    is_integer(limit) and limit > 0 and raw_tokens > 0 and
      raw_tokens >= trunc(limit * AgentMetadata.compact_ratio())
  end

  def deciding_tokens(state) do
    measured_input_tokens(state.metadata) || projected_tokens(state)
  end

  def auto_compact_after_tool_needed?(state) do
    limit = AgentMetadata.context_limit(state.settings.provider, state.settings.model)
    tokens = tokens_after_latest_measurement(state)

    is_integer(limit) and limit > 0 and tokens > 0 and
      tokens >= trunc(limit * AgentMetadata.compact_ratio())
  end

  def tool_feedback(state, call_id) do
    tool =
      Enum.find(Enum.reverse(state.messages), &(&1[:role] == "tool" and &1[:call_id] == call_id))

    context_tokens = tokens_after_latest_measurement(state)
    limit = AgentMetadata.context_limit(state.settings.provider, state.settings.model)

    compact_at =
      if is_integer(limit) and limit > 0, do: trunc(limit * AgentMetadata.compact_ratio())

    todos = Map.get(state, :todos, [])
    turn_start_todos = Map.get(state, :turn_start_todos, [])
    turn_tool_calls = Map.get(state, :turn_tool_calls, 0)

    %{
      call_id: call_id,
      result_tokens_estimate: if(tool, do: ContextTokens.estimate([tool]), else: 0),
      context_tokens: context_tokens,
      context_limit: limit,
      compact_at: compact_at,
      headroom_to_compact:
        if(is_integer(compact_at), do: max(compact_at - context_tokens, 0), else: nil),
      compact_imminent:
        is_integer(compact_at) and context_tokens > 0 and context_tokens >= compact_at,
      todos: Todo.summary(todos),
      todos_stale: Todo.stale?(turn_start_todos, todos, turn_tool_calls)
    }
  end

  defp tokens_after_latest_measurement(state) do
    case {state.metadata[:input_tokens], state.metadata[:input_tokens_source]} do
      {measured, source}
      when is_integer(measured) and measured > 0 and source in [:measured, "measured"] ->
        added = Enum.drop(state.messages, Map.get(state, :context_measurement_message_count, 0))
        measured + ContextTokens.estimate(added)

      _ ->
        projected_tokens(state)
    end
  end

  def context_fits(state, provider, model) do
    limit = AgentMetadata.context_limit(provider, model)
    tokens = deciding_tokens(state)

    cond do
      not is_integer(limit) ->
        # Unknown is not a smaller window. Allow the selection, expose the
        # missing limit as nil, and keep automatic compaction disabled until
        # authoritative metadata arrives.
        :ok

      is_integer(tokens) and tokens > limit ->
        {:error,
         "context is #{tokens} tokens; #{provider}/#{model} limit is #{limit}. Compact or start a new conversation first."}

      true ->
        :ok
    end
  end

  def run_started_at(%{task: %{started_at: %DateTime{} = at}}), do: DateTime.to_iso8601(at)
  def run_started_at(_state), do: nil
end
