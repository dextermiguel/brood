defmodule Brood.Server.Compaction do
  @moduledoc false

  alias Brood.Server.{ContextTokens, ReplBindings, Todo}
  alias Brood.Server.Conversation.{Messages, Projection}
  alias Brood.Server.Provider.Router

  # Industry-standard in-place compaction:
  # - Pure structured summarization via a tool-free LLM call.
  # - Pre-summarization input fitting: projects history, aggressively trims
  #   oversized tool/message payloads when over budget, and falls back to
  #   progressive chunked rolling summarization so conversations at or above
  #   100% of the context window can always compact cleanly.
  # - Adaptive shrink-on-overflow retry: if a provider still rejects the
  #   summarizer request for context overflow, halve the input budget and retry.
  # - Mechanically appends surviving REPL binding digests and current todos so
  #   live workspace state is never hallucinated or lost.

  @summary_marker "## Compacted conversation summary"

  @continuation """
                This session is being continued from a previous conversation that was compacted. The summary below covers the earlier portion of the conversation.
                """
                |> String.trim()

  @mid_turn_continuation """
                         Continue executing the in-progress work directly from the Next action above without asking the user to repeat themselves.
                         """
                         |> String.trim()

  @provider_roles ["user", "assistant", "tool"]
  @default_summarizer_budget 80_000
  @min_summarizer_budget 2_000
  @budget_fraction 0.65
  @chunk_fraction 0.70
  @max_overflow_retries 3
  @compact_tool_code_max 400
  @compact_tool_output_max 600
  @bindings_budget 1200

  @summarizer_instructions """
                           You are a context summarization assistant for a coding agent.
                           Read the conversation transcript and write a detailed compaction summary that the same agent will use to continue the work seamlessly.
                           Respond with plain text only. Do not use tools. Do not address the user. Do not continue the task. Do not call functions.
                           """
                           |> String.trim()

  @summarizer_prompt """
                     CRITICAL: Respond with TEXT ONLY. Do not call any tools. Tool calls will be rejected.

                     Your task is to create a detailed summary of the conversation so far so the coding agent can continue without the raw history.
                     Pay close attention to the user's explicit requests and the agent's previous actions.
                     Be thorough on technical details, code patterns, file paths, and decisions.

                     Write the summary using exactly these markdown sections, in this order
                     (use "(none)" for empty sections — never omit a header):

                     ### Goal
                     What the user is trying to accomplish. If the goal shifted, sequence the shifts.

                     ### Constraints
                     Constraints, preferences, and requirements the user expressed. One bullet per item.

                     ### Decisions
                     Designs and approaches that were agreed on, plus important rejected alternatives.

                     ### Files & paths
                     Files examined, modified, or created. For each: why it mattered and what changed.
                     Include short load-bearing snippets when paraphrase would lose precision.

                     ### Commands & tests
                     Commands and tests run, with significant output and failures preserved when load-bearing.

                     ### Progress
                     What has been completed and what was actively in flight immediately before this summary.

                     ### Errors & risks
                     Errors hit, how they were fixed, user feedback about mistakes, and remaining risks.

                     ### Next action
                     The single next step that continues the most recent user-requested work.
                     Quote the latest relevant user ask when possible. If the last task concluded, say so rather than inventing new work.

                     Rules:
                     - Preserve file paths, identifiers, APIs, error messages, and command lines verbatim.
                     - Prefer concrete facts over narrative. Never invent missing facts; mark uncertainty explicitly.
                     - Do not include a top-level title, continuation preamble, REPL bindings list, or todos — those are added mechanically.
                     - Do not address the user, ask questions, or continue the task. Emit only the summary sections.
                     """
                     |> String.trim()

  @rolling_prompt """
                  CRITICAL: Respond with TEXT ONLY. Do not call any tools.

                  You are summarizing one chunk of a long coding-agent conversation that exceeded the context window.
                  If a prior rolling summary appears first, merge the new chunk's facts into an updated, comprehensive rolling summary.
                  Preserve concrete requirements, user constraints, decisions, file paths, identifiers, commands, test results, errors, and progress verbatim.
                  Do not invent facts, address the user, or continue the task.
                  """
                  |> String.trim()

  @overflow_patterns [
    ~r/context_length_exceeded/i,
    ~r/maximum context length/i,
    ~r/context length.*(exceed|too long|limit|maximum)/i,
    ~r/context window.*(exceed|limit|full|too\s+(long|large))/i,
    ~r/prompt is too long/i,
    ~r/prompt too long/i,
    ~r/input is too long/i,
    ~r/input too long/i,
    ~r/request\s+(entity\s+)?too large/i,
    ~r/payload too large/i,
    ~r/too many tokens/i,
    ~r/token limit/i,
    ~r/tokens?\s+exceed/i,
    ~r/exceeds?\s+(the\s+)?(maximum|max)\s+(number\s+of\s+)?(input\s+)?tokens/i,
    ~r/exceeds?\s+the\s+model('s)?\s+(maximum\s+)?context/i,
    ~r/reduce the length of the messages/i,
    ~r/HTTP 413\b/
  ]

  def summary_marker, do: @summary_marker
  def summarizer_instructions, do: @summarizer_instructions
  def control_kind, do: "compact"

  def summarizer_prompt(focus \\ nil) do
    case normalize_focus(focus) do
      nil ->
        @summarizer_prompt

      focus_text ->
        @summarizer_prompt <>
          "\n\nAdditional focus from the user — pay special attention to preserving details relevant to:\n" <>
          focus_text
    end
  end

  def control_message?(message) when is_map(message),
    do: message[:kind] == control_kind() or message["kind"] == control_kind()

  def control_message?(_), do: false

  def summary_message(text) when is_binary(text),
    do: %{role: "user", text: text, kind: "summary"}

  def summary_row?(%{kind: "summary"}), do: true

  def summary_row?(%{role: "user", text: text}) when is_binary(text),
    do: String.starts_with?(text, @summary_marker)

  def summary_row?(_), do: false

  @doc """
  True when a provider error string indicates that the request exceeded the
  model's context window or maximum input token limit.
  """
  def context_overflow?(reason) when is_binary(reason) do
    # An exhausted output cap (`Termination` `:max_tokens`) also mentions a
    # token limit, but the input fit: compacting history cannot help it.
    not Regex.match?(~r/output token limit/i, reason) and
      Enum.any?(@overflow_patterns, &Regex.match?(&1, reason))
  end

  def context_overflow?(_), do: false

  # True when there is provider history worth summarizing. A head that is only
  # an existing summary (plus local-only rows) is already compact.
  def needed?(messages) when is_list(messages) do
    case Enum.filter(messages, &provider_message?/1) do
      [] -> false
      [only] -> not summary_row?(only)
      _ -> true
    end
  end

  @doc false
  def partition(messages, opts \\ []) when is_list(messages) do
    if Keyword.get(opts, :resume, false) do
      partition_resume(messages)
    else
      {messages, []}
    end
  end

  defp partition_resume(messages) do
    provider_indexes =
      messages
      |> Enum.with_index()
      |> Enum.filter(fn {message, _index} -> provider_message?(message) end)

    case List.last(provider_indexes) do
      {%{role: "user"} = message, index} ->
        if summary_row?(message) do
          {messages, []}
        else
          dropped = Enum.take(messages, index)

          if needed?(dropped) do
            {dropped, Enum.drop(messages, index)}
          else
            {messages, []}
          end
        end

      _ ->
        {messages, []}
    end
  end

  @doc """
  Computes the safe input-token budget for the summarizer call, leaving
  generous headroom for instructions, prompt overhead, output summary tokens,
  and tokenizer variance.
  """
  def summarizer_budget(limit) when is_integer(limit) and limit > 0 do
    max(trunc(limit * @budget_fraction), @min_summarizer_budget)
  end

  def summarizer_budget(_), do: @default_summarizer_budget

  @doc """
  Fits provider-projected messages into `budget` tokens for summarization.

  Returns `{:single, messages}` when one summarizer call suffices (after
  optional aggressive trimming of tool/message payloads), or `{:chunked, chunks}`
  when the conversation must be folded progressively across multiple chunks.
  """
  def fit_for_budget(messages, budget)
      when is_list(messages) and is_integer(budget) and budget > 0 do
    if ContextTokens.estimate(messages) <= budget do
      {:single, messages}
    else
      trimmed = trim_for_compaction(messages, budget)

      if ContextTokens.estimate(trimmed) <= budget do
        {:single, trimmed}
      else
        chunk_budget = max(trunc(budget * @chunk_fraction), @min_summarizer_budget)
        chunks = chunk_messages(trimmed, chunk_budget)

        case chunks do
          [single] -> {:single, single}
          many -> {:chunked, many}
        end
      end
    end
  end

  @doc """
  Runs the summarizer against `messages`, automatically fitting oversized
  histories (aggressive trimming + progressive chunking) and retrying with a
  halved budget if the provider still signals a context overflow.
  """
  def summarize(messages, settings, opts, agent_id, repl)
      when is_list(messages) and is_map(settings) and is_list(opts) and is_pid(repl) do
    projection = Keyword.get(opts, :projection)
    projected = Projection.projected_context(messages, projection, agent_id: agent_id)
    budget = Keyword.get(opts, :budget) || summarizer_budget(Keyword.get(opts, :context_limit))

    settings =
      case settings do
        %{effort: "persistent"} -> %{settings | effort: "medium"}
        _ -> settings
      end

    run_summarize_with_retry(projected, settings, opts, agent_id, repl, budget, 1)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__)}
  end

  @cli_providers ["claude_code", "codex", "antigravity", "muse_code"]

  @doc false
  def forked_summarizer_prompt(focus \\ nil) do
    @summarizer_instructions <> "\n\n" <> summarizer_prompt(focus)
  end

  defp cli_provider?(provider), do: provider in @cli_providers

  defp can_fork_cached_prefix?(projected, settings, opts, budget, attempt) do
    attempt == 1 and
      Keyword.get(opts, :allow_fork?, true) and
      not cli_provider?(settings.provider) and
      is_nil(Application.get_env(:brood_server, :compaction_inference)) and
      is_nil(Keyword.get(opts, :inference)) and
      ContextTokens.estimate(projected) <= budget
  end

  defp run_summarize_with_retry(projected, settings, opts, agent_id, repl, budget, attempt) do
    result =
      if can_fork_cached_prefix?(projected, settings, opts, budget, attempt) do
        case complete_forked(projected, settings, opts, agent_id, repl) do
          {:ok, _} = ok ->
            ok

          {:error, reason} = err ->
            if context_overflow?(format_reason(reason)) do
              err
            else
              # If a custom or proxy endpoint rejects `tool_choice: "none"`,
              # fall back once to the standalone tool-free compaction path.
              invoke_summarizer(projected, settings, opts, agent_id, repl, false)
            end
        end
      else
        case fit_for_budget(projected, budget) do
          {:single, batch} ->
            invoke_summarizer(batch, settings, opts, agent_id, repl, false)

          {:chunked, chunks} ->
            summarize_chunks(chunks, settings, opts, agent_id, repl)
        end
      end

    case result do
      {:ok, text} ->
        {:ok, text}

      {:error, reason} when attempt < @max_overflow_retries ->
        next_budget = max(div(budget, 2), @min_summarizer_budget)

        if context_overflow?(format_reason(reason)) and next_budget < budget do
          run_summarize_with_retry(
            projected,
            settings,
            opts,
            agent_id,
            repl,
            next_budget,
            attempt + 1
          )
        else
          {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp summarize_chunks(chunks, settings, opts, agent_id, repl) do
    total = length(chunks)

    chunks
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, nil}, fn {chunk, idx}, {:ok, rolling} ->
      batch =
        if is_binary(rolling) do
          [
            %{role: "user", kind: "summary", text: "Prior rolling summary:\n\n" <> rolling}
            | chunk
          ]
        else
          chunk
        end

      rolling? = idx < total

      case invoke_summarizer(batch, settings, opts, agent_id, repl, rolling?) do
        {:ok, summary} -> {:cont, {:ok, summary}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp invoke_summarizer(batch, settings, opts, agent_id, repl, rolling?) do
    focus = Keyword.get(opts, :focus)
    prompt_text = if rolling?, do: @rolling_prompt, else: summarizer_prompt(focus)
    control = %{role: "user", kind: control_kind(), text: prompt_text}
    full_messages = batch ++ [control]

    result =
      case Application.get_env(:brood_server, :compaction_inference) do
        fun when is_function(fun, 3) ->
          fun.(full_messages, focus, repl)

        fun when is_function(fun, 2) ->
          fun.(full_messages, focus)

        fun when is_function(fun, 1) ->
          fun.(full_messages)

        _ ->
          case Keyword.get(opts, :inference) do
            nil -> complete(full_messages, settings, opts, agent_id, repl)
            fun -> call_injected_inference(fun, full_messages)
          end
      end

    normalize_result(result)
  end

  defp call_injected_inference(fun, messages) when is_function(fun, 1), do: fun.(messages)

  defp call_injected_inference(fun, messages) when is_function(fun, 2),
    do: fun.(messages, fn _ -> :ok end)

  defp call_injected_inference(fun, messages) when is_function(fun, 3),
    do: fun.(messages, fn _ -> :ok end, fn _ -> :ok end)

  defp call_injected_inference(fun, messages) when is_function(fun, 4),
    do: fun.(messages, fn _ -> :ok end, fn _ -> :ok end, fn -> false end)

  # Forked single-pass compaction keeps the live conversation's exact tools,
  # system prompt, cache pin, and wire prefix, appending the summarization
  # instruction as the trailing user turn with `tool_choice: :none` so the
  # provider serves the prefix from its warm KV prompt cache.
  defp complete_forked(projected, settings, opts, agent_id, repl) do
    focus = Keyword.get(opts, :focus)

    prompt_opts =
      opts
      |> Keyword.get(:prompt_opts, [])
      |> Keyword.delete(:effort)

    prefix_input =
      case Keyword.get(opts, :fork_input) do
        [_ | _] = live_input -> live_input
        _ -> Enum.flat_map(projected, &Messages.input_items/1)
      end

    control =
      Messages.input_item(%{
        role: "user",
        kind: control_kind(),
        text: forked_summarizer_prompt(focus)
      })

    router_opts =
      prompt_opts ++
        [
          halt?: fn -> false end,
          agent_id: agent_id,
          provider: settings.provider,
          model: settings.model,
          effort: settings.effort,
          service_tier: settings.service_tier,
          fast_mode: settings.fast_mode,
          provider_session: nil,
          tool_choice: :none
        ] ++ request_override_opts(opts)

    Router.complete(
      settings.provider,
      prefix_input ++ [control],
      repl,
      fn _ -> :ok end,
      fn _ -> :ok end,
      fn -> [] end,
      router_opts
    )
    |> normalize_result()
  end

  defp complete(messages, settings, opts, agent_id, repl) do
    input = Enum.flat_map(messages, &Messages.input_items/1)

    router_opts =
      [
        halt?: fn -> false end,
        agent_id: agent_id,
        provider: settings.provider,
        model: settings.model,
        effort: settings.effort,
        service_tier: settings.service_tier,
        fast_mode: settings.fast_mode,
        cache_namespace: "compact",
        instructions: @summarizer_instructions,
        provider_session: nil,
        tools: []
      ] ++ request_override_opts(opts)

    Router.complete(
      settings.provider,
      input,
      repl,
      fn _ -> :ok end,
      fn _ -> :ok end,
      fn -> [] end,
      router_opts
    )
  end

  defp request_override_opts(opts) do
    case Keyword.fetch(opts, :request) do
      {:ok, transport} -> [request: transport]
      :error -> []
    end
  end

  defp normalize_result({:ok, %{text: text}}), do: normalize_text(text)
  defp normalize_result({:ok, text}), do: normalize_text(text)
  defp normalize_result({:error, _} = error), do: error
  defp normalize_result(other), do: {:error, {:invalid_compaction_response, other}}

  defp normalize_text(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, :empty_summary}
      body -> {:ok, body}
    end
  end

  defp normalize_text(_), do: {:error, :empty_summary}

  @doc false
  def build_summary(model_text, opts \\ [])

  def build_summary(model_text, opts) when is_binary(model_text) and is_list(opts) do
    bindings = Keyword.get(opts, :bindings, [])
    todos = Keyword.get(opts, :todos, [])
    mid_turn? = Keyword.get(opts, :mid_turn?, false)

    body =
      model_text
      |> String.trim()
      |> strip_marker_prefix()
      |> strip_mechanical_sections()

    if body == "" do
      {:error, :empty_summary}
    else
      sections =
        [
          @summary_marker,
          @continuation,
          body,
          "### Surviving REPL bindings\n" <> bindings_section(bindings),
          "### Current todos\n" <> todos_section(todos)
        ] ++
          Keyword.get(opts, :handoff, []) ++
          if(mid_turn?, do: [@mid_turn_continuation], else: [])

      {:ok, Enum.join(sections, "\n\n")}
    end
  end

  def build_summary(_, _opts), do: {:error, :empty_summary}

  # Keep a small source-grounded handoff even if the summarizer drops the
  # request or incorrectly reports completion. A second compact in the same
  # turn must not replace the original mandate with the previous summary.
  # Never promote raw tool results, REPL code or hidden reasoning to user text.
  def handoff(messages, projection, prior_request, turn_start) do
    mid_turn? = is_integer(turn_start)
    recent = messages |> Projection.projected_context(projection, trim?: false) |> Enum.reverse()

    requests =
      Enum.filter(recent, fn
        %{role: "user", text: text} = row when is_binary(text) ->
          not summary_row?(row) and not control_message?(row) and
            row[:kind] != "background" and not String.starts_with?(text, "[vision]")

        _ ->
          false
      end)

    latest = List.first(requests)
    direct = Enum.find(requests, &(not String.starts_with?(&1.text, "[from: ")))
    {anchor, prior_update} = prior_request || {nil, nil}
    # Steering can already have been drained into the transcript before the
    # first halt. Use the initiating message, not an incidental later note.
    initial = if mid_turn? and turn_start > 0, do: Enum.at(messages, turn_start - 1)
    original = if initial && initial in requests, do: initial, else: direct || latest
    request = anchor || excerpt(original, 3_200)

    update =
      cond do
        latest == nil -> prior_update
        anchor == nil and latest == original -> nil
        true -> excerpt(latest, 1_200)
      end

    reply = Enum.find(recent, &(&1.role == "assistant")) |> excerpt(800)

    tools =
      if mid_turn? do
        recent
        |> Stream.filter(&(&1.role == "tool"))
        |> Enum.take(3)
        |> Enum.reverse()
        |> Enum.map(fn row ->
          description = row[:description] || row[:tool] || "tool"
          "- #{row[:status] || "unknown"}: #{String.slice(description, 0, 180)}"
        end)
      else
        []
      end

    lines =
      [
        if(request, do: "Request: " <> request),
        if(update, do: "Latest input: " <> update),
        if(reply, do: "Assistant: " <> reply)
        | tools
      ]
      |> Enum.reject(&is_nil/1)

    title = if mid_turn?, do: "Unfinished turn", else: "Recent history (not a new request)"
    sections = if lines == [], do: [], else: [Enum.join(["### " <> title | lines], "\n")]
    {{request, update}, sections}
  end

  defp excerpt(%{text: text}, limit) when is_binary(text) and text != "",
    do: head_tail_truncate(text, limit)

  defp excerpt(_, _), do: nil

  def estimate_tokens(messages) when is_list(messages), do: ContextTokens.estimate(messages)
  def estimate_chars(message), do: ContextTokens.estimate_chars(message)

  def format_reason(reason) when is_binary(reason), do: reason
  def format_reason(:empty_summary), do: "summarizer returned an empty summary"
  def format_reason(reason), do: inspect(reason)

  # ---- Budget fitting & aggressive compaction-prep trimming ---------------

  defp trim_for_compaction(messages, budget) do
    max_msg_chars = max(div(budget * ContextTokens.chars_per_token(), 3), 2_000)

    Enum.map(messages, fn
      %{role: "tool"} = tool ->
        tool
        |> cap_field(:code, @compact_tool_code_max)
        |> cap_field(:output, @compact_tool_output_max)

      %{text: text} = msg when is_binary(text) ->
        if String.length(text) > max_msg_chars do
          %{msg | text: head_tail_truncate(text, max_msg_chars)}
        else
          msg
        end

      msg ->
        msg
    end)
  end

  defp chunk_messages(messages, chunk_budget) do
    messages
    |> Enum.map(&fit_single_message(&1, chunk_budget))
    |> Enum.reduce({[], [], 0}, fn msg, {chunks, current, current_tokens} ->
      tokens = max(ContextTokens.estimate([msg]), 1)

      if current != [] and current_tokens + tokens > chunk_budget do
        {[Enum.reverse(current) | chunks], [msg], tokens}
      else
        {chunks, [msg | current], current_tokens + tokens}
      end
    end)
    |> then(fn
      {chunks, [], _} -> Enum.reverse(chunks)
      {chunks, current, _} -> Enum.reverse([Enum.reverse(current) | chunks])
    end)
  end

  defp fit_single_message(msg, chunk_budget) do
    if ContextTokens.estimate([msg]) <= chunk_budget do
      msg
    else
      case msg do
        %{role: "tool"} = tool ->
          max_chars = max(div(chunk_budget * ContextTokens.code_chars_per_token(), 2), 200)

          tool
          |> cap_field(:code, min(@compact_tool_code_max, div(max_chars, 2)))
          |> cap_field(:output, max_chars)

        %{text: text} = text_msg when is_binary(text) ->
          max_chars = max(chunk_budget * ContextTokens.chars_per_token() - 128, 400)
          %{text_msg | text: head_tail_truncate(text, max_chars)}

        other ->
          other
      end
    end
  end

  defp cap_field(map, key, max_chars) do
    case Map.get(map, key) do
      val when is_binary(val) ->
        if String.length(val) > max_chars do
          Map.put(map, key, head_tail_truncate(val, max_chars))
        else
          map
        end

      _ ->
        map
    end
  end

  defp head_tail_truncate(text, max_chars) do
    len = String.length(text)

    if len <= max_chars do
      text
    else
      keep_head = max(div(max_chars * 2, 3), 100)
      keep_tail = max(max_chars - keep_head, 50)
      omitted = max(len - keep_head - keep_tail, 0)

      String.slice(text, 0, keep_head) <>
        "\n[... #{omitted} chars omitted for compaction ...]\n" <>
        String.slice(text, len - keep_tail, keep_tail)
    end
  end

  # ---- Mechanical rehydration helpers -------------------------------------

  defp provider_message?(%{role: role}) when role in @provider_roles, do: true
  defp provider_message?(_), do: false

  defp normalize_focus(focus) when is_binary(focus) do
    case String.trim(focus) do
      "" -> nil
      text -> text
    end
  end

  defp normalize_focus(_), do: nil

  defp strip_marker_prefix(text) do
    if String.starts_with?(text, @summary_marker) do
      text |> String.replace_prefix(@summary_marker, "") |> String.trim()
    else
      text
    end
  end

  defp strip_mechanical_sections(text) do
    case Regex.split(~r/\n### Surviving REPL bindings\b/, text, parts: 2) do
      [head | _] -> String.trim(head)
      _ -> text
    end
  end

  defp bindings_section([]), do: "No non-seed bindings reported."

  defp bindings_section(bindings) do
    case normalize_bindings(bindings) do
      [] -> "No non-seed bindings reported."
      entries -> render_bindings(entries)
    end
  end

  defp normalize_bindings(bindings) do
    bindings
    |> Enum.map(fn
      %{name: name} = entry when is_binary(name) -> %{entry | name: name}
      %{name: name} = entry when is_atom(name) -> %{entry | name: Atom.to_string(name)}
      name -> %{name: to_string(name)}
    end)
    |> Enum.reject(&(&1.name == ""))
    |> Enum.uniq_by(& &1.name)
    |> Enum.sort_by(& &1.name)
  end

  defp render_bindings(entries) do
    {detailed, remaining} = fit_bindings(entries, @bindings_budget, [])
    lines = Enum.map(detailed, &("- " <> ReplBindings.render(&1)))

    tail =
      case remaining do
        [] -> []
        rest -> ["- (names only, budget reached) " <> Enum.map_join(rest, ", ", & &1.name)]
      end

    Enum.join(lines ++ tail, "\n")
  end

  defp fit_bindings([], _budget, kept), do: {Enum.reverse(kept), []}

  defp fit_bindings([entry | rest], budget, kept) do
    line = ReplBindings.render(entry)
    cost = byte_size(line) + 3

    cond do
      kept == [] -> fit_bindings(rest, budget - cost, [entry])
      cost <= budget -> fit_bindings(rest, budget - cost, [entry | kept])
      true -> {Enum.reverse(kept), [entry | rest]}
    end
  end

  defp todos_section([]), do: "No todos recorded."

  defp todos_section(todos) when is_list(todos) do
    todos
    |> Enum.map(&Todo.render_line/1)
    |> Enum.join("\n")
  end
end
