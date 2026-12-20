defmodule Brood.Server.Anthropic do
  @moduledoc "Native streaming adapter for Anthropic's Messages API."
  alias Brood.Server.{AgentRepl, Conversation, Credentials, Prompt}
  alias Brood.Server.Provider.{Failure, HTTP, Loop, Router, Termination, Timing}
  @endpoint "https://api.anthropic.com/v1/messages"
  @model "claude-sonnet-5"
  @version "2023-06-01"

  # Adaptive thinking is the forward-compatible Messages API mode. Claude 4.5
  # is the one still-selectable legacy family that requires a fixed budget.
  @extended_thinking_models [
    "claude-opus-4-5",
    "claude-haiku-4-5",
    "claude-sonnet-4-5"
  ]

  @models_url "https://api.anthropic.com/v1/models"

  @doc false
  def list_models(opts \\ []) do
    case Credentials.resolve("anthropic") do
      {:error, reason} ->
        {:error, {:credentials, reason}}

      {:ok, credential} ->
        case fetch_anthropic_models(credential, opts) do
          {:ok, models} ->
            {:ok, %{models: models, source: credential.source}}

          {:error, reason} ->
            {:error, {:fetch, reason}}
        end
    end
  end

  defp fetch_anthropic_models(credential, opts, after_id \\ nil, acc \\ []) do
    query =
      [{"limit", "100"}] ++
        if is_binary(after_id), do: [{"after_id", after_id}], else: []

    url = @models_url <> "?" <> URI.encode_query(query)

    headers = [
      {"x-api-key", credential.key},
      {"anthropic-version", @version},
      {"user-agent", "brood/0.1"}
    ]

    case Brood.Server.Provider.HTTP.get_json(url, headers, opts) do
      {:ok, body} ->
        page =
          body
          |> Map.get("data", [])
          |> Enum.map(fn entry ->
            id = entry["id"]

            %{
              provider: "anthropic",
              model: id,
              display_name: entry["display_name"],
              hint: entry["display_name"] || "Anthropic API",
              context_limit: entry["max_input_tokens"] || 200_000
            }
          end)

        models = acc ++ page

        if body["has_more"] == true and is_binary(body["last_id"]) do
          fetch_anthropic_models(credential, opts, body["last_id"], models)
        else
          {:ok, Enum.sort_by(models, & &1.model)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def complete(messages, repl), do: complete(messages, repl, fn _ -> :ok end, fn _ -> :ok end)
  def complete(messages, repl, on_delta), do: complete(messages, repl, on_delta, fn _ -> :ok end)

  def complete(messages, repl, on_delta, on_tool),
    do: complete(messages, repl, on_delta, on_tool, fn -> [] end)

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    with {:ok, credential} <- Credentials.resolve("anthropic") do
      spec = %{
        request: &request(&1, credential, on_delta, on_tool, opts),
        tool_calls: fn response ->
          termination = Termination.normalize("Anthropic", response[:stop_reason])

          if Keyword.get(opts, :tool_choice, :auto) == :none or
               termination.kind == :max_tokens do
            []
          else
            tool_uses(response.content)
          end
        end,
        final_text: fn response ->
          termination = Termination.normalize("Anthropic", response[:stop_reason])

          case {termination.kind, round_text(response)} do
            # A max_tokens cap may arrive with truncated prose; route it into
            # Loop's guided recovery instead of silently settling partial text.
            {:max_tokens, _} -> {:error, termination}
            # An empty settling round is only worth retrying when nothing
            # explains it. Anthropic states the cause on message_delta, so the
            # captured stop_reason travels out as a termination and a refusal
            # stops reading like a transient blank round.
            {_, ""} -> {:error, termination}
            {_, text} -> {:ok, text}
          end
        end,
        round_text: &round_text/1,
        final_items: fn response -> [assistant_item(response.content)] end,
        tool_round_items: fn response, results ->
          [assistant_item(hydrate_tool_inputs(response.content)), user_item(results)]
        end,
        metadata: &metadata(&1, opts),
        tool_result: fn call, verdict -> tool_result(call, repl, on_tool, opts, verdict) end,
        tool_failure_result: fn call, reason -> worker_failure(call, reason, on_tool) end,
        pre_classify: fn calls -> pre_classify(calls, repl, on_tool, opts) end,
        resolve_manual: fn call, reason -> resolve_manual_call(call, reason, opts) end,
        denied_result: fn call, kind, reason -> denied_result(call, kind, reason, on_tool) end,
        encode_inbox: &encode_transcript/1,
        on_tool: on_tool,
        on_inbox: on_inbox
      }

      Loop.run(spec, encode_transcript(messages), opts)
    else
      {:error, reason} -> {:error, Failure.credential("anthropic", reason)}
    end
  end

  defp round_text(response) do
    response.content
    |> Enum.filter(&(&1["type"] == "text"))
    |> Enum.map_join("", & &1["text"])
  end

  @max_attempts 4

  defp maybe_put_pool_tag(request, opts) do
    case Keyword.get(opts, :pool_tag) do
      nil -> request
      tag -> Keyword.put(request, :finch, pool_tag: tag)
    end
  end

  defp cache_enabled?(opts) do
    Keyword.get(opts, :cache_control, true) != false and
      (present_binary?(Keyword.get(opts, :cache_pin)) or
         present_binary?(Keyword.get(opts, :cache_namespace)) or
         present_binary?(Keyword.get(opts, :agent_id)))
  end

  defp present_binary?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_binary?(_), do: false

  defp system_payload(opts) do
    system = Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)

    if cache_enabled?(opts) do
      case system do
        text when is_binary(text) and text != "" ->
          [%{type: "text", text: text, cache_control: %{type: "ephemeral"}}]

        other ->
          other
      end
    else
      system
    end
  end

  # Place one rolling cache breakpoint on the last cacheable message block so
  # Anthropic caches the growing conversation prefix across turns and tool-loop
  # rounds without mutating Loop's stored wire input or exceeding Anthropic's
  # 4-breakpoint limit.
  defp messages_payload(input, opts) when is_list(input) do
    merged = merge_adjacent(input)

    if cache_enabled?(opts) do
      merged
      |> Enum.map(&strip_message_cache_control/1)
      |> mark_last_cacheable_message()
    else
      merged
    end
  end

  defp messages_payload(input, _opts), do: input

  defp strip_message_cache_control(%{"content" => blocks} = msg) when is_list(blocks) do
    Map.put(msg, "content", Enum.map(blocks, &strip_block_cache_control/1))
  end

  defp strip_message_cache_control(msg), do: msg

  defp strip_block_cache_control(block) when is_map(block) do
    block |> Map.delete("cache_control") |> Map.delete(:cache_control)
  end

  defp strip_block_cache_control(block), do: block

  defp mark_last_cacheable_message(messages) do
    {reversed, _marked?} =
      messages
      |> Enum.reverse()
      |> Enum.map_reduce(false, fn
        msg, true ->
          {msg, true}

        msg, false ->
          mark_message_tail(msg)
      end)

    Enum.reverse(reversed)
  end

  defp mark_message_tail(%{"content" => text} = msg) when is_binary(text) do
    if String.trim(text) != "" do
      {Map.put(msg, "content", [
         %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}
       ]), true}
    else
      {msg, false}
    end
  end

  defp mark_message_tail(%{"content" => blocks} = msg) when is_list(blocks) do
    {reversed_blocks, marked?} =
      blocks
      |> Enum.reverse()
      |> Enum.map_reduce(false, fn
        block, true ->
          {block, true}

        block, false ->
          if cacheable_block?(block) do
            {Map.put(block, "cache_control", %{"type" => "ephemeral"}), true}
          else
            {block, false}
          end
      end)

    if marked? do
      {Map.put(msg, "content", Enum.reverse(reversed_blocks)), true}
    else
      {msg, false}
    end
  end

  defp mark_message_tail(msg), do: {msg, false}

  defp cacheable_block?(%{"type" => "text", "text" => text}) when is_binary(text),
    do: String.trim(text) != ""

  defp cacheable_block?(%{"type" => type})
       when type in ["tool_result", "tool_use", "image", "document"],
       do: true

  defp cacheable_block?(_), do: false

  defp request(input, credential, on_delta, on_tool, opts, attempt \\ 1) do
    key = {__MODULE__, make_ref()}

    Process.put(
      key,
      {"",
       %{
         blocks: %{},
         usage: %{},
         stop_reason: nil,
         raw_body: "",
         t_start: Timing.now(),
         t_first: nil
       }}
    )

    # `tools: []` asks for a tool-free single verdict — the shape the
    # permission classifier fallback needs. Anthropic rejects a tool_choice
    # without tools, so the field travels with the tool list.
    tools = Keyword.get(opts, :tools, [tool()])

    model = Keyword.get(opts, :model, @model)
    max_tokens = Keyword.get(opts, :max_tokens, 16_384)
    effort = Keyword.get(opts, :effort, "medium")

    thinking = thinking_config(model, max_tokens, effort)

    body =
      %{
        model: model,
        max_tokens: max_tokens,
        system: system_payload(opts),
        messages: messages_payload(input, opts),
        tools: tools,
        stream: true
      }
      |> maybe_put(:thinking, thinking)
      |> maybe_put(:output_config, output_config(model, effort))
      |> then(fn body ->
        # One tool, one execution semantics: calls run sequentially against the
        # live REPL, so ask the model not to emit parallel tool blocks.
        cond do
          tools == [] ->
            body

          Keyword.get(opts, :tool_choice, :auto) == :none ->
            Map.put(body, :tool_choice, %{type: "none"})

          true ->
            Map.put(body, :tool_choice, %{type: "auto", disable_parallel_tool_use: true})
        end
      end)

    request =
      [
        url: @endpoint,
        json: body,
        headers:
          maybe_enable_interleaved_thinking(
            [
              {"x-api-key", credential.key},
              {"anthropic-version", @version},
              {"user-agent", "brood/0.1"}
            ],
            model,
            thinking
          ),
        receive_timeout: 180_000,
        into: fn {:data, chunk}, acc ->
          decode_chunk(key, chunk, on_delta, on_tool)
          {:cont, acc}
        end
      ]
      |> maybe_put_pool_tag(opts)

    response =
      case opts[:request] do
        fun when is_function(fun, 1) -> fun.(request)
        _ -> Req.post(request)
      end

    {_tail, state} =
      Process.delete(key) || {"", %{blocks: %{}, usage: %{}, stop_reason: nil, raw_body: ""}}

    case response do
      {:ok, %{status: status}} when status in 200..299 ->
        timings = Timing.measure(state[:t_start], state[:t_first], Timing.now())
        emit_turn(state.usage, model, timings)

        {:ok,
         %{
           content: state.blocks |> Map.values() |> Enum.sort_by(& &1["index"]),
           usage: state.usage,
           stop_reason: state.stop_reason,
           ttft_ms: timings.ttft_ms,
           duration_ms: timings.duration_ms
         }}

      {:ok, %{status: status} = resp} when status == 429 or status >= 500 ->
        if attempt < @max_attempts do
          delay_ms = HTTP.backoff_delay_ms(HTTP.retry_after_ms(resp), attempt)

          HTTP.notify_retry(
            on_tool,
            "Anthropic",
            attempt,
            @max_attempts,
            "HTTP #{status}",
            delay_ms
          )

          Process.sleep(delay_ms)
          request(input, credential, on_delta, on_tool, opts, attempt + 1)
        else
          {:error,
           "Anthropic returned HTTP #{status} after #{attempt} attempts: #{format_error(error_body(resp.body, state.raw_body))}"}
        end

      {:ok, %{status: status, body: body}} ->
        {:error,
         Failure.http(
           "anthropic",
           "Anthropic",
           status,
           format_error(error_body(body, state.raw_body))
         )}

      {:error, reason} ->
        if attempt < @max_attempts do
          delay_ms = HTTP.backoff_delay_ms(nil, attempt)

          HTTP.notify_retry(
            on_tool,
            "Anthropic",
            attempt,
            @max_attempts,
            HTTP.retry_reason(reason),
            delay_ms
          )

          Process.sleep(delay_ms)
          request(input, credential, on_delta, on_tool, opts, attempt + 1)
        else
          {:error,
           "Anthropic request failed after #{attempt} attempts: #{Exception.message(reason)}"}
        end
    end
  end

  defp thinking_config(model, max_tokens, effort) when is_binary(model) do
    if extended_thinking_model?(model) do
      extended_thinking_config(max_tokens, effort)
    else
      %{type: "adaptive", display: "summarized"}
    end
  end

  defp thinking_config(_, _, _), do: nil

  defp extended_thinking_config(max_tokens, effort)
       when is_integer(max_tokens) and max_tokens > 1_024 do
    target =
      case effort do
        "low" -> 1_024
        "high" -> 8_192
        "xhigh" -> 12_288
        _ -> 4_096
      end

    %{type: "enabled", budget_tokens: min(target, max_tokens - 1)}
  end

  defp extended_thinking_config(_, _), do: nil

  defp output_config(model, effort) when is_binary(model) do
    if not extended_thinking_model?(model) or String.contains?(model, "claude-opus-4-5") do
      %{effort: effort}
    end
  end

  defp output_config(_, _), do: nil

  defp extended_thinking_model?(model), do: model_family?(model, @extended_thinking_models)

  defp maybe_enable_interleaved_thinking(headers, model, %{type: "enabled"}) do
    if model_family?(model, ["claude-opus-4-5", "claude-sonnet-4-5"]) do
      [{"anthropic-beta", "interleaved-thinking-2025-05-14"} | headers]
    else
      headers
    end
  end

  defp maybe_enable_interleaved_thinking(headers, _model, _thinking), do: headers

  defp model_family?(model, families),
    do: is_binary(model) and Enum.any?(families, &String.contains?(model, &1))

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp tool,
    do: %{
      name: "elixir_repl",
      description:
        "Evaluate Elixir code in the persistent agent REPL and return its result. " <>
          "Write the description argument first, then code, so progress renders immediately.",
      input_schema: %{
        type: "object",
        properties:
          Jason.OrderedObject.new(
            description: %{
              type: "string",
              description:
                "Short friendly present-progress phrase describing this call. " <>
                  "Provide this argument before code."
            },
            code: %{type: "string", description: "Elixir source to evaluate."}
          ),
        required: ["description", "code"]
      }
    }

  defp decode_chunk(key, chunk, on_delta, on_tool) do
    {tail, state} = Process.get(key)
    state = Map.update!(state, :raw_body, &append_raw_body(&1, chunk))

    frames = String.split(tail <> chunk, "\n\n")
    {done, [tail]} = Enum.split(frames, -1)

    state =
      Enum.reduce(done, state, fn frame, acc ->
        Enum.reduce(sse(frame), acc, fn event, acc ->
          consume(event, acc, on_delta, on_tool) |> stamp_first_token(event)
        end)
      end)

    Process.put(key, {tail, state})
  end

  defp sse(frame),
    do:
      frame
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        case String.split(line, ": ", parts: 2) do
          ["data", json] ->
            case Jason.decode(json) do
              {:ok, event} -> [event]
              _ -> []
            end

          _ ->
            []
        end
      end)

  # A thinking block opening starts a new reasoning row in the terminal, the
  # same boundary the Responses providers signal with reasoning_summary_part.
  defp consume(
         %{
           "type" => "content_block_start",
           "index" => i,
           "content_block" => %{"type" => "thinking"} = block
         },
         state,
         _,
         tool
       ),
       do:
         (
           tool.(%{event: "reasoning.part"})
           put_in(state, [:blocks, i], Map.put(block, "index", i))
         )

  defp consume(
         %{"type" => "content_block_start", "index" => i, "content_block" => block},
         state,
         _,
         _
       ),
       do: put_in(state, [:blocks, i], Map.put(block, "index", i))

  defp consume(
         %{
           "type" => "content_block_delta",
           "index" => i,
           "delta" => %{"type" => "text_delta", "text" => text}
         },
         state,
         delta,
         _
       ) do
    delta.(text)
    update_in(state, [:blocks, i, "text"], &((&1 || "") <> text))
  end

  # Extended-thinking blocks are opaque provider continuations. Anthropic
  # requires their signed content to be replayed verbatim after a tool turn;
  # retaining only content_block_start produces an unsigned thinking block and
  # makes the next request fail with HTTP 400.
  defp consume(
         %{
           "type" => "content_block_delta",
           "index" => i,
           "delta" => %{"type" => "thinking_delta", "thinking" => thinking}
         },
         state,
         _,
         tool
       ),
       do:
         (
           # Stream the thinking text to subscribers too: extended thinking is
           # visible reasoning, and the conversation persists it so it survives
           # agent switches instead of existing only inside this request.
           tool.(%{event: "reasoning.delta", text: thinking})
           update_in(state, [:blocks, i, "thinking"], &((&1 || "") <> thinking))
         )

  defp consume(
         %{
           "type" => "content_block_delta",
           "index" => i,
           "delta" => %{"type" => "signature_delta", "signature" => signature}
         },
         state,
         _,
         _
       ),
       do: update_in(state, [:blocks, i, "signature"], &((&1 || "") <> signature))

  defp consume(
         %{
           "type" => "content_block_delta",
           "index" => i,
           "delta" => %{"type" => "input_json_delta", "partial_json" => json}
         },
         state,
         _,
         tool
       ),
       do:
         (
           tool.(%{
             event: "tool.call.delta",
             tool: "elixir_repl",
             call_id: get_in(state, [:blocks, i, "id"]) || "streaming",
             code: json
           })

           update_in(state, [:blocks, i, "input_json"], &((&1 || "") <> json))
         )

  defp consume(%{"type" => "message_start", "message" => message}, state, _, _),
    do: %{state | usage: message["usage"] || %{}}

  # message_delta carries the turn's terminating signal in its "delta" object,
  # alongside usage. Discarding it is what made a refusal indistinguishable
  # from an ordinary empty round and got it retried against a deterministic
  # trigger.
  defp consume(%{"type" => "message_delta"} = event, state, _, _) do
    %{
      state
      | usage: Map.merge(state.usage, event["usage"] || %{}),
        stop_reason: stop_reason(event) || state.stop_reason
    }
  end

  defp consume(_, state, _, _), do: state

  defp stop_reason(event) do
    case get_in(event, ["delta", "stop_reason"]) || event["stop_reason"] do
      reason when is_binary(reason) and reason != "" -> reason
      _ -> nil
    end
  end

  defp tool_uses(content) do
    content
    |> Enum.filter(&(&1["type"] == "tool_use"))
    |> Enum.map(&hydrate_tool_input/1)
  end

  # Anthropic streams a tool's JSON arguments in input_json_delta events. The
  # block's initial input is commonly {}, so use the accumulated JSON before
  # dispatching instead of treating a valid call as an unknown tool.
  defp hydrate_tool_input(%{"input_json" => json} = call) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, input} when is_map(input) ->
        call |> Map.delete("input_json") |> Map.put("input", input)

      _ ->
        call
    end
  end

  defp hydrate_tool_input(call), do: call

  defp hydrate_tool_inputs(content) do
    Enum.map(content, fn
      %{"type" => "tool_use"} = call -> hydrate_tool_input(call)
      block -> block
    end)
  end

  defp tool_result(
         %{"id" => id, "name" => "elixir_repl", "input" => %{"code" => code} = input},
         repl,
         event,
         opts,
         verdict
       )
       when is_binary(code) do
    description = Brood.Server.ToolDescription.normalize(input["description"], code)

    stream = fn text ->
      event.(%{event: "tool.output", tool: "elixir_repl", call_id: id, text: text})
    end

    event_context = %{
      tool: "elixir_repl",
      call_id: id,
      description: description
    }

    eval_options =
      [
        stats: true,
        on_event: event,
        event_context: event_context,
        authorization_context: Keyword.get(opts, :authorization_context),
        on_authorized: fn ->
          event.(Map.merge(event_context, %{event: "tool.started", code: code}))
        end
      ]
      |> pre_authorized(verdict)

    {status, output} =
      case safe_eval(repl, code, stream, eval_options) do
        {:ok, value} -> {"success", value}
        {:error, reason} -> {"failure", "REPL error: #{reason}"}
      end

    stats = eval_stats(repl)
    attachments = AgentRepl.take_attachments(repl)
    output = with_see_captions(output, attachments)

    feedback =
      event.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: id,
        code: code,
        description: description,
        status: status,
        output: output,
        attachments: attachments,
        files_changed: stats.files_changed,
        lines_changed: stats.lines_changed,
        diff: stats.diff
      })

    output = Brood.Server.ToolFeedback.append(output, feedback)

    %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "content" => tool_result_content(output, attachments),
      "is_error" => status != "success"
    }
  end

  defp tool_result(%{"id" => id, "name" => name}, _, event, _opts, _verdict) do
    output = "Unknown tool: #{name}"

    output =
      Brood.Server.ToolFeedback.complete(output, event, %{
        event: "tool.completed",
        tool: name,
        call_id: id,
        code: "",
        status: "failure"
      })

    %{"type" => "tool_result", "tool_use_id" => id, "content" => output, "is_error" => true}
  end

  defp pre_classify(calls, repl, on_tool, opts) do
    candidates =
      for call <- calls, {:ok, call_id, code, description} <- [repl_source(call)] do
        {call, code, %{tool: "elixir_repl", call_id: call_id, description: description}}
      end

    case candidates do
      [] ->
        []

      _ ->
        case safe_pre_classify(repl, candidates, on_tool, opts) do
          {:ok, verdicts} -> Enum.zip(Enum.map(candidates, &elem(&1, 0)), verdicts)
          :error -> []
        end
    end
  end

  defp safe_pre_classify(repl, candidates, on_tool, opts) do
    {:ok,
     AgentRepl.pre_classify(
       repl,
       Enum.map(candidates, fn {_call, code, context} -> {code, context} end),
       on_event: on_tool,
       authorization_context: Keyword.get(opts, :authorization_context)
     )}
  catch
    :exit, _reason -> :error
  end

  defp repl_source(%{"id" => id, "name" => "elixir_repl", "input" => %{"code" => code} = input})
       when is_binary(code) do
    {:ok, id, code, Brood.Server.ToolDescription.normalize(input["description"], code)}
  end

  defp repl_source(_call), do: :error

  defp denied_result(%{"id" => id} = call, kind, reason, on_tool) do
    {code, description} =
      case repl_source(call) do
        {:ok, _id, code, description} -> {code, description}
        :error -> {"", ""}
      end

    output = "REPL error: evaluation denied (#{kind}): #{reason}"

    feedback =
      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: id,
        code: code,
        description: description,
        status: "failure",
        output: output,
        files_changed: 0,
        lines_changed: 0,
        diff: []
      })

    %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "content" => Brood.Server.ToolFeedback.append(output, feedback),
      "is_error" => true
    }
  end

  defp pre_authorized(options, {:allow, reason}),
    do: Keyword.put(options, :pre_authorized, reason)

  defp pre_authorized(options, _verdict), do: options

  defp resolve_manual_call(call, reason, opts) do
    conversation = Keyword.get(opts, :conversation)

    with true <- is_pid(conversation) or (is_atom(conversation) and not is_nil(conversation)),
         {:ok, call_id, code, description} <- repl_source(call) do
      Conversation.await_manual_approval(
        call_id,
        %{tool: "elixir_repl", description: description, source: code, reason: reason},
        conversation
      )
    else
      _ -> :deny
    end
  end

  defp worker_failure(%{"id" => id} = call, reason, event) do
    output = "Tool worker failed: " <> inspect(reason)
    name = call["name"] || "unknown"

    output =
      Brood.Server.ToolFeedback.complete(output, event, %{
        event: "tool.completed",
        tool: name,
        call_id: id,
        code: "",
        status: "failure"
      })

    %{"type" => "tool_result", "tool_use_id" => id, "content" => output, "is_error" => true}
  end

  # A timed-out or crashed eval must surface as a tool error the model can react
  # to; letting the exit propagate would kill the whole inference run.
  defp eval_stats(repl) do
    Brood.Server.WorktreeLock.take_stats(AgentRepl.agent_id(repl)) ||
      %{files_changed: 0, lines_changed: 0, diff: []}
  end

  defp safe_eval(repl, code, output, options) do
    AgentRepl.eval(repl, code, output, options)
  catch
    :exit, {:timeout, _} ->
      {:error, "evaluation call timed out; the REPL may still be busy running it"}

    :exit, reason ->
      {:error, "evaluation crashed: #{inspect(reason)}"}
  end

  # Native Messages requires alternating roles and a tool_result immediately after its tool_use.
  defp encode_transcript(items),
    do: items |> Enum.flat_map(&encode_item/1) |> drop_orphan_tool_pairs() |> merge_adjacent()

  defp encode_item(%{role: role, text: text} = message)
       when role in ["user", "assistant", "system"] do
    blocks =
      if role == "assistant",
        do: [],
        else: message |> Brood.Server.Attachments.from_message() |> image_blocks()

    [
      %{
        "role" => if(role == "system", do: "user", else: role),
        "content" => [%{"type" => "text", "text" => text}] ++ blocks
      }
    ]
  end

  defp encode_item(%{"role" => role, "content" => content}) when role in ["user", "assistant"],
    do: [%{"role" => role, "content" => content}]

  defp encode_item(%{role: "tool", call_id: id, code: code} = message) do
    tool_name = message[:tool] || "elixir_repl"
    description = message[:description] || ""

    [
      %{
        "role" => "assistant",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => id,
            "name" => tool_name,
            "input" => %{"description" => description, "code" => code}
          }
        ]
      },
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => id,
            "content" =>
              tool_result_content(message.output, Brood.Server.Attachments.from_message(message))
          }
        ]
      }
    ]
  end

  defp encode_item(%{role: "tool", call_id: id, output: output} = message),
    do: [
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => id,
            "content" =>
              tool_result_content(output, Brood.Server.Attachments.from_message(message))
          }
        ]
      }
    ]

  defp encode_item(%{type: "message", role: role, content: content} = item) do
    blocks =
      if role == "assistant",
        do: [],
        else: item |> Brood.Server.Attachments.from_message() |> image_blocks()

    [
      %{
        "role" => role,
        "content" =>
          Enum.map(content, fn c -> %{"type" => "text", "text" => c[:text] || c["text"] || ""} end) ++
            blocks
      }
    ]
  end

  defp encode_item(%{type: "function_call", call_id: id, name: name, arguments: args}),
    do: [
      %{
        "role" => "assistant",
        "content" => [
          %{"type" => "tool_use", "id" => id, "name" => name, "input" => decode_input(args)}
        ]
      }
    ]

  defp encode_item(%{
         "type" => "function_call",
         "call_id" => id,
         "name" => name,
         "arguments" => args
       }),
       do: [
         %{
           "role" => "assistant",
           "content" => [
             %{"type" => "tool_use", "id" => id, "name" => name, "input" => decode_input(args)}
           ]
         }
       ]

  defp encode_item(%{type: "function_call_output", call_id: id, output: output}),
    do: [
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => id,
            "content" => encode_function_call_output(output)
          }
        ]
      }
    ]

  defp encode_item(%{"type" => "function_call_output", "call_id" => id, "output" => output}),
    do: [
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => id,
            "content" => encode_function_call_output(output)
          }
        ]
      }
    ]

  defp encode_item(_), do: []

  # Hydrated at request-build time; a missing file skips the image block
  # (logged by Attachments) while the text survives.
  defp with_see_captions(output, attachments) do
    captions =
      attachments
      |> Enum.map(& &1[:caption])
      |> Enum.reject(&(&1 in [nil, ""]))

    case captions do
      [] -> output
      texts -> output <> "\n" <> Enum.map_join(texts, "\n", &("[see] " <> &1))
    end
  end

  # A string is the common case. Images Brood.see/2 loaded during this eval
  # become content blocks so they ride the tool_result, not a fake user row.
  defp encode_function_call_output(output) when is_binary(output), do: output

  defp encode_function_call_output(output) when is_list(output) do
    blocks =
      Enum.flat_map(output, fn
        %{type: type, text: text} when type in ["input_text", "text"] and is_binary(text) ->
          [%{"type" => "text", "text" => text}]

        %{"type" => type, "text" => text}
        when type in ["input_text", "text"] and is_binary(text) ->
          [%{"type" => "text", "text" => text}]

        %{type: "input_image", image_url: url} when is_binary(url) ->
          data_url_image_block(url)

        %{"type" => "input_image", "image_url" => url} when is_binary(url) ->
          data_url_image_block(url)

        %{"type" => "image", "source" => %{"type" => "base64"}} = block ->
          [block]

        _ ->
          []
      end)

    if blocks == [], do: "", else: blocks
  end

  defp encode_function_call_output(_output), do: ""

  defp data_url_image_block(url) do
    case Brood.Server.Attachments.parse_data_url(url) do
      {:ok, media_type, data} ->
        [
          %{
            "type" => "image",
            "source" => %{"type" => "base64", "media_type" => media_type, "data" => data}
          }
        ]

      :error ->
        []
    end
  end

  defp tool_result_content(output, []), do: output

  defp tool_result_content(output, attachments) do
    [%{"type" => "text", "text" => output}] ++ image_blocks(attachments)
  end

  defp image_blocks(attachments) do
    Enum.flat_map(attachments, fn attachment ->
      case Brood.Server.Attachments.wire_encode(attachment) do
        {:ok, %{data: data, media_type: wire_type}} ->
          [
            %{
              "type" => "image",
              "source" => %{"type" => "base64", "media_type" => wire_type, "data" => data}
            }
          ]

        :error ->
          []
      end
    end)
  end

  defp decode_input(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, value} -> value
      _ -> %{}
    end
  end

  defp decode_input(value), do: value

  defp merge_adjacent(messages) do
    messages
    |> Enum.reduce([], fn message, acc ->
      case acc do
        [%{"role" => role, "content" => content} = previous | rest]
        when is_list(content) ->
          case message do
            %{"role" => ^role, "content" => next_content} when is_list(next_content) ->
              [Map.put(previous, "content", merge_content(role, content, next_content)) | rest]

            _ ->
              [message | acc]
          end

        _ ->
          [message | acc]
      end
    end)
    |> Enum.reverse()
  end

  # Merging two assistant turns (e.g. prose committed by a max_tokens recovery
  # followed by a thinking + tool_use round) must keep thinking blocks leading
  # the merged turn: with extended thinking enabled Anthropic rejects an
  # assistant turn whose tool_use is not preceded by its thinking. The blocks
  # move intact, so their signatures stay valid.
  defp merge_content("assistant", content, next_content) do
    {thinking, other} = Enum.split_with(content ++ next_content, &thinking_block?/1)
    thinking ++ other
  end

  defp merge_content(_role, content, next_content), do: content ++ next_content

  defp thinking_block?(%{"type" => type}) when type in ["thinking", "redacted_thinking"],
    do: true

  defp thinking_block?(_block), do: false

  # Anthropic requires each tool_use to be answered by tool_result blocks in
  # the immediately following user message. Persisted/interrupted turns can
  # violate that constraint; remove the incomplete pair rather than poisoning
  # every later request with an HTTP 400.
  defp drop_orphan_tool_pairs(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reduce([], fn {message, index}, acc ->
      next = Enum.at(messages, index + 1)

      results =
        if next && next["role"] == "user",
          do: tool_result_ids(next["content"]),
          else: MapSet.new()

      content =
        message["content"]
        |> sanitize_thinking_blocks()
        |> Enum.reject(fn
          %{"type" => "tool_use", "id" => id} ->
            not MapSet.member?(results, id)

          %{"type" => "tool_result", "tool_use_id" => id} ->
            previous = Enum.at(messages, index - 1)

            prior_ids =
              if previous && previous["role"] == "assistant",
                do: tool_use_ids(previous["content"]),
                else: MapSet.new()

            not MapSet.member?(prior_ids, id)

          _ ->
            false
        end)

      if content == [], do: acc, else: acc ++ [Map.put(message, "content", content)]
    end)
  end

  # Never fabricate provider-native thinking state from durable/corrupt input.
  # A complete signed block may be replayed unchanged; an incomplete block is
  # discarded, while its ordinary text/tool context remains usable.
  defp sanitize_thinking_blocks(blocks) do
    Enum.reject(blocks, fn
      %{"type" => "thinking", "thinking" => thinking, "signature" => signature}
      when is_binary(thinking) and is_binary(signature) and signature != "" ->
        false

      %{"type" => "thinking"} ->
        true

      %{"type" => "redacted_thinking", "data" => data} when is_binary(data) and data != "" ->
        false

      %{"type" => "redacted_thinking"} ->
        true

      _ ->
        false
    end)
  end

  defp tool_use_ids(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "tool_use", "id" => id} -> [id]
      _ -> []
    end)
    |> MapSet.new()
  end

  defp tool_result_ids(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "tool_result", "tool_use_id" => id} -> [id]
      _ -> []
    end)
    |> MapSet.new()
  end

  defp assistant_item(content),
    do: %{"role" => "assistant", "content" => Enum.map(content, &Map.delete(&1, "index"))}

  defp user_item(content), do: %{"role" => "user", "content" => content}

  # One event per settled HTTP round, emitted here rather than from metadata/2
  # because the Loop calls that builder twice for a halting round and would
  # double-count. Anthropic reports the three input counters separately; they
  # are kept separate so cache economics stay readable.
  defp emit_turn(usage, model, timings) do
    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: usage["input_tokens"] || 0,
        cache_read_tokens: usage["cache_read_input_tokens"] || 0,
        cache_creation_tokens: usage["cache_creation_input_tokens"] || 0,
        output_tokens: usage["output_tokens"] || 0
      }
      |> Map.merge(timings),
      %{provider: "anthropic", model: model}
    )
  end

  defp stamp_first_token(state, %{"type" => "content_block_delta"}),
    do: Timing.stamp_first(state)

  defp stamp_first_token(state, _event), do: state

  defp metadata(response, opts) do
    model = Keyword.get(opts, :model, @model)
    uncached = response.usage["input_tokens"] || 0
    cache_read = response.usage["cache_read_input_tokens"] || 0
    cache_creation = response.usage["cache_creation_input_tokens"] || 0
    cached = cache_read + cache_creation

    %{
      model: model,
      context_limit: Router.context_limit("anthropic", model),
      input_tokens: uncached + cached,
      cached_input_tokens: cached,
      output_tokens: response.usage["output_tokens"] || 0,
      ttft_ms: Map.get(response, :ttft_ms),
      duration_ms: Map.get(response, :duration_ms),
      effort: Keyword.get(opts, :effort, "medium"),
      service_tier: Keyword.get(opts, :service_tier, "default"),
      fast_mode: Keyword.get(opts, :fast_mode, false)
    }
  end

  # Req's streaming callback consumes response chunks, so non-2xx response.body is
  # commonly empty. Keep a bounded copy of the wire body for actionable errors.
  defp append_raw_body(body, chunk), do: String.slice(body <> chunk, 0, 16_384)

  defp error_body(_body, streamed) when is_binary(streamed) and streamed != "", do: streamed
  defp error_body(body, _streamed), do: body

  defp format_error(body) when is_binary(body), do: String.slice(body, 0, 2_000)

  defp format_error(body), do: inspect(body, limit: 20)
end
