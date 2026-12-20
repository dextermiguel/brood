defmodule Brood.Server.Provider.Gemini do
  @moduledoc """
  Shared native Gemini `streamGenerateContent?alt=sse` engine.

  Drives both Google AI Studio (`Brood.Server.Google`) and Google Vertex AI
  (`Brood.Server.Vertex`), owning SSE parsing, `thought` / `thoughtSignature`
  preservation across tool rounds, `usageMetadata` accounting, retry behavior,
  transcript encoding, and the shared `Brood.Server.Provider.Loop` integration.
  """

  alias Brood.Server.{AgentRepl, Conversation, Prompt}
  alias Brood.Server.Provider.{Failure, HTTP, Loop, Router, Termination, Timing}

  @max_attempts 4
  @skip_thought_signature "skip_thought_signature_validator"

  def complete(config, messages, repl, on_delta, on_tool, on_inbox, opts)
      when is_map(config) and is_list(messages) and (is_pid(repl) or is_nil(repl)) and
             is_function(on_delta, 1) and is_function(on_tool, 1) and
             is_function(on_inbox, 0) do
    with {:ok, credential} <- config.credential.() do
      spec = %{
        request: &request(config, &1, credential, on_delta, on_tool, opts),
        tool_calls: fn response ->
          termination =
            Termination.normalize(
              config.name,
              response[:stop_reason],
              response[:stop_detail]
            )

          if Keyword.get(opts, :tool_choice, :auto) == :none or termination.kind == :max_tokens do
            []
          else
            tool_calls(response)
          end
        end,
        final_text: fn response ->
          termination =
            Termination.normalize(
              config.name,
              response[:stop_reason],
              response[:stop_detail]
            )

          case {termination.kind, round_text(response)} do
            {:max_tokens, _} -> {:error, termination}
            {_, ""} -> {:error, termination}
            {_, text} -> {:ok, text}
          end
        end,
        round_text: &round_text/1,
        final_items: fn response -> [model_item(response.parts)] end,
        tool_round_items: fn response, results ->
          [model_item(response.parts), user_item(results)]
        end,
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

  defp request(config, input, credential, on_delta, on_tool, opts, attempt \\ 1) do
    key = {__MODULE__, make_ref()}

    Process.put(
      key,
      {"",
       %{
         parts: [],
         in_thought: false,
         usage: %{},
         stop_reason: nil,
         stop_detail: nil,
         raw_body: "",
         t_start: Timing.now(),
         t_first: nil
       }}
    )

    model = Keyword.get(opts, :model, config.default_model)

    max_tokens =
      case Keyword.get(opts, :max_tokens) do
        n when is_integer(n) and n > 0 -> n
        _ -> default_max_tokens(model)
      end

    effort = Keyword.get(opts, :effort, "medium")
    tools = Keyword.get(opts, :tools, [tool_declaration()])
    system = Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)

    generation_config =
      %{maxOutputTokens: max_tokens}
      |> maybe_put(:thinkingConfig, thinking_config(model, max_tokens, effort, tools))

    body =
      %{
        contents: merge_adjacent(input),
        generationConfig: generation_config
      }
      |> maybe_put_system(system)
      |> maybe_put_tools(tools, Keyword.get(opts, :tool_choice, :auto))

    url = config.endpoint.(model, credential, opts)
    headers = config.headers.(credential)

    request =
      [
        url: url,
        json: body,
        headers: headers,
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
      Process.delete(key) ||
        {"",
         %{
           parts: [],
           in_thought: false,
           usage: %{},
           stop_reason: nil,
           stop_detail: nil,
           raw_body: ""
         }}

    case response do
      {:ok, %{status: status}} when status in 200..299 ->
        timings = Timing.measure(state[:t_start], state[:t_first], Timing.now())
        emit_turn(config.provider_id, state.usage, model, timings)

        {:ok,
         %{
           parts: Enum.reverse(state.parts),
           usage: state.usage,
           stop_reason: state.stop_reason,
           stop_detail: state.stop_detail,
           ttft_ms: timings.ttft_ms,
           duration_ms: timings.duration_ms
         }}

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
          request(config, input, credential, on_delta, on_tool, opts, attempt + 1)
        else
          {:error,
           "#{config.name} returned HTTP #{status} after #{attempt} attempts: #{format_error(error_body(resp.body, state.raw_body))}"}
        end

      {:ok, %{status: status, body: body}} ->
        {:error,
         Failure.http(
           config.provider_id,
           config.name,
           status,
           format_error(error_body(body, state.raw_body))
         )}

      {:error, reason} ->
        streamed? = state.parts != [] or state[:t_first] != nil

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
          request(config, input, credential, on_delta, on_tool, opts, attempt + 1)
        else
          {:error,
           "#{config.name} request failed after #{attempt} attempts: #{exception_message(reason)}"}
        end
    end
  end

  defp maybe_put_pool_tag(request, opts) do
    case Keyword.get(opts, :pool_tag) do
      nil -> request
      tag -> Keyword.put(request, :finch, pool_tag: tag)
    end
  end

  defp maybe_put_system(body, system) when is_binary(system) and system != "",
    do: Map.put(body, :systemInstruction, %{parts: [%{text: system}]})

  defp maybe_put_system(body, _system), do: body

  defp maybe_put_tools(body, [], _tool_choice), do: body

  defp maybe_put_tools(body, tools, :none) when is_list(tools) do
    body
    |> Map.put(:tools, [%{functionDeclarations: tools}])
    |> Map.put(:toolConfig, %{functionCallingConfig: %{mode: "NONE"}})
  end

  defp maybe_put_tools(body, tools, _tool_choice) when is_list(tools) do
    Map.put(body, :tools, [%{functionDeclarations: tools}])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @default_max_tokens 16_384

  # Confirmed 64K-output Gemini text models (from Google AI Studio / Vertex
  # model metadata). Specialized TTS/image/transcribe variants and lower-ceiling
  # models (e.g. gemini-4-argon, gemini-4-carbon at 32K) are matched explicitly
  # rather than raising every model by major version alone.
  @gemini_64k_prefixes [
    "gemini-4-neon",
    "gemini-4-hydrogen",
    "gemini-2.5-pro",
    "gemini-2.5-flash",
    "gemini-3-flash",
    "gemini-3.1-pro",
    "gemini-3.1-flash-lite",
    "gemini-3.5-flash",
    "gemini-3.6-flash",
    "gemini-3.7-flash",
    "gemini-3.8-flash",
    "gemini-pro-latest",
    "gemini-flash-latest",
    "gemini-flash-lite-latest"
  ]

  # Audio/image/realtime variants share text-model prefixes but carry their own
  # (much lower) output ceilings; they keep the conservative default.
  @specialized_variants ["-tts", "-image", "-transcribe", "-live", "-native-audio"]

  @gemini_32k_prefixes [
    "gemini-4-argon",
    "gemini-4-carbon"
  ]

  defp default_max_tokens(model) when is_binary(model) do
    normalized =
      model
      |> String.downcase()
      |> String.replace_prefix("models/", "")

    cond do
      Enum.any?(@specialized_variants, &String.contains?(normalized, &1)) ->
        @default_max_tokens

      Enum.any?(@gemini_64k_prefixes, &model_matches?(normalized, &1)) ->
        65_536

      Enum.any?(@gemini_32k_prefixes, &model_matches?(normalized, &1)) ->
        32_768

      true ->
        @default_max_tokens
    end
  end

  defp default_max_tokens(_model), do: @default_max_tokens

  defp model_matches?(model, prefix),
    do: model == prefix or String.starts_with?(model, prefix <> "-")

  defp thinking_config(_model, _max_tokens, _effort, []), do: nil

  defp thinking_config(model, max_tokens, effort, _tools) when is_binary(model) do
    cond do
      String.contains?(model, "gemini-2.5") ->
        budget =
          case effort do
            "low" -> 1_024
            "high" -> 8_192
            "xhigh" -> 16_384
            "max" -> 16_384
            _ -> 4_096
          end

        %{includeThoughts: true, thinkingBudget: min(budget, max(max_tokens - 1, 1))}

      String.contains?(model, "gemini-3") or String.contains?(model, "gemini-4") ->
        level =
          case effort do
            "low" -> "LOW"
            "high" -> "HIGH"
            "xhigh" -> "HIGH"
            "max" -> "HIGH"
            _ -> "MEDIUM"
          end

        %{includeThoughts: true, thinkingLevel: level}

      true ->
        nil
    end
  end

  defp thinking_config(_, _, _, _), do: nil

  defp tool_declaration do
    %{
      name: "elixir_repl",
      description:
        "Evaluate Elixir code in the persistent agent REPL and return its result. " <>
          "Write the description argument first, then code, so progress renders immediately.",
      parameters: %{
        type: "OBJECT",
        properties: %{
          description: %{
            type: "STRING",
            description:
              "Short friendly present-progress phrase describing this call. " <>
                "Provide this argument before code."
          },
          code: %{type: "STRING", description: "Elixir source to evaluate."}
        },
        required: ["description", "code"]
      }
    }
  end

  defp decode_chunk(key, chunk, on_delta, on_tool) do
    {tail, state} = Process.get(key)
    state = Map.update!(state, :raw_body, &append_raw_body(&1, chunk))

    normalized = String.replace(tail <> chunk, "\r\n", "\n")
    frames = String.split(normalized, "\n\n")
    {done, [tail]} = Enum.split(frames, -1)

    state =
      Enum.reduce(done, state, fn frame, acc ->
        Enum.reduce(sse(frame), acc, fn event, acc ->
          consume(event, acc, on_delta, on_tool)
        end)
      end)

    Process.put(key, {tail, state})
  end

  defp sse(frame) do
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
  end

  defp consume(event, state, on_delta, on_tool) do
    state =
      case event["usageMetadata"] do
        usage when is_map(usage) -> %{state | usage: Map.merge(state.usage, usage)}
        _ -> state
      end

    state =
      case get_in(event, ["promptFeedback", "blockReason"]) do
        reason when is_binary(reason) and reason != "" ->
          %{
            state
            | stop_reason: reason,
              stop_detail: get_in(event, ["promptFeedback", "blockReasonMessage"])
          }

        _ ->
          state
      end

    case get_in(event, ["candidates", Access.at(0)]) do
      nil ->
        state

      candidate ->
        state =
          case candidate["finishReason"] do
            reason when is_binary(reason) and reason != "" ->
              %{
                state
                | stop_reason: reason,
                  stop_detail: candidate["finishMessage"] || state.stop_detail
              }

            _ ->
              state
          end

        parts = get_in(candidate, ["content", "parts"]) || []

        Enum.reduce(parts, state, fn part, acc ->
          consume_part(part, acc, on_delta, on_tool)
        end)
    end
  end

  defp consume_part(%{"thought" => true, "text" => text} = part, state, _on_delta, on_tool)
       when is_binary(text) do
    state =
      if state.in_thought do
        state
      else
        on_tool.(%{event: "reasoning.part"})
        %{state | in_thought: true}
      end

    if text != "" do
      on_tool.(%{event: "reasoning.delta", text: text})
    end

    state
    |> Timing.stamp_first()
    |> append_part(part)
  end

  defp consume_part(%{"text" => text} = part, state, on_delta, _on_tool) when is_binary(text) do
    if text != "" do
      on_delta.(text)
    end

    %{state | in_thought: false}
    |> Timing.stamp_first()
    |> append_part(part)
  end

  defp consume_part(
         %{"functionCall" => %{"name" => name} = call} = part,
         state,
         _on_delta,
         on_tool
       ) do
    call_id = call["id"] || "gemini_call_#{System.unique_integer([:positive])}"
    part = put_in(part, ["functionCall", "id"], call_id)

    args = call["args"] || %{}
    code = if is_map(args), do: args["code"] || "", else: ""

    if is_binary(code) and code != "" do
      on_tool.(%{
        event: "tool.call.delta",
        tool: name,
        call_id: call_id,
        code: Jason.encode!(args)
      })
    end

    %{state | in_thought: false}
    |> Timing.stamp_first()
    |> append_part(part)
  end

  defp consume_part(part, state, _on_delta, _on_tool) when is_map(part) do
    append_part(state, part)
  end

  defp consume_part(_part, state, _on_delta, _on_tool), do: state

  # Coalesce adjacent text or thought parts when neither carries an independent
  # thoughtSignature boundary, while preserving any thoughtSignature verbatim.
  defp append_part(%{parts: [prev | rest]} = state, part) do
    cond do
      is_binary(prev["text"]) and is_binary(part["text"]) and
        Map.get(prev, "thought", false) == Map.get(part, "thought", false) and
        not Map.has_key?(part, "thoughtSignature") and
          not Map.has_key?(prev, "thoughtSignature") ->
        merged = Map.update!(prev, "text", &(&1 <> part["text"]))
        %{state | parts: [merged | rest]}

      true ->
        %{state | parts: [part, prev | rest]}
    end
  end

  defp append_part(%{parts: []} = state, part), do: %{state | parts: [part]}

  defp round_text(response) do
    response.parts
    |> Enum.filter(fn part -> is_binary(part["text"]) and not Map.get(part, "thought", false) end)
    |> Enum.map_join("", & &1["text"])
  end

  defp tool_calls(response) do
    response.parts
    |> Enum.flat_map(fn
      %{"functionCall" => %{"name" => name} = call} = part ->
        [
          %{
            "id" => call["id"] || "gemini_call_#{System.unique_integer([:positive])}",
            "name" => name,
            "args" => call["args"] || %{}
          }
          |> maybe_put_signature(part["thoughtSignature"])
        ]

      _ ->
        []
    end)
  end

  defp model_item(parts), do: %{"role" => "model", "parts" => parts}

  defp user_item(results) do
    %{"role" => "user", "parts" => Enum.flat_map(results, &List.wrap/1)}
  end

  defp tool_result(
         %{"id" => id, "name" => "elixir_repl", "args" => %{"code" => code} = args} = call,
         repl,
         event,
         opts,
         verdict
       )
       when is_binary(code) do
    description = Brood.Server.ToolDescription.normalize(args["description"], code)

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
      event.(
        %{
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
        }
        |> maybe_put_event_signature(call["thoughtSignature"])
      )

    output = Brood.Server.ToolFeedback.append(output, feedback)

    response_part = %{
      "functionResponse" => %{
        "name" => "elixir_repl",
        "response" => %{"output" => output, "is_error" => status != "success"}
      }
    }

    [response_part | image_parts(attachments)]
  end

  defp tool_result(%{"id" => id, "name" => name} = call, _, event, _opts, _verdict) do
    output = "Unknown tool: #{name}"

    output =
      Brood.Server.ToolFeedback.complete(
        output,
        event,
        %{
          event: "tool.completed",
          tool: name,
          call_id: id,
          code: "",
          status: "failure"
        }
        |> maybe_put_event_signature(call["thoughtSignature"])
      )

    [
      %{
        "functionResponse" => %{
          "name" => name,
          "response" => %{"output" => output, "is_error" => true}
        }
      }
    ]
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

  defp repl_source(%{"id" => id, "name" => "elixir_repl", "args" => %{"code" => code} = args})
       when is_binary(code) do
    {:ok, id, code, Brood.Server.ToolDescription.normalize(args["description"], code)}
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
      on_tool.(
        %{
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
        }
        |> maybe_put_event_signature(call["thoughtSignature"])
      )

    [
      %{
        "functionResponse" => %{
          "name" => "elixir_repl",
          "response" => %{
            "output" => Brood.Server.ToolFeedback.append(output, feedback),
            "is_error" => true
          }
        }
      }
    ]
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
      Brood.Server.ToolFeedback.complete(
        output,
        event,
        %{
          event: "tool.completed",
          tool: name,
          call_id: id,
          code: "",
          status: "failure"
        }
        |> maybe_put_event_signature(call["thoughtSignature"])
      )

    [
      %{
        "functionResponse" => %{
          "name" => name,
          "response" => %{"output" => output, "is_error" => true}
        }
      }
    ]
  end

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

  # Transcript encoding: supports Brood canonical messages, native Gemini
  # %{"role" => ..., "parts" => ...} items, Anthropic-style content blocks,
  # and OpenAI Responses items so provider switches mid-session stay seamless.
  defp encode_transcript(items) do
    items
    |> Enum.flat_map(&encode_item/1)
    |> merge_adjacent()
  end

  defp encode_item(%{role: role, text: text} = message)
       when role in ["user", "assistant", "system"] do
    parts =
      if role == "assistant",
        do: [],
        else: message |> Brood.Server.Attachments.from_message() |> image_parts()

    [
      %{
        "role" => if(role == "assistant", do: "model", else: "user"),
        "parts" => [%{"text" => text}] ++ parts
      }
    ]
  end

  defp encode_item(%{"role" => role, "parts" => parts})
       when role in ["user", "model"] and is_list(parts) do
    [%{"role" => role, "parts" => ensure_thought_signatures(role, parts)}]
  end

  defp encode_item(%{"role" => role, "content" => content})
       when role in ["user", "assistant"] and is_list(content) do
    gemini_role = if role == "assistant", do: "model", else: "user"

    parts =
      Enum.flat_map(content, fn
        %{"type" => "text", "text" => text} ->
          [%{"text" => text}]

        %{"type" => "tool_use", "name" => name, "input" => input} = block ->
          [
            function_call_part(
              name,
              input || %{},
              block["thoughtSignature"] || block["thought_signature"]
            )
          ]

        %{"type" => "tool_result", "content" => result} ->
          [
            %{
              "functionResponse" => %{
                "name" => "elixir_repl",
                "response" => %{"output" => extract_text(result)}
              }
            }
          ]

        _ ->
          []
      end)

    if parts == [], do: [], else: [%{"role" => gemini_role, "parts" => parts}]
  end

  defp encode_item(%{role: "tool", code: code} = message) do
    tool_name = message[:tool] || "elixir_repl"
    description = message[:description] || ""
    attachments = Brood.Server.Attachments.from_message(message)
    signature = message[:thought_signature] || message["thought_signature"]

    [
      %{
        "role" => "model",
        "parts" => [
          function_call_part(
            tool_name,
            %{"description" => description, "code" => code},
            signature
          )
        ]
      },
      %{
        "role" => "user",
        "parts" =>
          [
            %{
              "functionResponse" => %{
                "name" => tool_name,
                "response" => %{"output" => message[:output] || ""}
              }
            }
          ] ++ image_parts(attachments)
      }
    ]
  end

  defp encode_item(%{role: "tool", output: output} = message) do
    tool_name = message[:tool] || "elixir_repl"
    attachments = Brood.Server.Attachments.from_message(message)

    [
      %{
        "role" => "user",
        "parts" =>
          [
            %{
              "functionResponse" => %{
                "name" => tool_name,
                "response" => %{"output" => output}
              }
            }
          ] ++ image_parts(attachments)
      }
    ]
  end

  defp encode_item(%{type: "message", role: role, content: content} = item) do
    parts =
      if role == "assistant",
        do: [],
        else: item |> Brood.Server.Attachments.from_message() |> image_parts()

    text_parts =
      Enum.map(content, fn c -> %{"text" => c[:text] || c["text"] || ""} end)

    [
      %{
        "role" => if(role == "assistant", do: "model", else: "user"),
        "parts" => text_parts ++ parts
      }
    ]
  end

  defp encode_item(%{type: "function_call", name: name, arguments: args} = item) do
    [
      %{
        "role" => "model",
        "parts" => [function_call_part(name, decode_input(args), item[:thought_signature])]
      }
    ]
  end

  defp encode_item(%{"type" => "function_call", "name" => name, "arguments" => args} = item) do
    [
      %{
        "role" => "model",
        "parts" => [
          function_call_part(
            name,
            decode_input(args),
            item["thoughtSignature"] || item["thought_signature"]
          )
        ]
      }
    ]
  end

  defp encode_item(%{type: "function_call_output", output: output}) do
    [%{"role" => "user", "parts" => encode_function_call_output(output)}]
  end

  defp encode_item(%{"type" => "function_call_output", "output" => output}) do
    [%{"role" => "user", "parts" => encode_function_call_output(output)}]
  end

  defp encode_item(_), do: []

  defp function_call_part(name, args, signature) do
    sig =
      case signature do
        s when is_binary(s) and s != "" -> s
        _ -> @skip_thought_signature
      end

    %{
      "functionCall" => %{"name" => name, "args" => args},
      "thoughtSignature" => sig
    }
  end

  # Gemini 3+ models require a thoughtSignature on the first functionCall part
  # of every model turn. Preserve native signatures verbatim (including parallel
  # calls where only the first carries a signature), and attach Google's
  # official skip sentinel when a historical/migrated model turn lacks one.
  defp ensure_thought_signatures("model", parts) do
    has_signature? =
      Enum.any?(parts, fn
        %{"functionCall" => _, "thoughtSignature" => sig}
        when is_binary(sig) and sig != "" ->
          true

        _ ->
          false
      end)

    if has_signature? do
      parts
    else
      {updated, _patched?} =
        Enum.map_reduce(parts, false, fn
          %{"functionCall" => _} = part, false ->
            {Map.put(part, "thoughtSignature", @skip_thought_signature), true}

          part, patched? ->
            {part, patched?}
        end)

      updated
    end
  end

  defp ensure_thought_signatures(_role, parts), do: parts

  defp maybe_put_signature(map, sig) when is_binary(sig) and sig != "",
    do: Map.put(map, "thoughtSignature", sig)

  defp maybe_put_signature(map, _sig), do: map

  defp maybe_put_event_signature(event, sig) when is_binary(sig) and sig != "",
    do: Map.put(event, :thought_signature, sig)

  defp maybe_put_event_signature(event, _sig), do: event

  defp extract_text(content) when is_binary(content), do: content

  defp extract_text(content) when is_list(content) do
    content
    |> Enum.filter(&is_map/1)
    |> Enum.map_join("\n", &(&1["text"] || ""))
  end

  defp extract_text(_), do: ""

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

  defp encode_function_call_output(output) when is_binary(output) do
    [
      %{
        "functionResponse" => %{
          "name" => "elixir_repl",
          "response" => %{"output" => output}
        }
      }
    ]
  end

  defp encode_function_call_output(output) when is_list(output) do
    {texts, images} =
      Enum.reduce(output, {[], []}, fn part, {texts, images} ->
        case part do
          %{type: type, text: text} when type in ["input_text", "text"] and is_binary(text) ->
            {[text | texts], images}

          %{"type" => type, "text" => text}
          when type in ["input_text", "text"] and is_binary(text) ->
            {[text | texts], images}

          %{type: "input_image", image_url: url} when is_binary(url) ->
            {texts, prepend_data_url_image(images, url)}

          %{"type" => "input_image", "image_url" => url} when is_binary(url) ->
            {texts, prepend_data_url_image(images, url)}

          _ ->
            {texts, images}
        end
      end)

    text = texts |> Enum.reverse() |> Enum.join("\n")

    [
      %{
        "functionResponse" => %{
          "name" => "elixir_repl",
          "response" => %{"output" => text}
        }
      }
      | Enum.reverse(images)
    ]
  end

  defp encode_function_call_output(output) do
    [
      %{
        "functionResponse" => %{
          "name" => "elixir_repl",
          "response" => %{"output" => extract_text(output)}
        }
      }
    ]
  end

  defp prepend_data_url_image(images, url) do
    case Brood.Server.Attachments.parse_data_url(url) do
      {:ok, media_type, data} ->
        [%{"inlineData" => %{"mimeType" => media_type, "data" => data}} | images]

      :error ->
        images
    end
  end

  defp image_parts(attachments) do
    Enum.flat_map(attachments, fn attachment ->
      case Brood.Server.Attachments.wire_encode(attachment) do
        {:ok, %{data: data, media_type: wire_type}} ->
          [%{"inlineData" => %{"mimeType" => wire_type, "data" => data}}]

        :error ->
          []
      end
    end)
  end

  defp decode_input(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, value} when is_map(value) -> value
      _ -> %{}
    end
  end

  defp decode_input(value) when is_map(value), do: value
  defp decode_input(_), do: %{}

  defp merge_adjacent(messages) do
    messages
    |> Enum.reduce([], fn message, acc ->
      case acc do
        [%{"role" => role, "parts" => parts} = previous | rest]
        when is_list(parts) ->
          case message do
            %{"role" => ^role, "parts" => next_parts} when is_list(next_parts) ->
              [Map.put(previous, "parts", parts ++ next_parts) | rest]

            _ ->
              [message | acc]
          end

        _ ->
          [message | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp emit_turn(provider_id, usage, model, timings) do
    cached = usage["cachedContentTokenCount"] || 0
    prompt = usage["promptTokenCount"] || 0
    candidates = usage["candidatesTokenCount"] || 0
    thoughts = usage["thoughtsTokenCount"] || 0

    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: max(prompt - cached, 0),
        cache_read_tokens: cached,
        output_tokens: candidates + thoughts
      }
      |> Map.merge(timings),
      %{provider: provider_id, model: model}
    )
  end

  defp metadata(config, response, opts) do
    model = Keyword.get(opts, :model, config.default_model)
    cached = response.usage["cachedContentTokenCount"] || 0
    prompt = response.usage["promptTokenCount"] || 0
    candidates = response.usage["candidatesTokenCount"] || 0
    thoughts = response.usage["thoughtsTokenCount"] || 0

    %{
      model: model,
      context_limit: Router.context_limit(config.provider_id, model),
      input_tokens: prompt,
      cached_input_tokens: cached,
      output_tokens: candidates + thoughts,
      ttft_ms: Map.get(response, :ttft_ms),
      duration_ms: Map.get(response, :duration_ms),
      effort: Keyword.get(opts, :effort, "medium"),
      service_tier: Keyword.get(opts, :service_tier, "default"),
      fast_mode: Keyword.get(opts, :fast_mode, false)
    }
  end

  defp append_raw_body(body, chunk), do: String.slice(body <> chunk, 0, 16_384)

  defp error_body(_body, streamed) when is_binary(streamed) and streamed != "", do: streamed
  defp error_body(body, _streamed), do: body

  defp format_error(body) when is_binary(body), do: String.slice(body, 0, 2_000)
  defp format_error(body), do: inspect(body, limit: 20)

  defp exception_message(%{message: message}) when is_binary(message), do: message
  defp exception_message(reason) when is_exception(reason), do: Exception.message(reason)
  defp exception_message(reason) when is_binary(reason), do: reason
  defp exception_message(reason), do: inspect(reason)
end
