defmodule Brood.Server.Provider.ChatCompletions do
  @moduledoc """
  Shared OpenAI-compatible Chat Completions engine.

  Provider modules supply wire identity and credentials while this module owns
  streaming assembly, retry behavior, transcript continuation, and the shared
  agentic REPL loop.
  """

  alias Brood.Server.{AgentRepl, Conversation, Prompt}
  alias Brood.Server.Provider.{Failure, HTTP, Loop, Termination, Timing}

  @max_attempts 4

  def complete(config, messages, repl, on_delta, on_tool, on_inbox, opts)
      when is_map(config) and is_list(messages) and (is_pid(repl) or is_nil(repl)) and
             is_function(on_delta, 1) and is_function(on_tool, 1) and
             is_function(on_inbox, 0) do
    with {:ok, credential} <- config.credential.() do
      {opts, on_inbox} = live_authorization_context(opts, on_inbox)

      spec = %{
        request: &request(config, &1, credential, on_delta, on_tool, opts),
        tool_calls: fn round ->
          termination = Termination.normalize(config.name, round.finish_reason)

          if Keyword.get(opts, :tool_choice, :auto) == :none or
               termination.kind == :max_tokens do
            []
          else
            tool_calls(round)
          end
        end,
        final_text: &final_text(config, &1),
        round_text: & &1.content,
        final_items: fn round -> [assistant_message(round)] end,
        tool_round_items: fn round, results -> [assistant_message(round) | results] end,
        metadata: &metadata(config, &1, opts),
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
      {:error, reason} -> {:error, Failure.credential(config.provider_id, reason)}
    end
  end

  defp live_authorization_context(opts, on_inbox) do
    case Keyword.get(opts, :authorization_context) do
      %{agent_id: _agent_id} = snapshot ->
        {:ok, tracker} = Agent.start_link(fn -> snapshot end)

        drain = fn ->
          messages = on_inbox.()
          Agent.update(tracker, &Brood.Server.PermissionContext.extend(&1, messages))
          messages
        end

        {Keyword.put(opts, :authorization_context, fn -> Agent.get(tracker, & &1) end), drain}

      _ ->
        {opts, on_inbox}
    end
  end

  defp final_text(config, round) do
    termination = Termination.normalize(config.name, round.finish_reason)

    case {termination.kind, round.content} do
      {:max_tokens, _} -> {:error, termination}
      {_, ""} -> {:error, termination}
      {_, text} -> {:ok, text}
    end
  end

  defp request(config, input, credential, on_delta, on_tool, opts, attempt \\ 1) do
    key = {__MODULE__, make_ref()}
    Process.put(key, {"", Map.put(empty_round(), :t_start, Timing.now())})

    try do
      tools = Keyword.get(opts, :tools, [tool()])
      model = Keyword.get(opts, :model, config.default_model)

      body =
        %{
          model: model,
          messages: [
            %{
              "role" => "system",
              "content" => Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)
            }
            | merge_assistant_runs(input)
          ],
          tools: tools,
          stream: true
        }
        |> maybe_put_field(Map.get(config, :include_tool_stream, true), :tool_stream, true)
        |> maybe_put_field(Map.get(config, :include_thinking, true), :thinking, %{type: "enabled"})
        |> maybe_put_reasoning_effort(config, opts)
        |> then(fn body ->
          if Map.get(config, :include_stream_options, true) and
               Keyword.get(opts, :include_stream_options, true) do
            Map.put(body, :stream_options, %{include_usage: true})
          else
            body
          end
        end)
        |> then(fn body ->
          cond do
            tools == [] -> body
            Keyword.get(opts, :tool_choice, :auto) == :none -> Map.put(body, :tool_choice, "none")
            true -> Map.put(body, :tool_choice, "auto")
          end
        end)
        |> Map.merge(payload_extras(config, opts))

      request =
        [
          url: config.endpoint,
          json: put_cache_key(body, config, opts),
          headers: pin_cache_headers(config.headers.(credential), config, opts),
          receive_timeout: Keyword.get(opts, :receive_timeout, 180_000),
          into: fn {:data, chunk}, {req, response} ->
            decode_chunk(key, chunk, response, on_delta, on_tool)
            {:cont, {req, response}}
          end
        ]
        |> maybe_put_pool_tag(opts)

      response =
        case Keyword.get(opts, :request) do
          fun when is_function(fun, 1) -> fun.(request)
          _ -> Req.post(request)
        end

      round = finish_round(key, on_delta, on_tool)

      case response do
        {:ok, %{status: status}} when status in 200..299 ->
          emit_deferred(round, on_delta, on_tool)

          timings =
            Timing.measure(Map.get(round, :t_start), Map.get(round, :t_first), Timing.now())

          emit_turn(config.provider_id, model, round.usage, timings)
          {:ok, round |> Map.merge(timings) |> Map.put(:model, round.model || model)}

        {:ok, %{status: status} = resp} when status == 429 or status >= 500 ->
          if attempt < @max_attempts do
            retry_after = retry_after_ms(resp)

            HTTP.notify_retry(
              on_tool,
              config.name,
              attempt,
              @max_attempts,
              "HTTP #{status}",
              retry_after
            )

            backoff(opts, retry_after, attempt)
            request(config, input, credential, on_delta, on_tool, opts, attempt + 1)
          else
            {:error,
             "#{config.name} returned HTTP #{status} after #{attempt} attempts: #{format_error(error_body(resp, round.raw_body))}"}
          end

        {:ok, %{status: status} = resp} ->
          {:error,
           Failure.http(
             config.provider_id,
             config.name,
             status,
             format_error(error_body(resp, round.raw_body))
           )}

        {:error, reason} ->
          streamed? =
            Map.get(round, :t_first) != nil or round.content != "" or
              map_size(round.tool_calls) > 0

          if attempt < @max_attempts and
               HTTP.retryable?(reason,
                 retry_timeout: Map.get(config, :retry_timeout, true),
                 streamed?: streamed?
               ) do
            HTTP.notify_retry(
              on_tool,
              config.name,
              attempt,
              @max_attempts,
              HTTP.retry_reason(reason)
            )

            backoff(opts, nil, attempt)
            request(config, input, credential, on_delta, on_tool, opts, attempt + 1)
          else
            {:error,
             "#{config.name} request failed after #{attempt} attempts: #{exception_message(reason)}"}
          end
      end
    after
      Process.delete(key)
    end
  end

  defp maybe_put_field(map, true, key, value), do: Map.put(map, key, value)
  defp maybe_put_field(map, _false, _key, _value), do: map

  defp maybe_put_reasoning_effort(body, config, opts) do
    effort =
      case Map.get(config, :reasoning_effort) do
        fun when is_function(fun, 1) -> fun.(opts)
        _ -> reasoning_effort(opts)
      end

    if is_binary(effort) and effort != "" do
      Map.put(body, :reasoning_effort, effort)
    else
      body
    end
  end

  defp reasoning_effort(opts) do
    case Keyword.get(opts, :effort, "medium") do
      "xhigh" -> "max"
      effort -> effort
    end
  end

  defp payload_extras(config, opts) do
    case Map.get(config, :payload_extras) do
      fun when is_function(fun, 1) -> fun.(opts)
      _ -> %{}
    end
  end

  defp maybe_put_pool_tag(request, opts) do
    case Keyword.get(opts, :pool_tag) do
      nil -> request
      tag -> Keyword.put(request, :finch, pool_tag: tag)
    end
  end

  defp retry_after_ms(response) do
    HTTP.retry_after_ms(response)
  rescue
    _exception -> nil
  end

  defp backoff(opts, retry_after, attempt) do
    case Keyword.get(opts, :backoff) do
      fun when is_function(fun, 2) -> fun.(retry_after, attempt)
      _ -> HTTP.backoff(retry_after, attempt)
    end
  end

  defp empty_round do
    %{
      content: "",
      reasoning: "",
      reasoning_started?: false,
      tool_calls: %{},
      usage: %{},
      model: nil,
      finish_reason: nil,
      raw_body: "",
      callbacks: []
    }
  end

  defp decode_chunk(key, chunk, response, on_delta, on_tool) when is_binary(chunk) do
    {tail, round} = Process.get(key, {"", empty_round()})
    round = %{round | raw_body: String.slice(round.raw_body <> chunk, 0, 16_384)}
    frames = String.split(String.replace(tail <> chunk, "\r\n", "\n"), "\n\n")
    {done, [tail]} = Enum.split(frames, -1)
    mode = stream_mode(response)
    round = Enum.reduce(done, round, &consume_frame(&1, &2, mode, on_delta, on_tool))
    Process.put(key, {tail, round})
  end

  defp stream_mode(%{status: status}) when status in 200..299, do: :emit
  defp stream_mode(%{status: _status}), do: :discard
  defp stream_mode(_response), do: :defer

  defp put_cache_key(json, config, opts) do
    if Map.get(config, :include_prompt_cache_key, true) do
      case cache_pin(opts) do
        nil -> json
        pin -> Map.put(json, :prompt_cache_key, pin)
      end
    else
      json
    end
  end

  defp pin_cache_headers(headers, config, opts) do
    case {cache_header(config), cache_pin(opts)} do
      {name, pin} when is_binary(name) and is_binary(pin) ->
        List.keystore(headers, name, 0, {name, pin})

      _ ->
        headers
    end
  end

  defp cache_header(%{cache_header: name}) when is_binary(name) and name != "", do: name
  defp cache_header(_config), do: nil

  defp cache_pin(opts) do
    case Keyword.get(opts, :cache_pin) do
      pin when is_binary(pin) and pin != "" ->
        pin

      _ ->
        case Keyword.get(opts, :agent_id) do
          agent_id when is_binary(agent_id) and agent_id != "" ->
            case Keyword.get(opts, :cache_namespace) do
              ns when is_binary(ns) and ns != "" -> "brood-" <> agent_id <> "-" <> ns
              _ -> "brood-" <> agent_id
            end

          _ ->
            nil
        end
    end
  end

  defp finish_round(key, on_delta, on_tool) do
    case Process.delete(key) do
      {tail, round} when is_binary(tail) ->
        consume_frame(tail, round, :defer, on_delta, on_tool)

      _ ->
        empty_round()
    end
  end

  defp emit_deferred(round, on_delta, on_tool) do
    round.callbacks
    |> Enum.reverse()
    |> Enum.each(fn
      {:delta, text} -> on_delta.(text)
      {:tool, event} -> on_tool.(event)
    end)
  end

  defp consume_frame(frame, round, mode, on_delta, on_tool) do
    frame
    |> String.split("\n")
    |> Enum.reduce(round, fn
      "data:" <> data, acc ->
        case String.trim(data) do
          "" ->
            acc

          "[DONE]" ->
            acc

          json ->
            case Jason.decode(json) do
              {:ok, event} when is_map(event) ->
                consume_event(event, acc, mode, on_delta, on_tool)

              _ ->
                acc
            end
        end

      _, acc ->
        acc
    end)
  end

  defp consume_event(event, round, mode, on_delta, on_tool) do
    round =
      round
      |> maybe_set(:model, event["model"])
      |> merge_usage(event["usage"])

    event
    |> Map.get("choices", [])
    |> Enum.reduce(round, fn choice, acc ->
      delta = choice["delta"] || %{}

      acc
      |> consume_reasoning(delta["reasoning_content"], mode, on_tool)
      |> consume_content(delta["content"], mode, on_delta)
      |> consume_tool_fragments(delta["tool_calls"], mode, on_tool)
      |> maybe_set(:finish_reason, choice["finish_reason"])
    end)
    |> stamp_first_token(event)
  end

  defp stamp_first_token(round, event) do
    if Map.get(round, :t_first) == nil and delta_event?(event),
      do: Timing.stamp_first(round),
      else: round
  end

  defp delta_event?(%{"choices" => choices}) when is_list(choices) do
    Enum.any?(choices, fn choice ->
      delta = choice["delta"] || %{}

      (is_binary(delta["content"]) and delta["content"] != "") or
        (is_binary(delta["reasoning_content"]) and delta["reasoning_content"] != "") or
        (is_list(delta["tool_calls"]) and delta["tool_calls"] != [])
    end)
  end

  defp delta_event?(_event), do: false

  defp consume_reasoning(round, text, mode, on_tool)
       when is_binary(text) and text != "" do
    round =
      if round.reasoning_started? do
        round
      else
        dispatch(round, {:tool, %{event: "reasoning.part"}}, mode, nil, on_tool)
      end

    round
    |> dispatch({:tool, %{event: "reasoning.delta", text: text}}, mode, nil, on_tool)
    |> Map.put(:reasoning, round.reasoning <> text)
    |> Map.put(:reasoning_started?, true)
  end

  defp consume_reasoning(round, _text, _mode, _on_tool), do: round

  defp consume_content(round, text, mode, on_delta) when is_binary(text) and text != "" do
    round
    |> dispatch({:delta, text}, mode, on_delta, nil)
    |> Map.put(:content, round.content <> text)
  end

  defp consume_content(round, _text, _mode, _on_delta), do: round

  defp consume_tool_fragments(round, fragments, mode, on_tool) when is_list(fragments) do
    Enum.reduce(fragments, round, fn fragment, acc ->
      index = fragment["index"] || 0
      function = fragment["function"] || %{}
      previous = Map.get(acc.tool_calls, index, %{index: index, id: "", name: "", arguments: ""})

      call = %{
        previous
        | id: append_fragment(previous.id, fragment["id"]),
          name: append_fragment(previous.name, function["name"]),
          arguments: append_fragment(previous.arguments, function["arguments"])
      }

      arguments = function["arguments"]

      acc =
        if is_binary(arguments) and arguments != "" do
          dispatch(
            acc,
            {:tool,
             %{
               event: "tool.call.delta",
               tool: if(call.name == "", do: "elixir_repl", else: call.name),
               call_id: if(call.id == "", do: "streaming", else: call.id),
               code: arguments
             }},
            mode,
            nil,
            on_tool
          )
        else
          acc
        end

      put_in(acc, [:tool_calls, index], call)
    end)
  end

  defp consume_tool_fragments(round, _fragments, _mode, _on_tool), do: round

  defp dispatch(round, callback, :defer, _on_delta, _on_tool),
    do: %{round | callbacks: [callback | round.callbacks]}

  defp dispatch(round, {:delta, text}, :emit, on_delta, _on_tool) do
    on_delta.(text)
    round
  end

  defp dispatch(round, {:tool, event}, :emit, _on_delta, on_tool) do
    on_tool.(event)
    round
  end

  defp dispatch(round, _callback, :discard, _on_delta, _on_tool), do: round

  defp append_fragment(current, fragment) when is_binary(fragment), do: current <> fragment
  defp append_fragment(current, _fragment), do: current

  defp maybe_set(round, _key, value) when value in [nil, ""], do: round
  defp maybe_set(round, key, value), do: Map.put(round, key, value)

  defp merge_usage(round, usage) when is_map(usage) and map_size(usage) > 0,
    do: %{round | usage: Map.merge(round.usage, usage)}

  defp merge_usage(round, _usage), do: round

  defp tool_calls(round) do
    round.tool_calls
    |> Map.values()
    |> Enum.sort_by(& &1.index)
    |> Enum.map(fn call ->
      %{
        "id" => if(call.id == "", do: "call_#{call.index}", else: call.id),
        "name" => call.name,
        "arguments" => call.arguments
      }
    end)
  end

  defp assistant_message(round) do
    %{"role" => "assistant"}
    |> maybe_put(
      "content",
      if(round.content == "" and map_size(round.tool_calls) > 0, do: nil, else: round.content)
    )
    |> maybe_put("reasoning_content", blank_to_nil(round.reasoning))
    |> maybe_put(
      "tool_calls",
      case tool_calls(round) do
        [] ->
          nil

        calls ->
          Enum.map(calls, fn call ->
            %{
              "id" => call["id"],
              "type" => "function",
              "function" => %{
                "name" => call["name"],
                "arguments" => call["arguments"]
              }
            }
          end)
      end
    )
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp metadata(config, round, opts) do
    usage = round.usage

    %{
      model: round.model || Keyword.get(opts, :model, config.default_model),
      context_limit: config.context_limit,
      input_tokens: usage["prompt_tokens"] || usage["input_tokens"] || 0,
      cached_input_tokens:
        get_in(usage, ["prompt_tokens_details", "cached_tokens"]) ||
          get_in(usage, ["input_tokens_details", "cached_tokens"]) || 0,
      output_tokens: usage["completion_tokens"] || usage["output_tokens"] || 0,
      ttft_ms: Map.get(round, :ttft_ms),
      duration_ms: Map.get(round, :duration_ms),
      effort: Keyword.get(opts, :effort, "medium"),
      service_tier: Keyword.get(opts, :service_tier, "default"),
      fast_mode: Keyword.get(opts, :fast_mode, false)
    }
  end

  defp emit_turn(provider, model, usage, timings) do
    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: usage["prompt_tokens"] || usage["input_tokens"] || 0,
        cache_read_tokens:
          get_in(usage, ["prompt_tokens_details", "cached_tokens"]) ||
            get_in(usage, ["input_tokens_details", "cached_tokens"]) || 0,
        cache_creation_tokens: 0,
        output_tokens: usage["completion_tokens"] || usage["output_tokens"] || 0
      }
      |> Map.merge(timings),
      %{provider: provider, model: model}
    )
  end

  defp tool do
    %{
      type: "function",
      function: %{
        name: "elixir_repl",
        description:
          "Evaluate Elixir code in the persistent agent REPL and return its result. " <>
            "Write the description argument first, then code, so progress renders immediately.",
        parameters: %{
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
          required: ["description", "code"],
          additionalProperties: false
        }
      }
    }
  end

  defp encode_transcript(items), do: Enum.flat_map(items, &encode_item/1)

  # A plain-prose assistant message directly followed by another assistant
  # message (prose committed by a max_tokens recovery, then the round that
  # continued it) folds into one: back-to-back assistant turns are rejected or
  # mis-scored by several Chat Completions backends. Only a bare
  # `role`/`content` text message is folded, so tool_calls, reasoning and any
  # provider-specific fields of the later message survive untouched.
  defp merge_assistant_runs(messages) do
    messages
    |> Enum.reduce([], fn
      %{"role" => "assistant"} = message,
      [%{"role" => "assistant", "content" => prose} = previous | rest] = acc
      when is_binary(prose) and map_size(previous) == 2 ->
        case message["content"] do
          text when is_binary(text) -> [Map.put(message, "content", prose <> text) | rest]
          nil -> [Map.put(message, "content", prose) | rest]
          _structured -> [message | acc]
        end

      message, acc ->
        [message | acc]
    end)
    |> Enum.reverse()
  end

  defp encode_item(%{"role" => role} = message)
       when role in ["system", "user", "assistant", "tool"],
       do: [message]

  defp encode_item(%{role: "tool", call_id: id, code: code} = tool) do
    name = tool[:tool] || "elixir_repl"
    description = tool[:description] || ""
    args = Jason.encode!(%{"description" => description, "code" => code})

    [
      %{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "id" => id,
            "type" => "function",
            "function" => %{"name" => name, "arguments" => args}
          }
        ]
      },
      %{"role" => "tool", "tool_call_id" => id, "content" => tool.output}
    ]
  end

  defp encode_item(%{role: "tool", call_id: id, output: output}),
    do: [%{"role" => "tool", "tool_call_id" => id, "content" => output}]

  defp encode_item(%{role: role, text: text}) when role in ["system", "user", "assistant"],
    do: [%{"role" => role, "content" => text}]

  defp encode_item(%{type: "message", role: role, content: content}) do
    text = Enum.map_join(content, "", &(&1[:text] || &1["text"] || ""))
    [%{"role" => role, "content" => text}]
  end

  defp encode_item(%{type: "function_call", call_id: id, name: name, arguments: arguments}) do
    [
      %{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "id" => id,
            "type" => "function",
            "function" => %{"name" => name, "arguments" => arguments}
          }
        ]
      }
    ]
  end

  defp encode_item(%{
         "type" => "function_call",
         "call_id" => id,
         "name" => name,
         "arguments" => arguments
       }) do
    [
      %{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "id" => id,
            "type" => "function",
            "function" => %{"name" => name, "arguments" => arguments}
          }
        ]
      }
    ]
  end

  defp encode_item(%{type: "function_call_output", call_id: id, output: output}),
    do: [%{"role" => "tool", "tool_call_id" => id, "content" => extract_tool_output(output)}]

  defp encode_item(%{"type" => "function_call_output", "call_id" => id, "output" => output}),
    do: [%{"role" => "tool", "tool_call_id" => id, "content" => extract_tool_output(output)}]

  defp encode_item(_item), do: []

  defp extract_tool_output(output) when is_binary(output), do: output

  defp extract_tool_output(output) when is_list(output) do
    output
    |> Enum.flat_map(fn
      %{type: type, text: text} when type in ["input_text", "text"] and is_binary(text) ->
        [text]

      %{"type" => type, "text" => text}
      when type in ["input_text", "text"] and is_binary(text) ->
        [text]

      _ ->
        []
    end)
    |> Enum.join("\n")
  end

  defp extract_tool_output(_output), do: ""

  defp tool_result(
         %{"id" => call_id, "name" => "elixir_repl", "arguments" => arguments},
         repl,
         on_tool,
         opts,
         verdict
       ) do
    case Jason.decode(arguments) do
      {:ok, %{"code" => code} = input} when is_binary(code) ->
        description = Brood.Server.ToolDescription.normalize(input["description"], code)

        stream = fn chunk ->
          on_tool.(%{event: "tool.output", tool: "elixir_repl", call_id: call_id, text: chunk})
        end

        event_context = %{tool: "elixir_repl", call_id: call_id, description: description}

        eval_options =
          [
            stats: true,
            on_event: on_tool,
            event_context: event_context,
            authorization_context: resolve_authorization_context(opts),
            on_authorized: fn ->
              on_tool.(Map.merge(event_context, %{event: "tool.started", code: code}))
            end
          ]
          |> pre_authorized(verdict)

        case safe_eval(repl, code, stream, eval_options) do
          {:ok, output} ->
            finish_repl_result(repl, on_tool, call_id, code, description, "success", output)

          {:error, reason} ->
            finish_repl_result(
              repl,
              on_tool,
              call_id,
              code,
              description,
              "failure",
              "REPL error: #{reason}"
            )
        end

      _ ->
        output = "REPL error: invalid elixir_repl arguments"
        feedback = emit_tool_failure(on_tool, call_id, "elixir_repl", output)
        tool_message(call_id, Brood.Server.ToolFeedback.append(output, feedback))
    end
  end

  defp tool_result(%{"id" => call_id, "name" => name}, _repl, on_tool, _opts, _verdict) do
    output = "Unknown tool: #{name}"
    feedback = emit_tool_failure(on_tool, call_id, name, output)
    tool_message(call_id, Brood.Server.ToolFeedback.append(output, feedback))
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
       authorization_context: resolve_authorization_context(opts)
     )}
  catch
    :exit, _reason -> :error
  end

  defp repl_source(%{"id" => call_id, "name" => "elixir_repl", "arguments" => arguments}) do
    case Jason.decode(arguments) do
      {:ok, %{"code" => code} = input} when is_binary(code) ->
        {:ok, call_id, code, Brood.Server.ToolDescription.normalize(input["description"], code)}

      _ ->
        :error
    end
  end

  defp repl_source(_call), do: :error

  defp denied_result(%{"id" => call_id} = call, kind, reason, on_tool) do
    {code, description} =
      case repl_source(call) do
        {:ok, _call_id, code, description} -> {code, description}
        :error -> {"", ""}
      end

    output = "REPL error: evaluation denied (#{kind}): #{reason}"

    feedback =
      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: call_id,
        code: code,
        description: description,
        status: "failure",
        output: output,
        files_changed: 0,
        lines_changed: 0,
        diff: []
      })

    tool_message(call_id, Brood.Server.ToolFeedback.append(output, feedback))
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

  defp worker_failure(%{"id" => call_id} = call, reason, on_tool) do
    output = "Tool worker failed: " <> inspect(reason)
    feedback = emit_tool_failure(on_tool, call_id, call["name"] || "unknown", output)
    tool_message(call_id, Brood.Server.ToolFeedback.append(output, feedback))
  end

  defp finish_repl_result(repl, on_tool, call_id, code, description, status, output) do
    stats = eval_stats(repl)
    attachments = AgentRepl.take_attachments(repl)
    output = with_see_captions(output, attachments)

    feedback =
      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: call_id,
        code: code,
        description: description,
        status: status,
        output: output,
        attachments: attachments,
        files_changed: stats.files_changed,
        lines_changed: stats.lines_changed,
        diff: stats.diff
      })

    tool_message(call_id, Brood.Server.ToolFeedback.append(output, feedback))
  end

  defp emit_tool_failure(on_tool, call_id, tool, output) do
    on_tool.(%{
      event: "tool.completed",
      tool: tool,
      call_id: call_id,
      code: "",
      status: "failure",
      output: output
    })
  end

  defp tool_message(call_id, output),
    do: %{"role" => "tool", "tool_call_id" => call_id, "content" => output}

  defp resolve_authorization_context(opts) do
    case Keyword.get(opts, :authorization_context) do
      context when is_function(context, 0) -> context.()
      context -> context
    end
  end

  defp eval_stats(repl) do
    Brood.Server.WorktreeLock.take_stats(AgentRepl.agent_id(repl)) ||
      %{files_changed: 0, lines_changed: 0, diff: []}
  end

  defp safe_eval(repl, code, on_output, options) do
    AgentRepl.eval(repl, code, on_output, options)
  catch
    :exit, {:timeout, _} ->
      {:error, "evaluation call timed out; the REPL may still be busy running it"}

    :exit, reason ->
      {:error, "evaluation crashed: #{inspect(reason)}"}
  end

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

  defp error_body(resp, raw_body) do
    body = Map.get(resp, :body)
    if body in [nil, ""], do: raw_body, else: body
  end

  defp format_error(body) when is_binary(body), do: String.slice(body, 0, 2_000)
  defp format_error(body), do: inspect(body, limit: 20)

  defp exception_message(reason) when is_exception(reason), do: Exception.message(reason)
  defp exception_message(%{message: message}) when is_binary(message), do: message
  defp exception_message(reason) when is_binary(reason), do: reason
  defp exception_message(reason), do: inspect(reason)
end
