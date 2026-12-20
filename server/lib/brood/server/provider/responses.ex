defmodule Brood.Server.Provider.Responses do
  @moduledoc """
  Shared engine for every Responses-API provider (OpenAI, OpenRouter, xAI).

  The adapters differ only in wire identity — endpoint, auth headers, extra
  payload fields, error-message prefix — which they pass in as a config map.
  Everything else lives here once: the SSE decode, retry/backoff, the system
  prompt sections, tool execution, and the `Provider.Loop` round spec.

  Config keys: `:name` (error prefix), `:provider_id` (context-limit lookup),
  `:endpoint`, `:default_model`, `:credential` (arity-0 resolver), optional
  `:refresh_credential` (credential → refresh result), `:headers` (credential → header list), `:cache_header` (optional HTTP header
  that pins the request to one cache-warm server, e.g. OpenRouter
  `x-session-id` or xAI `x-grok-conv-id`), `:payload_extras` (opts → map
  merged into the request JSON).
  """

  alias Brood.Server.{AgentRepl, Conversation, Prompt}
  alias Brood.Server.Provider.{Failure, HTTP, Loop, Router, Termination, Timing}

  @reasoning_effort "medium"
  @service_tier "default"
  @max_attempts 4

  def complete(config, messages, repl, on_delta, on_tool, on_inbox, opts) do
    opts =
      if silent_control_turn?(messages),
        do: Keyword.put(opts, :allow_empty_final?, true),
        else: opts

    with {:ok, credential} <- config.credential.() do
      {opts, on_inbox} = live_authorization_context(opts, on_inbox)

      spec = %{
        request: &request(config, &1, credential, on_delta, on_tool, opts),
        tool_calls: fn events ->
          if Keyword.get(opts, :tool_choice, :auto) == :none or
               max_tokens_termination?(config, events),
             do: [],
             else: events |> round_output() |> tool_calls()
        end,
        final_text: fn events ->
          case response_output(config, events) do
            {:ok, output} ->
              output_text(config, events, output, on_delta, true)

            # A round that decoded to no output at all can still carry a
            # native terminating signal; only a genuinely signal-free failure
            # keeps its legacy decode message.
            {:error, reason} ->
              {:error, native_termination(config, events) || reason}
          end
        end,
        round_text: fn events -> events |> round_output() |> streamed_text() end,
        final_items: &round_output/1,
        tool_round_items: fn events, results -> round_output(events) ++ results end,
        metadata: &response_metadata(config, &1, opts),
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

  @doc false
  def silent_control_turn?(messages) when is_list(messages) do
    case List.last(messages) do
      message when is_map(message) ->
        role = message[:role] || message["role"]
        text = message[:text] || message["text"]

        role == "user" and is_binary(text) and
          String.contains?(
            text,
            "[Hop limit reached: do not automatically forward or reply to this message.]"
          )

      _ ->
        false
    end
  end

  # The loop probes a round several times (tool calls, text, items); decoding
  # must be total. Failures surface once, in final_text's response_output call.
  defp round_output(events) do
    case response_output(nil, events) do
      {:ok, output} -> output
      {:error, _reason} -> []
    end
  end

  defp streamed_text(output) do
    for %{"type" => "message", "content" => content} <- output,
        %{"type" => "output_text", "text" => text} <- content,
        into: "",
        do: text
  end

  # Fast Mode follows the provider contract: the priority tier is requested
  # only for models known to advertise it; every other request remains on its
  # explicit standard tier. Clients persist intent (`fast_mode`), not provider
  # wire details.
  def service_tier(opts, default_model) do
    if Keyword.get(opts, :fast_mode, false) and
         fast_mode_supported?(Keyword.get(opts, :model, default_model)) do
      "priority"
    else
      Keyword.get(opts, :service_tier, @service_tier)
    end
  end

  def openai_payload(opts, default_model) do
    %{
      service_tier: service_tier(opts, default_model),
      text: %{verbosity: Keyword.get(opts, :verbosity, "low")}
    }
  end

  defp fast_mode_supported?(model) when is_binary(model),
    do: Brood.Server.Provider.Curated.fast_mode_model?(model)

  defp fast_mode_supported?(_model), do: false

  defp request(
         config,
         input,
         credential,
         on_delta,
         on_tool,
         opts,
         attempt \\ 1,
         credential_refreshed? \\ false
       ) do
    key = {__MODULE__, make_ref()}
    Process.put(key, {"", [], ""})
    Process.put({key, :timing}, %{t_start: Timing.now(), t_first: nil})

    tools =
      Keyword.get(opts, :tools, [
        %{
          type: "function",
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
          },
          strict: true
        }
      ])

    response =
      [
        url: config.endpoint,
        json:
          %{
            model: Keyword.get(opts, :model, config.default_model),
            reasoning: %{
              effort: Keyword.get(opts, :effort, @reasoning_effort),
              summary: "auto"
            },
            instructions:
              Keyword.get_lazy(opts, :instructions, fn ->
                Prompt.compose(opts)
              end),
            input: input,
            tools: tools,
            parallel_tool_calls: false,
            store: false,
            include: ["reasoning.encrypted_content"],
            stream: true
          }
          # `tools: []` is the control-call / classifier shape. xAI (and
          # Anthropic) reject a tool_choice with no tools to choose from, so
          # the field only travels with a non-empty tool list.
          |> then(fn body ->
            cond do
              tools == [] ->
                body

              Keyword.get(opts, :tool_choice, :auto) == :none ->
                Map.put(body, :tool_choice, "none")

              true ->
                Map.put(body, :tool_choice, "auto")
            end
          end)
          |> Map.merge(config.payload_extras.(opts))
          |> put_cache_key(opts)
          |> drop_payload_keys(config)
          |> enforce_request_byte_budget(config, opts),
        headers: pin_cache_headers(config.headers.(credential), config, opts),
        receive_timeout:
          Keyword.get(opts, :receive_timeout, Map.get(config, :receive_timeout, 180_000)),
        into: fn {:data, chunk}, {request, response} ->
          decode_sse_chunk(key, chunk, response, on_delta, on_tool)
          {:cont, {request, response}}
        end
      ]
      |> maybe_put_pool_tag(opts)
      |> then(&transport(&1, opts))

    {_remainder, reversed_events, raw_body} = Process.delete(key) || {"", [], ""}
    Process.delete({key, :call_ids})
    timing_state = Process.delete({key, :timing}) || %{t_start: nil, t_first: nil}
    events = Enum.reverse(reversed_events)

    case response do
      {:ok, %{status: status}} when status in 200..299 ->
        timings = Timing.measure(timing_state[:t_start], timing_state[:t_first], Timing.now())
        Process.put({__MODULE__, :turn_timing, config.provider_id}, timings)
        emit_turn(config, events, opts, timings)
        accept_stream(config, events, on_delta, on_tool)

      {:ok, %{status: 401}}
      when not credential_refreshed? and is_map_key(config, :refresh_credential) ->
        with :ok <- config.refresh_credential.(credential),
             {:ok, refreshed_credential} <- config.credential.() do
          request(config, input, refreshed_credential, on_delta, on_tool, opts, attempt, true)
        else
          {:error, reason} -> {:error, Failure.credential(config.provider_id, reason)}
        end

      {:ok, %{status: status} = resp} when status == 429 or status >= 500 ->
        if attempt < @max_attempts do
          delay_ms = HTTP.backoff_delay_ms(HTTP.retry_after_ms(resp), attempt)

          HTTP.notify_retry(
            on_tool,
            config.name,
            attempt,
            @max_attempts,
            "HTTP #{status}",
            delay_ms
          )

          Process.sleep(delay_ms)

          request(
            config,
            input,
            credential,
            on_delta,
            on_tool,
            opts,
            attempt + 1,
            credential_refreshed?
          )
        else
          {:error,
           "#{config.name} returned HTTP #{status} after #{attempt} attempts: #{format_error(resp.body)}"}
        end

      {:ok, %{status: status, body: body}} ->
        {:error,
         Failure.http(
           config.provider_id,
           config.name,
           status,
           format_error(error_body(body, raw_body))
         )}

      {:error, reason} ->
        streamed? = events != [] or timing_state[:t_first] != nil

        if attempt < @max_attempts and
             HTTP.retryable?(reason,
               retry_timeout: Map.get(config, :retry_timeout, true),
               streamed?: streamed?
             ) do
          delay_ms = HTTP.backoff_delay_ms(nil, attempt)

          HTTP.notify_retry(
            on_tool,
            config.name,
            attempt,
            @max_attempts,
            HTTP.retry_reason(reason),
            delay_ms
          )

          Process.sleep(delay_ms)

          request(
            config,
            input,
            credential,
            on_delta,
            on_tool,
            opts,
            attempt + 1,
            credential_refreshed?
          )
        else
          {:error,
           "#{config.name} request failed after #{attempt} attempts: #{Exception.message(reason)}"}
        end
    end
  end

  defp maybe_put_pool_tag(request, opts) do
    case Keyword.get(opts, :pool_tag) do
      nil -> request
      tag -> Keyword.put(request, :finch, pool_tag: tag)
    end
  end

  # Tests may provide a transport function; production always uses Req.
  defp transport(request, opts) do
    case Keyword.get(opts, :request) do
      fun when is_function(fun, 1) -> fun.(request)
      _ -> Req.post(request)
    end
  end

  # UI streaming is attempt-scoped: retries must not expose partial text,
  # reasoning, or tool-argument cards from a failed HTTP attempt. The clauses
  # are a superset across providers — event types a provider never sends
  # simply never fire.
  defp accept_stream(config, events, _on_delta, _on_tool) do
    case terminal_stream_error(config, events) do
      nil ->
        {:ok, events}

      error ->
        error
    end
  end

  # A stream can deliver HTTP 200 and still end in failure via lifecycle events.
  defp terminal_stream_error(config, events) do
    Enum.find_value(events, fn
      %{"type" => "response.failed", "response" => response} ->
        message = get_in(response, ["error", "message"]) || "unknown error"
        {:error, "#{config.name} run failed: #{message}"}

      %{"type" => "response.incomplete", "response" => response} ->
        case get_in(response, ["incomplete_details", "reason"]) do
          # Let max_output_tokens flow through to Loop's guided recovery (and
          # preserve refusal precedence + partial-prose settling in output_text).
          "max_output_tokens" ->
            nil

          reason ->
            {:error, "#{config.name} ended incomplete: #{reason || "unknown reason"}"}
        end

      %{"type" => "error"} = event ->
        {:error, "#{config.name} stream error: #{event["message"] || inspect(event, limit: 10)}"}

      _ ->
        nil
    end)
  end

  defp put_cache_key(json, opts) do
    case cache_pin(opts) do
      nil -> json
      pin -> Map.put(json, :prompt_cache_key, pin)
    end
  end

  @default_max_request_bytes 16 * 1024 * 1024
  @budget_omitted_image_part %{
    type: "input_text",
    text: "[image omitted to fit provider request size limit — call Brood.see/1 to re-inspect]"
  }

  defp enforce_request_byte_budget(%{input: input} = body, config, opts) when is_list(input) do
    max_bytes =
      Keyword.get(
        opts,
        :max_request_bytes,
        Map.get(config, :max_request_bytes, @default_max_request_bytes)
      )

    if is_integer(max_bytes) and max_bytes > 0 and byte_size(Jason.encode!(body)) > max_bytes do
      trim_oldest_images_to_budget(body, max_bytes)
    else
      body
    end
  end

  defp enforce_request_byte_budget(body, _config, _opts), do: body

  defp trim_oldest_images_to_budget(%{input: input} = body, max_bytes) do
    case drop_first_input_image(input) do
      {:dropped, next_input} ->
        next_body = %{body | input: next_input}

        if byte_size(Jason.encode!(next_body)) > max_bytes do
          trim_oldest_images_to_budget(next_body, max_bytes)
        else
          next_body
        end

      :none ->
        body
    end
  end

  defp drop_first_input_image([]), do: :none

  defp drop_first_input_image([item | rest]) do
    case drop_first_image_in_item(item) do
      {:dropped, updated} ->
        {:dropped, [updated | rest]}

      :none ->
        case drop_first_input_image(rest) do
          {:dropped, next_rest} -> {:dropped, [item | next_rest]}
          :none -> :none
        end
    end
  end

  defp drop_first_image_in_item(%{content: parts} = item) when is_list(parts) do
    case replace_first_image_part(parts) do
      {:dropped, next_parts} -> {:dropped, %{item | content: next_parts}}
      :none -> :none
    end
  end

  defp drop_first_image_in_item(%{"content" => parts} = item) when is_list(parts) do
    case replace_first_image_part(parts) do
      {:dropped, next_parts} -> {:dropped, %{item | "content" => next_parts}}
      :none -> :none
    end
  end

  defp drop_first_image_in_item(%{"output" => parts} = item) when is_list(parts) do
    case replace_first_image_part(parts) do
      {:dropped, next_parts} -> {:dropped, %{item | "output" => next_parts}}
      :none -> :none
    end
  end

  defp drop_first_image_in_item(%{output: parts} = item) when is_list(parts) do
    case replace_first_image_part(parts) do
      {:dropped, next_parts} -> {:dropped, %{item | output: next_parts}}
      :none -> :none
    end
  end

  defp drop_first_image_in_item(_item), do: :none

  defp replace_first_image_part([]), do: :none

  defp replace_first_image_part([%{type: "input_image"} | rest]),
    do: {:dropped, [@budget_omitted_image_part | rest]}

  defp replace_first_image_part([%{"type" => "input_image"} | rest]),
    do: {:dropped, [@budget_omitted_image_part | rest]}

  defp replace_first_image_part([part | rest]) do
    case replace_first_image_part(rest) do
      {:dropped, next_rest} -> {:dropped, [part | next_rest]}
      :none -> :none
    end
  end

  defp drop_payload_keys(json, %{payload_drop: keys}) when is_list(keys) do
    Enum.reduce(keys, json, fn key, acc ->
      acc |> Map.delete(key) |> Map.delete(to_string(key))
    end)
  end

  defp drop_payload_keys(json, _config), do: json

  # OpenRouter activates sticky routing immediately when `x-session-id` is
  # set; xAI's Chat Completions path uses `x-grok-conv-id` the same way.
  # The Responses body already carries `prompt_cache_key`, and the header
  # reuses that pin so both fields name the same conversation.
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

  # Req's streaming sink does not retain a non-2xx body in resp.body. Keep a
  # bounded copy so a 400 reports the provider diagnostic instead of a useless
  # empty suffix, while still decoding successful SSE frames incrementally.
  @max_error_body_bytes 16_384

  defp decode_sse_chunk(key, chunk, response, on_delta, on_tool) do
    {remainder, reversed_events, raw_body} = Process.get(key, {"", [], ""})
    raw_body = String.slice(raw_body <> chunk, 0, @max_error_body_bytes)
    frames = String.split(remainder <> chunk, "\n\n")
    {complete, [tail]} = Enum.split(frames, -1)
    decoded = Enum.flat_map(complete, &sse_events/1)

    # Req has received status and headers before invoking :into for body data.
    # Emit 2xx streams immediately; keep error bodies silent so retries cannot
    # leak a discarded attempt into the terminal.
    if successful_stream?(response) do
      Enum.each(decoded, &emit_stream_event(key, &1, on_delta, on_tool))
    end

    # Prepending in reverse keeps long streams O(n), not O(n²).
    Process.put(key, {tail, Enum.reverse(decoded, reversed_events), raw_body})
  end

  defp successful_stream?(%{status: status}), do: status in 200..299
  defp successful_stream?(_response), do: true

  # The Responses stream keys argument deltas by output-item id ("fc_..."),
  # while every tool lifecycle event downstream is keyed by the function
  # call_id ("call_..."). Remember the mapping announced by
  # response.output_item.added so the streaming card is the same card that
  # later starts and completes, instead of a second orphaned row.
  defp remember_call_id(key, %{
         "type" => "response.output_item.added",
         "item" => %{"type" => "function_call", "id" => item_id, "call_id" => call_id}
       })
       when is_binary(item_id) and is_binary(call_id) do
    map_key = {key, :call_ids}
    Process.put(map_key, Map.put(Process.get(map_key, %{}), item_id, call_id))
  end

  defp remember_call_id(_key, _event), do: :ok

  defp resolve_call_id(key, item_id) when is_binary(item_id) do
    Map.get(Process.get({key, :call_ids}, %{}), item_id, item_id)
  end

  defp resolve_call_id(_key, _item_id), do: "streaming"

  defp emit_stream_event(key, event, on_delta, on_tool) do
    remember_call_id(key, event)

    if event["type"] == "response.output_text.delta" and is_binary(event["delta"]) do
      timing = Process.get({key, :timing}, %{t_start: nil, t_first: nil})

      if is_nil(timing[:t_first]) do
        Process.put({key, :timing}, Map.put(timing, :t_first, Timing.now()))
      end
    end

    if event["type"] == "response.output_text.delta" and is_binary(event["delta"]),
      do: on_delta.(event["delta"])

    if event["type"] == "response.function_call_arguments.delta" and
         is_binary(event["delta"]) do
      on_tool.(%{
        event: "tool.call.delta",
        tool: "elixir_repl",
        call_id: resolve_call_id(key, event["item_id"]),
        code: event["delta"]
      })
    end

    if event["type"] == "response.reasoning_summary_part.added",
      do: on_tool.(%{event: "reasoning.part"})

    if event["type"] == "response.reasoning_summary_text.delta" and
         is_binary(event["delta"]),
       do: on_tool.(%{event: "reasoning.delta", text: event["delta"]})

    if event["type"] == "response.output_item.added" and
         get_in(event, ["item", "type"]) == "reasoning",
       do: on_tool.(%{event: "reasoning.part"})

    if event["type"] == "response.reasoning_text.delta" and is_binary(event["delta"]),
      do: on_tool.(%{event: "reasoning.delta", text: event["delta"]})

    if event["type"] == "response.reasoning.delta" and is_binary(event["delta"]),
      do: on_tool.(%{event: "reasoning.delta", text: event["delta"]})
  end

  defp error_body(body, raw_body) when body in [nil, ""], do: raw_body
  defp error_body(body, _raw_body), do: body

  defp format_error(body) when is_binary(body), do: String.slice(body, 0, 500)
  defp format_error(body), do: inspect(body, limit: 20)

  defp encode_transcript(items), do: Enum.flat_map(items, &encode_item/1)

  defp encode_item(%{role: "tool", call_id: id, code: code} = tool) do
    description = tool[:description] || ""
    name = tool[:tool] || "elixir_repl"
    attachments = tool[:attachments] || []

    args =
      Jason.encode!(
        Jason.OrderedObject.new(
          description: description,
          code: code
        )
      )

    [
      %{
        "type" => "function_call",
        "call_id" => id,
        "name" => name,
        "arguments" => args
      },
      %{
        "type" => "function_call_output",
        "call_id" => id,
        "output" => function_output(tool.output, attachments)
      }
    ]
  end

  defp encode_item(%{type: "message", attachments: attachments} = item)
       when is_list(attachments) and attachments != [] do
    [
      item
      |> Map.delete(:attachments)
      |> Map.update!(:content, &(&1 ++ image_parts(attachments)))
    ]
  end

  defp encode_item(%{type: _type} = item), do: [item]
  defp encode_item(%{"type" => _type} = item), do: [item]

  defp encode_item(%{role: role, text: text} = message) do
    content_type = if role == "assistant", do: "output_text", else: "input_text"
    parts = if role == "assistant", do: [], else: image_parts_of(message)

    [
      %{
        type: "message",
        role: role,
        content: [%{type: content_type, text: text}] ++ parts
      }
    ]
  end

  defp encode_item(_), do: []

  defp image_parts_of(message),
    do: message |> Brood.Server.Attachments.from_message() |> image_parts()

  # Hydrate attachment bytes at request-build time. Missing files are skipped
  # (logged by Attachments) so a pruned attachments dir degrades to text-only.
  defp image_parts(attachments) do
    Enum.flat_map(attachments, fn attachment ->
      case Brood.Server.Attachments.data_url(attachment) do
        {:ok, url} -> [%{type: "input_image", image_url: url}]
        :error -> []
      end
    end)
  end

  # Responses-family usage counts cached tokens INSIDE input_tokens, while
  # Anthropic reports them beside it. Subtracting here makes
  # input + cache_read + cache_creation mean "billed input" for every
  # provider, so one cache-hit-rate figure compares across them.
  defp emit_turn(config, events, opts, timings) do
    usage = completed_response(events)["usage"] || %{}
    cached = cached_input_tokens(usage)
    input = usage["input_tokens"] || 0

    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: max(input - cached, 0),
        cache_read_tokens: cached,
        cache_creation_tokens: 0,
        output_tokens: usage["output_tokens"] || 0
      }
      |> Map.merge(timings),
      %{
        provider: config.provider_id,
        model:
          completed_response(events)["model"] ||
            Keyword.get(opts, :model, config.default_model)
      }
    )
  end

  defp turn_timing(config) do
    Process.get({__MODULE__, :turn_timing, config.provider_id}, %{ttft_ms: nil, duration_ms: nil})
  end

  defp completed_response(events) do
    Enum.find_value(events, fn
      %{"type" => "response.completed", "response" => response} when is_map(response) -> response
      _ -> nil
    end) ||
      Enum.find_value(events, fn
        %{"type" => "response.incomplete", "response" => response} when is_map(response) ->
          response

        _ ->
          nil
      end) || %{}
  end

  defp response_metadata(config, events, opts) do
    response = completed_response(events)

    usage = response["usage"] || %{}

    model = response["model"] || Keyword.get(opts, :model, config.default_model)

    %{
      model: model,
      context_limit: Router.context_limit(config.provider_id, model),
      input_tokens:
        usage["input_tokens"] || usage["prompt_tokens"] || usage["total_input_tokens"] || 0,
      cached_input_tokens: cached_input_tokens(usage),
      output_tokens:
        usage["output_tokens"] || usage["completion_tokens"] || usage["total_output_tokens"] || 0,
      effort: get_in(response, ["reasoning", "effort"]) || @reasoning_effort,
      service_tier: response["service_tier"] || @service_tier,
      fast_mode: Keyword.get(opts, :fast_mode, false),
      ttft_ms: turn_timing(config).ttft_ms,
      duration_ms: turn_timing(config).duration_ms
    }
  end

  # Cached prompt tokens are reported per provider under slightly different
  # envelopes, all observed live against each vendor's /v1/responses endpoint:
  #
  #   * OpenAI and xAI: usage.input_tokens_details.cached_tokens
  #     (xAI observed 2026-08-10: %{"input_tokens" => 6687,
  #      "input_tokens_details" => %{"cached_tokens" => 128}}).
  #   * OpenRouter: same Responses shape (observed 2026-08-10 on
  #     deepseek/deepseek-v4-flash-0731: input_tokens_details.cached_tokens
  #     = 6596 on the second identical request). OpenRouter's chat-completions
  #     accounting names the same counter prompt_tokens_details.cached_tokens
  #     (docs: openrouter.ai/docs/use-cases/usage-accounting), so accept that
  #     spelling too rather than silently reporting zero if the Responses
  #     translation layer ever emits it.
  #
  # Missing details mean "no cache read reported", which is 0 — never nil, so
  # the metadata contract stays numeric for the client's hit-rate display.
  defp cached_input_tokens(usage) when is_map(usage) do
    [
      get_in(usage, ["input_tokens_details", "cached_tokens"]),
      get_in(usage, ["prompt_tokens_details", "cached_tokens"]),
      usage["cached_tokens"]
    ]
    |> Enum.find(&is_integer/1)
    |> Kernel.||(0)
  end

  defp cached_input_tokens(_usage), do: 0

  defp response_output(_config, %{"output" => output}) when is_list(output), do: {:ok, output}

  defp response_output(config, events) when is_list(events) do
    case Enum.find_value(events, fn
           %{"type" => "response.completed", "response" => %{"output" => output}}
           when is_list(output) and output != [] ->
             {:ok, output}

           _ ->
             nil
         end) do
      nil ->
        case Enum.find_value(events, fn
               %{"type" => "response.incomplete", "response" => %{"output" => output}}
               when is_list(output) and output != [] ->
                 {:ok, output}

               _ ->
                 nil
             end) do
          nil -> output_from_items_or_deltas(config, events)
          result -> result
        end

      result ->
        result
    end
  end

  defp response_output(config, body) when is_binary(body),
    do: response_output(config, sse_events(body))

  defp response_output(config, _),
    do: {:error, "#{name_of(config)} returned an unexpected response"}

  defp output_from_items_or_deltas(config, events) do
    items =
      for %{"type" => "response.output_item.done", "item" => item} <- events,
          is_map(item),
          do: item

    if items == [], do: output_from_deltas(config, events), else: {:ok, items}
  end

  defp output_from_deltas(config, events) do
    text =
      for %{"type" => "response.output_text.delta", "delta" => delta} <- events,
          is_binary(delta),
          into: "",
          do: delta

    if text == "" do
      types = Enum.map(events, &Map.get(&1, "type"))
      {:error, "#{name_of(config)} ended without text output: #{inspect(types)}"}
    else
      {:ok, [%{"type" => "message", "content" => [%{"type" => "output_text", "text" => text}]}]}
    end
  end

  # round_output/1 probes with a nil config; only error paths need the name.
  defp name_of(%{name: name}), do: name
  defp name_of(_config), do: "Provider"

  defp sse_events(body) do
    body
    |> String.split("\n\n")
    |> Enum.flat_map(fn event ->
      event
      |> String.split("\n")
      |> Enum.find_value(fn
        "data: " <> json ->
          case Jason.decode(json) do
            {:ok, decoded} -> decoded
            _ -> nil
          end

        _ ->
          nil
      end)
      |> List.wrap()
    end)
  end

  defp tool_calls(output), do: Enum.filter(output, &(&1["type"] == "function_call"))

  defp tool_result(
         %{"name" => "elixir_repl", "call_id" => call_id, "arguments" => arguments},
         repl,
         on_tool,
         opts,
         verdict
       ) do
    case Jason.decode(arguments) do
      {:ok, %{"code" => code} = input} ->
        description = Brood.Server.ToolDescription.normalize(input["description"], code)

        stream = fn chunk ->
          on_tool.(%{event: "tool.output", tool: "elixir_repl", call_id: call_id, text: chunk})
        end

        event_context = %{
          tool: "elixir_repl",
          call_id: call_id,
          description: description
        }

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

        output =
          Brood.Server.ToolFeedback.complete(output, on_tool, %{
            event: "tool.completed",
            tool: "elixir_repl",
            call_id: call_id,
            code: "",
            status: "failure"
          })

        %{type: "function_call_output", call_id: call_id, output: output}
    end
  end

  defp tool_result(%{"call_id" => call_id}, _repl, on_tool, _opts, _verdict) do
    output = "Unknown tool"

    output =
      Brood.Server.ToolFeedback.complete(output, on_tool, %{
        event: "tool.completed",
        tool: "unknown",
        call_id: call_id,
        code: "",
        status: "failure"
      })

    %{type: "function_call_output", call_id: call_id, output: output}
  end

  # Parallel permission review for one tool round: every elixir_repl call in
  # the round is inspected concurrently and its verdict is known before any
  # eval starts, so a slow verdict on one call no longer delays its siblings.
  # Approved calls carry their verdict into the eval (no second round trip);
  # denied calls short-circuit in the loop and never reach the REPL.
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

  # A REPL that died between the round arriving and its review starting must
  # not abort the round: with no verdicts the loop executes as it always did,
  # and the eval path turns the dead session into that call's tool error.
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

  defp denied_result(%{"call_id" => call_id} = call, kind, reason, on_tool) do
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

    %{
      type: "function_call_output",
      call_id: call_id,
      output: Brood.Server.ToolFeedback.append(output, feedback)
    }
  end

  defp repl_source(%{"name" => "elixir_repl", "call_id" => call_id, "arguments" => arguments}) do
    case Jason.decode(arguments) do
      {:ok, %{"code" => code} = input} when is_binary(code) ->
        {:ok, call_id, code, Brood.Server.ToolDescription.normalize(input["description"], code)}

      _ ->
        :error
    end
  end

  defp repl_source(_call), do: :error

  # An approved pre-classification is a promise the eval may trust instead of
  # classifying again; the REPL still re-checks its cheap local gates.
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

  defp worker_failure(%{"call_id" => call_id} = call, reason, on_tool) do
    output = "Tool worker failed: " <> inspect(reason)

    output =
      Brood.Server.ToolFeedback.complete(output, on_tool, %{
        event: "tool.completed",
        tool: call["name"] || "unknown",
        call_id: call_id,
        code: "",
        status: "failure"
      })

    %{type: "function_call_output", call_id: call_id, output: output}
  end

  defp resolve_authorization_context(opts) do
    case Keyword.get(opts, :authorization_context) do
      context when is_function(context, 0) -> context.()
      context -> context
    end
  end

  # A timed-out or crashed eval must surface as a tool error the model can react
  # to; letting the exit propagate would kill the whole inference run.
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

    output = Brood.Server.ToolFeedback.append(output, feedback)

    %{
      type: "function_call_output",
      call_id: call_id,
      output: function_output(output, attachments)
    }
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

  # Responses accepts a string or a list of input_text / input_image parts.
  defp function_output(output, []), do: output

  defp function_output(output, attachments) do
    [%{type: "input_text", text: output}] ++ image_parts(attachments)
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

  defp output_text(config, round, output, on_delta, streamed?) do
    text = streamed_text(output)
    termination = native_termination(config, round, output)

    cond do
      # Recognize an explicit max_tokens cap before silently accepting truncated
      # prose; refusal precedence is preserved inside native_termination/3.
      match?(%Termination{kind: :max_tokens}, termination) ->
        if text != "" and not streamed?, do: on_delta.(text)
        {:error, termination}

      text == "" ->
        # No text is not one condition: a refusal, a content filter, a token cap
        # and a plain empty round all look identical here. Report the native
        # signal when the response carried one so the loop can tell a
        # deterministic stop from a transient one; the item-type list stays as
        # diagnostics for the genuinely signal-free case.
        types = inspect(Enum.map(output, &Map.get(&1, "type")))

        {:error, termination || Termination.normalize(config.name, nil, types)}

      true ->
        if not streamed?, do: on_delta.(text)
        {:ok, text}
    end
  end

  defp max_tokens_termination?(config, events) do
    match?(
      %Termination{kind: :max_tokens},
      native_termination(config, events, round_output(events))
    )
  end

  # The Responses API reports a tripped safeguard on an HTTP 200: an explicit
  # refusal content part (which carries prose), `incomplete_details.reason`
  # ("content_filter", "max_output_tokens"), or a terminal `status` with an
  # error object. Strongest signal wins; nil means the round really was empty.
  defp native_termination(config, round, output \\ []) do
    responses = candidate_responses(round)

    cond do
      prose = refusal_prose(round, output, responses) ->
        Termination.normalize(name_of(config), "refusal", prose)

      reason = response_value(responses, ["incomplete_details", "reason"]) ->
        Termination.normalize(name_of(config), reason, error_detail(responses))

      status = terminal_status(responses) ->
        Termination.normalize(name_of(config), status, error_detail(responses))

      true ->
        nil
    end
  end

  # Response envelopes reachable from a round: streamed lifecycle events each
  # carry one, and a non-streamed body is one itself.
  defp candidate_responses(round) when is_list(round) do
    for event <- round,
        is_map(event),
        response = event["response"],
        is_map(response),
        do: response
  end

  defp candidate_responses(round) when is_map(round), do: [round]
  defp candidate_responses(_round), do: []

  defp response_value(responses, path) do
    Enum.find_value(responses, fn response ->
      case get_in(response, path) do
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end
    end)
  end

  defp terminal_status(responses) do
    Enum.find_value(responses, fn response ->
      case response["status"] do
        status when status in ["failed", "cancelled"] -> status
        _ -> nil
      end
    end)
  end

  defp error_detail(responses) do
    message = response_value(responses, ["error", "message"])
    code = response_value(responses, ["error", "code"])

    case {code, message} do
      {nil, message} -> message
      {code, nil} -> code
      {code, message} -> "#{code}: #{message}"
    end
  end

  # A refusal arrives either as a content part inside an output item or, while
  # streaming, as its own response.refusal.done event.
  defp refusal_prose(round, output, responses) do
    items = output ++ Enum.flat_map(responses, &List.wrap(&1["output"]))
    parts = refusal_parts(items) ++ streamed_refusals(round)

    cond do
      # The same refusal is reported twice — as a content part and as a
      # streaming event — and only one of the two carries the model's prose,
      # so the wording wins over the bare marker whichever way round it came.
      prose = Enum.find(parts, &is_binary/1) -> prose
      parts == [] -> nil
      true -> "refused"
    end
  end

  defp refusal_parts(items) do
    for %{"content" => content} when is_list(content) <- items,
        %{"type" => "refusal"} = part <- content,
        do: refusal_text(part["refusal"])
  end

  defp streamed_refusals(round) when is_list(round) do
    for %{"type" => "response.refusal.done"} = event <- round,
        do: refusal_text(event["refusal"])
  end

  defp streamed_refusals(_round), do: []

  defp refusal_text(prose) when is_binary(prose) do
    case String.trim(prose) do
      "" -> :marker
      trimmed -> trimmed
    end
  end

  defp refusal_text(_prose), do: :marker
end
