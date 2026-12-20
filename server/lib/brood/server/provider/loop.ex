defmodule Brood.Server.Provider.Loop do
  @moduledoc """
  The one agentic tool loop shared by every provider adapter.

  A provider supplies a spec of closures describing a single wire round; the
  loop owns everything cross-round: round counting and the max_rounds guard,
  tool execution, inbox injection, context-item accumulation, and the
  per-round events (`metadata.updated`, `message.completed`) that keep the
  terminal and the durable transcript in step with what streamed.
  """

  alias Brood.Server.Provider.Termination

  @doc """
  Runs provider rounds until one settles without tool calls, then returns the
  round's metadata map extended with `:text` and `:context_items`.

  Spec closures:

    * `request` — input → `{:ok, round}` | `{:error, reason}`; `round` is an
      opaque per-provider round result threaded into the closures below
    * `tool_calls` — round → tool calls to execute (`[]` settles the run)
    * `final_text` — round → `{:ok, text}` | `{:error, reason}` for the
      settling round, where no text is a provider failure
    * `round_text` — round → prose streamed alongside tool calls, `""` if none
    * `final_items` — round → context items a settling round contributes
    * `tool_round_items` — (round, results) → items a tool round contributes
      to both the next request input and the accumulated context items
    * `tool_result` — (call, verdict) → provider-encoded result item (executes
      the tool). `verdict` is this call's pre-classified permission verdict —
      `{:allow, reason}` — or `nil` when the round did not pre-classify it
    * `tool_failure_result` — (call, reason) → provider-encoded failure item
    * `pre_classify` — calls → `{call, verdict}` pairs; optional. When present,
      every call's permission inspection runs concurrently before any call
      executes, and denied calls short-circuit through `denied_result`
    * `resolve_manual` — (call, reason) → `:allow` | `:deny`; required for approval
      parking (legacy arity 1 supported). The loop calls it when pre-classify returns
      `{:deny, :manual, reason}`. The closure blocks on the provider task
      until the user decides, then returns the decision
    * `denied_result` — (call, kind, reason) → provider-encoded denial item;
      required whenever `pre_classify` can return a denial
    * `encode_inbox` — injected messages → provider input items
    * `on_tool` — event sink shared with the conversation
    * `on_inbox` — drains messages queued mid-run
  """
  def run(spec, input, opts, turn_items \\ []) do
    # Steering rides along on every request until a round actually settles or
    # makes tool progress, so an empty-round retry after a cap still carries it
    # instead of re-sending the capped payload (or an assistant prefill).
    steering = Keyword.get(opts, :max_tokens_steering, [])

    with {:ok, round} <- spec.request.(input ++ steering) do
      case spec.tool_calls.(round) do
        [] ->
          case spec.final_text.(round) do
            {:ok, text} ->
              final_items = spec.final_items.(round)
              {:ok, settled(spec, round, text, opts, input, turn_items, final_items, true)}

            # A round that ends without a normal completion needs its cause read
            # before acting. A `:max_tokens` cap gets one guided recovery with a
            # one-request steering suffix (never re-sending an identical payload
            # and never leaking steering into durable context/next_input). An
            # empty round of unknown cause keeps its single identical retry. A
            # tripped safeguard is deterministic and surfaces immediately.
            {:error, reason} ->
              termination = Termination.coerce(reason)
              retryable? = termination != nil and Termination.retryable?(termination)

              cond do
                match?(%Termination{kind: :max_tokens}, termination) ->
                  spec.on_tool.(%{event: "metadata.updated", metadata: spec.metadata.(round)})
                  # A truncated tool call never executes; its streamed card must
                  # not linger as a phantom pending row.
                  spec.on_tool.(%{event: "tool.calls.discarded"})

                  if Keyword.get(opts, :max_tokens_recovered?, false) do
                    # The one recovery is spent, but prose the user watched
                    # stream is still a real assistant message: commit it
                    # before surfacing the failure.
                    commit_partial(spec, round)
                    {:error, Termination.describe(reason)}
                  else
                    recover_max_tokens(spec, input, opts, turn_items, round)
                  end

                retryable? and Keyword.get(opts, :allow_empty_final?, false) ->
                  final_items = spec.final_items.(round)
                  {:ok, settled(spec, round, "", opts, input, turn_items, final_items, true)}

                retryable? and not Keyword.get(opts, :empty_round_retried?, false) ->
                  run(spec, input, Keyword.put(opts, :empty_round_retried?, true), turn_items)

                true ->
                  {:error, Termination.describe(reason)}
              end
          end

        calls ->
          turn = Keyword.get(opts, :round, 0)
          max_rounds = Keyword.get(opts, :max_rounds)

          # Usage is reported after every provider round, not only at run end,
          # so the terminal's context meter stays live during long tool loops.
          spec.on_tool.(%{event: "metadata.updated", metadata: spec.metadata.(round)})

          # Prose emitted alongside tool calls is already a settled assistant
          # message: the run's final text never includes it, so the
          # conversation must persist it at this boundary or lose it.
          case spec.round_text.(round) do
            "" -> :ok
            text -> spec.on_tool.(%{event: "message.completed", text: text})
          end

          # A tool round is progress past a cap: steering and the recovered
          # prose prefix belong to the text since the last tool boundary only.
          opts = Keyword.drop(opts, [:max_tokens_steering, :max_tokens_prefix])

          if is_integer(max_rounds) and turn >= max_rounds do
            {:error, "exceeded #{max_rounds} tool rounds"}
          else
            with {:ok, results} <- execute_calls(calls, spec) do
              items = spec.tool_round_items.(round, results)

              # A tool round that posted a clarifying question ends the turn:
              # the user must answer before more work makes sense. The round's
              # tool results still join the context items so the next turn
              # replays a coherent transcript.
              if Keyword.get(opts, :halt?, fn -> false end).() do
                {:ok, settled(spec, round, "", opts, input, turn_items, items, false)}
              else
                # Injected inbox messages are excluded from context items: the
                # conversation already persists and replays them as message
                # events.
                injected = spec.encode_inbox.(spec.on_inbox.())

                # Keep the live wire prefix strictly append-only across tool
                # rounds; rewriting older tool outputs mid-loop invalidates the
                # provider's KV prompt cache on every subsequent round.
                next_input = input ++ items ++ injected

                run(
                  spec,
                  next_input,
                  Keyword.put(opts, :round, turn + 1),
                  turn_items ++ items
                )
              end
            end
          end
      end
    end
  end

  # The settled result. Prose committed by a cap recovery (`:max_tokens_prefix`)
  # leads `:text` so callers that ignore `message.completed` (compaction) still
  # receive the whole reply; `:committed_prefix` tells the conversation exactly
  # which head it already persisted so it stores only the continuation.
  defp settled(spec, round, text, opts, input, turn_items, items, account_final?) do
    prefix = Keyword.get(opts, :max_tokens_prefix, "")

    spec.metadata.(round)
    |> Map.put(:text, prefix <> text)
    |> Map.put(:context_items, turn_items ++ items)
    |> Map.put(:next_input, input ++ items)
    |> Map.put(:account_final_usage?, account_final?)
    |> then(fn result ->
      if prefix == "", do: result, else: Map.put(result, :committed_prefix, prefix)
    end)
  end

  # Commits a capped round's visible prose as a settled assistant message.
  # Returns the prose, or nil when the round streamed nothing visible.
  defp commit_partial(spec, round) do
    case spec.round_text.(round) do
      text when is_binary(text) ->
        if String.trim(text) == "" do
          nil
        else
          spec.on_tool.(%{event: "message.completed", text: text})
          text
        end

      _ ->
        nil
    end
  end

  defp recover_max_tokens(spec, input, opts, turn_items, round) do
    partial_text = commit_partial(spec, round)

    partial_items =
      if partial_text,
        do: spec.encode_inbox.([%{role: "assistant", text: partial_text}]),
        else: []

    steering =
      spec.encode_inbox.([
        %{role: "user", text: max_tokens_steering_prompt(partial_text != nil)}
      ])

    next_opts =
      opts
      |> Keyword.put(:max_tokens_recovered?, true)
      |> Keyword.put(:max_tokens_steering, steering)
      |> Keyword.update(:max_tokens_prefix, partial_text || "", &(&1 <> (partial_text || "")))

    run(spec, input ++ partial_items, next_opts, turn_items ++ partial_items)
  end

  defp max_tokens_steering_prompt(false) do
    "Your previous response reached the output token limit before completing. " <>
      "Continue from the last completed step using a much smaller tool call or response " <>
      "(split large work into separate steps), and do not repeat completed actions."
  end

  defp max_tokens_steering_prompt(true) do
    "Your previous response reached the output token limit and was cut off after the assistant message above. " <>
      "Continue directly from where it stopped without repeating the already-emitted text, " <>
      "and keep any remaining response or tool call compact (split large work into separate steps)."
  end

  # Permission inspection for the whole round happens first and concurrently:
  # a round holding several tool calls would otherwise pay each classifier
  # round trip only once the previous call had finished executing. Execution
  # itself stays serial and in order — the calls share one live REPL session
  # with mutable bindings, so they must never interleave. An approved call
  # carries its verdict into `tool_result` so the eval does not classify a
  # second time; a denied call short-circuits to `denied_result` and never
  # reaches the REPL. A call that raises or exits still becomes that call's
  # model-visible failure result, so its siblings run and the loop advances.
  # A classifier service failure (`:classifier_error`) is the exception: the
  # classifier itself is broken, so per-call denials would just spam the turn.
  # The whole turn stops with an error the conversation surfaces instead, and
  # no call in the round executes.
  defp execute_calls(calls, spec) do
    verdicts =
      case Map.get(spec, :pre_classify) do
        classify when is_function(classify, 1) -> Map.new(safe_pre_classify(classify, calls))
        _ -> %{}
      end

    case classifier_failure(verdicts) do
      nil ->
        {:ok,
         Enum.map(calls, fn call ->
           case Map.get(verdicts, call) do
             {:deny, :manual, reason} ->
               case resolve_manual(spec, call, reason) do
                 :allow ->
                   guarded(spec, :tool_result, [call, {:allow, "user approved"}])

                 :timeout ->
                   guarded(spec, :denied_result, [call, :manual, "manual approval timed out"])

                 :deny ->
                   guarded(spec, :denied_result, [call, :manual, reason])
               end

             {:deny, kind, reason} ->
               guarded(spec, :denied_result, [call, kind, reason])

             verdict ->
               guarded(spec, :tool_result, [call, verdict])
           end
         end)}

      reason ->
        {:error, reason}
    end
  end

  defp classifier_failure(verdicts) do
    Enum.find_value(verdicts, nil, fn
      {_call, {:deny, :classifier_error, reason}} -> stop_reason(reason)
      _ -> nil
    end)
  end

  defp stop_reason(reason) when is_binary(reason),
    do: reason <> " The turn was stopped before any denied tool ran."

  defp stop_reason(reason),
    do: inspect(reason) <> " The turn was stopped before any denied tool ran."

  defp resolve_manual(spec, call, reason) do
    case Map.get(spec, :resolve_manual) do
      fun when is_function(fun, 2) ->
        fun.(call, reason)

      resolve when is_function(resolve, 1) ->
        resolve.(call)

      _ ->
        :deny
    end
  end

  # Pre-classification is an optimisation, never a new way to lose a round: a
  # review that raises or exits simply leaves the calls unclassified, and each
  # eval classifies itself exactly as it did before this pass existed.
  @default_keep_tail 2
  @trim_threshold_chars 400
  @preview_lines 3

  def trim_wire_input(input, keep_tail \\ @default_keep_tail)

  def trim_wire_input(input, keep_tail) when is_list(input) do
    tool_indices =
      input
      |> Enum.with_index()
      |> Enum.filter(fn {item, _idx} -> tool_result_item?(item) end)
      |> Enum.map(&elem(&1, 1))

    total = length(tool_indices)

    if total > keep_tail do
      trim_set = tool_indices |> Enum.take(total - keep_tail) |> MapSet.new()

      input
      |> Enum.with_index()
      |> Enum.map(fn {item, idx} ->
        if MapSet.member?(trim_set, idx) do
          trim_wire_item(item)
        else
          item
        end
      end)
    else
      input
    end
  end

  def trim_wire_input(input, _keep_tail), do: input

  defp tool_result_item?(%{"role" => "tool"}), do: true
  defp tool_result_item?(%{role: "tool"}), do: true
  defp tool_result_item?(%{"type" => "function_call_output"}), do: true
  defp tool_result_item?(%{type: "function_call_output"}), do: true

  defp tool_result_item?(%{role: "user", content: content}) when is_list(content) do
    Enum.any?(content, fn
      %{"type" => "tool_result"} -> true
      %{type: "tool_result"} -> true
      _ -> false
    end)
  end

  defp tool_result_item?(_), do: false

  defp trim_wire_item(%{"role" => "tool", "content" => content} = item) when is_binary(content) do
    Map.put(item, "content", trim_output_text(content))
  end

  defp trim_wire_item(%{role: "tool", content: content} = item) when is_binary(content) do
    Map.put(item, :content, trim_output_text(content))
  end

  defp trim_wire_item(%{"type" => "function_call_output", "output" => output} = item)
       when is_binary(output) do
    Map.put(item, "output", trim_output_text(output))
  end

  defp trim_wire_item(%{type: "function_call_output", output: output} = item)
       when is_binary(output) do
    Map.put(item, :output, trim_output_text(output))
  end

  defp trim_wire_item(%{role: "user", content: content} = item) when is_list(content) do
    trimmed_content =
      Enum.map(content, fn
        %{"type" => "tool_result", "content" => c} = sub when is_binary(c) ->
          Map.put(sub, "content", trim_output_text(c))

        %{type: "tool_result", content: c} = sub when is_binary(c) ->
          Map.put(sub, :content, trim_output_text(c))

        other ->
          other
      end)

    Map.put(item, :content, trimmed_content)
  end

  defp trim_wire_item(item), do: item

  defp trim_output_text(text) do
    if is_binary(text) and String.length(text) > @trim_threshold_chars do
      context_tag =
        case Regex.run(~r/<tool-context[^>]+>/, text) do
          [tag] -> "\n\n" <> tag
          _ -> ""
        end

      lines = String.split(text, "\n")
      preview = lines |> Enum.take(@preview_lines) |> Enum.join("\n")
      preview <> "\n\n[output trimmed; result bound in REPL]" <> context_tag
    else
      text
    end
  end

  defp safe_pre_classify(classify, calls) do
    classify.(calls)
  rescue
    _exception -> []
  catch
    _kind, _reason -> []
  end

  defp guarded(spec, key, [call | _] = args) do
    apply(Map.fetch!(spec, key), args)
  rescue
    exception ->
      spec.tool_failure_result.(call, Exception.format(:error, exception, __STACKTRACE__))
  catch
    kind, reason ->
      spec.tool_failure_result.(call, Exception.format(kind, reason, __STACKTRACE__))
  end
end
