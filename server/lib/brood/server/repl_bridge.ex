defmodule Brood.Server.ReplBridge do
  @moduledoc false

  alias Brood.Server.{AgentRepl, Conversation, ToolDescription, WorktreeLock}

  # While an eval is in flight the CLI is legitimately silent, so a bare
  # stream-idle timer cannot tell a long build from a wedged bridge. The bridge
  # therefore reports its own liveness to the process awaiting the CLI: one
  # beat when a tool call arrives, then a beat every @heartbeat_ms until the
  # eval returns. Evals are bounded by the REPL's own timeout, so a heartbeat
  # can never keep a run alive forever - but a bridge that never accepted a
  # connection, or an eval that never started, stays silent and is killed.
  @heartbeat_ms 30_000

  # Validated rather than read raw: a bad override (a test restoring an unset
  # key as nil, a stray config) used to reach Process.sleep/1 and kill the
  # beater silently, which stops the heartbeat and lets a healthy run time out.
  def heartbeat_ms do
    case Application.get_env(:brood_server, :repl_bridge_heartbeat_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @heartbeat_ms
    end
  end

  def start(repl, on_inbox \\ fn -> [] end, authorization_context \\ [], opts \\ [])
      when is_pid(repl) or is_nil(repl) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        # A tool call arrives as one JSON line; the default line buffer
        # truncates large evaluations into garbage chunks that each earn an
        # error response and permanently desync the client's ID correlation.
        buffer: 4_194_304,
        active: false,
        ip: {127, 0, 0, 1},
        reuseaddr: true
      ])

    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    activity =
      case Keyword.get(opts, :activity) do
        pid when is_pid(pid) -> {pid, make_ref()}
        _ -> nil
      end

    # The same event callback the CLI's own stream parser uses for
    # tool.started/tool.completed. Without this, an eval executed through the
    # bridge never emits permission.approval.started/completed: the client's
    # rejection glyph (⊗) depends on those events and previously never fired
    # for this provider.
    on_event = Keyword.get(opts, :on_event, fn _event -> :ok end)

    opts =
      case Keyword.get(opts, :max_calls) do
        limit when is_integer(limit) and limit > 0 ->
          Keyword.put(opts, :call_counter, {:atomics.new(1, signed: false), limit})

        _ ->
          opts
      end

    task =
      Task.async(fn ->
        accept(listener, repl, token, on_inbox, authorization_context, on_event, activity, opts)
      end)

    %{
      listener: listener,
      task: task,
      host: "127.0.0.1",
      port: port,
      token: token,
      activity: activity
    }
  end

  @doc "The message an awaiting process receives when this bridge is alive."
  def activity_message(%{activity: {_pid, ref}}), do: {:brood_bridge_activity, ref}
  def activity_message(_bridge), do: nil

  def stop(%{listener: listener, task: task}) do
    :gen_tcp.close(listener)
    Task.shutdown(task, :brutal_kill)
    :ok
  end

  defp accept(listener, repl, token, on_inbox, authorization_context, on_event, activity, opts) do
    # Block until the CLI connects or ReplBridge.stop closes the listener; a fixed
    # accept timeout killed runs whose model thought for a long stretch before
    # its first tool call. The run's idle guard is what bounds a CLI that never
    # connects at all.
    case :gen_tcp.accept(listener, :infinity) do
      {:ok, socket} ->
        serve(socket, repl, token, on_inbox, authorization_context, on_event, activity, opts)
        :gen_tcp.close(socket)
        # Re-arm. A one-shot accept left every reconnect (the CLI restarts its
        # MCP server process) queued in the kernel forever, with the tool call
        # sitting unread in our receive buffer and no error anywhere.
        accept(listener, repl, token, on_inbox, authorization_context, on_event, activity, opts)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit(reason)
    end
  end

  defp serve(socket, repl, token, on_inbox, authorization_context, on_event, activity, opts) do
    # Block until the next eval arrives or the CLI closes its socket; a fixed
    # recv timeout crashed the linked bridge task when the model spent long
    # stretches thinking or streaming between tool calls.
    case :gen_tcp.recv(socket, 0, :infinity) do
      {:ok, line} ->
        response =
          with_heartbeat(activity, fn ->
            handle(line, repl, token, on_inbox, authorization_context, on_event, opts)
          end)

        :ok = :gen_tcp.send(socket, Jason.encode!(response) <> "\n")
        serve(socket, repl, token, on_inbox, authorization_context, on_event, activity, opts)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit(reason)
    end
  end

  defp handle(line, repl, token, on_inbox, authorization_context, on_event, opts) do
    case Jason.decode(line) do
      {:ok, %{"id" => id, "token" => ^token, "code" => code} = request} when is_binary(code) ->
        handle_request(id, code, request, repl, on_inbox, authorization_context, on_event, opts)

      {:ok, %{"id" => id}} ->
        %{"id" => id, "status" => "failure", "output" => "invalid or unauthorized bridge request"}

      _ ->
        %{"id" => nil, "status" => "failure", "output" => "invalid bridge request"}
    end
  end

  # Executing one tool call is a transaction: whatever happens while handling it
  # — the eval, the optional attachment fetch, the inbox drain — the model gets a
  # result for this id and the run survives to keep going. The direct providers
  # get this boundary from Provider.Loop.guarded/3; the bridge is claude_code's
  # own tool loop, so it needs its own. Without it, an exit raised past safe_eval
  # (a busy REPL's peek_attachments timeout, say) propagated through serve/7 and,
  # because the bridge is a linked task, killed the whole run over an optional,
  # almost-always-empty read.
  defp handle_request(id, code, request, repl, on_inbox, authorization_context, on_event, opts) do
    raw_description = Map.get(request, "description")

    cond do
      not is_binary(raw_description) or String.trim(raw_description) == "" ->
        %{
          "id" => id,
          "status" => "failure",
          "output" =>
            "REPL error: missing required 'description' argument. Pass a short present-progress phrase in 'description' before 'code'."
        }

      call_limit_exceeded?(opts) ->
        {_, limit} = Keyword.fetch!(opts, :call_counter)

        %{
          "id" => id,
          "status" => "failure",
          "output" =>
            "REPL error: max_rounds (#{limit}) reached; do not call tools again, finish and reply now."
        }

      true ->
        do_handle_request(
          id,
          code,
          raw_description,
          repl,
          on_inbox,
          authorization_context,
          on_event,
          opts
        )
    end
  end

  defp call_limit_exceeded?(opts) do
    case Keyword.get(opts, :call_counter) do
      {counter, limit} -> :atomics.add_get(counter, 1, 1) > limit
      _ -> false
    end
  end

  defp do_handle_request(
         id,
         code,
         raw_description,
         repl,
         on_inbox,
         authorization_context,
         on_event,
         opts
       ) do
    emit_tools? = Keyword.get(opts, :emit_tools, false)
    call_id = "bridge-#{id}"
    description = ToolDescription.normalize(raw_description, code)

    event_context = %{
      tool: "elixir_repl",
      # The bridge's own per-connection sequence number, distinct from the
      # Anthropic tool_use id the CLI's stream parser keys its rows by.
      # The client falls back to matching the oldest unclaimed elixir_repl
      # row when this id has no exact match, so the mismatch is harmless.
      call_id: call_id,
      description: description
    }

    if emit_tools? do
      on_event.(%{
        event: "tool.started",
        tool: "elixir_repl",
        call_id: call_id,
        code: code,
        description: description
      })
    end

    try do
      case safe_eval(repl, code, authorization_context, on_event, event_context, opts) do
        {:ok, output} ->
          output = steer(output, on_inbox)

          complete_bridge_eval(
            id,
            output,
            "success",
            repl,
            code,
            description,
            call_id,
            on_event,
            emit_tools?
          )

        {:error, reason} ->
          output = steer("REPL error: #{reason}", on_inbox)

          complete_bridge_eval(
            id,
            output,
            "failure",
            repl,
            code,
            description,
            call_id,
            on_event,
            emit_tools?
          )
      end
    rescue
      exception ->
        output = "REPL error: " <> Exception.message(exception)

        complete_bridge_eval(
          id,
          output,
          "failure",
          repl,
          code,
          description,
          call_id,
          on_event,
          emit_tools?
        )
    catch
      :exit, {:timeout, _} ->
        output = "REPL error: tool call timed out; the REPL may still be busy running it"

        complete_bridge_eval(
          id,
          output,
          "failure",
          repl,
          code,
          description,
          call_id,
          on_event,
          emit_tools?
        )

      kind, reason ->
        output = "REPL error: " <> Exception.format(kind, reason, __STACKTRACE__)

        complete_bridge_eval(
          id,
          output,
          "failure",
          repl,
          code,
          description,
          call_id,
          on_event,
          emit_tools?
        )
    end
  end

  defp complete_bridge_eval(
         id,
         output,
         status,
         repl,
         code,
         description,
         call_id,
         on_event,
         emit_tools?
       ) do
    stats = eval_stats(repl, emit_tools?)
    attachments = eval_attachments(repl, emit_tools?)

    if emit_tools? do
      on_event.(%{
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
    end

    dumped =
      if emit_tools? do
        dump_attachments_list(attachments)
      else
        dump_attachments(repl)
      end

    %{
      "id" => id,
      "status" => status,
      "output" => output,
      "attachments" => dumped
    }
  end

  defp eval_stats(repl, true) when is_pid(repl) do
    case AgentRepl.agent_id(repl) do
      agent_id when is_binary(agent_id) ->
        WorktreeLock.take_stats(agent_id) || %{files_changed: 0, lines_changed: 0, diff: []}

      _ ->
        %{files_changed: 0, lines_changed: 0, diff: []}
    end
  end

  defp eval_stats(_repl, _emit_tools?), do: %{files_changed: 0, lines_changed: 0, diff: []}

  defp eval_attachments(repl, true) when is_pid(repl) do
    try do
      AgentRepl.take_attachments(repl)
    catch
      :exit, _ -> []
    end
  end

  defp eval_attachments(_repl, _emit_tools?), do: []

  # Peek, don't take: Claude Code's tool.completed is emitted later from the
  # CLI stream, and that path takes the attachments to persist them.
  defp dump_attachments(repl) when is_pid(repl) do
    try do
      dump_attachments_list(AgentRepl.peek_attachments(repl))
    catch
      :exit, _ -> []
    end
  end

  defp dump_attachments(_repl), do: []

  defp dump_attachments_list(attachments) when is_list(attachments) do
    Enum.flat_map(attachments, fn attachment ->
      case Brood.Server.Attachments.base64(attachment) do
        {:ok, data} ->
          [
            %{
              "media_type" => attachment.media_type,
              "data" => data,
              "path" => attachment.path,
              "sha256" => attachment.sha256
            }
          ]

        :error ->
          []
      end
    end)
  end

  defp dump_attachments_list(_), do: []

  # Claude Code owns its own agent loop, so Brood Agent's usual tool-break drain
  # never runs on this provider. The tool result is the only channel back
  # into that loop: settle each eval by draining explicitly steered messages
  # and appending them to the output, mirroring the mid-run injection every
  # other provider performs between tool calls.
  defp steer(output, on_inbox) do
    case on_inbox.() do
      [] ->
        output

      messages ->
        interjections =
          Enum.map_join(messages, "\n\n", fn %{text: text} ->
            "[user interjection - steered mid-run; address it as part of this turn]\n" <> text
          end)

        output <> "\n\n" <> interjections
    end
  end

  # One beat as soon as the tool call lands, then a beat per @heartbeat_ms for
  # as long as the eval runs. The beater is killed the moment `fun` returns, so
  # silence resumes immediately when the bridge has nothing in flight.
  defp with_heartbeat(nil, fun), do: fun.()

  defp with_heartbeat(activity, fun) do
    beat(activity)
    beater = spawn(fn -> beat_loop(activity) end)

    try do
      fun.()
    after
      Process.exit(beater, :kill)
    end
  end

  defp beat_loop(activity) do
    Process.sleep(heartbeat_ms())
    beat(activity)
    beat_loop(activity)
  end

  defp beat({pid, ref}) when is_pid(pid), do: send(pid, {:brood_bridge_activity, ref})
  defp beat(_activity), do: :ok

  defp safe_eval(repl, code, authorization_context, on_event, event_context, opts)
       when is_pid(repl) do
    options = [
      stats: true,
      authorization_context: authorization_context,
      on_event: on_event,
      event_context: event_context
    ]

    [verdict] = AgentRepl.pre_classify(repl, [{code, event_context}], options)

    verdict =
      case verdict do
        {:deny, :manual, reason} ->
          conversation = Keyword.get(opts, :conversation)

          decision =
            if is_pid(conversation) or (is_atom(conversation) and not is_nil(conversation)) do
              payload = Map.merge(event_context, %{source: code, reason: reason})
              Conversation.await_manual_approval(event_context.call_id, payload, conversation)
            else
              :deny
            end

          case decision do
            :allow -> {:allow, "user approved this evaluation"}
            :timeout -> {:deny, :manual, "manual approval timed out"}
            _ -> {:deny, :manual, reason}
          end

        other ->
          other
      end

    case verdict do
      {:allow, reason} ->
        AgentRepl.eval(
          repl,
          code,
          fn _ -> :ok end,
          Keyword.put(options, :pre_authorized, reason)
        )

      {:deny, kind, reason} ->
        {:error, "evaluation denied (#{kind}): #{reason}"}
    end
  catch
    :exit, {:timeout, _} -> {:error, "evaluation timed out"}
    :exit, reason -> {:error, "evaluation crashed: #{inspect(reason)}"}
  end

  defp safe_eval(_repl, _code, _ctx, _event, _evt_ctx, _opts), do: {:error, "no REPL available"}
end
