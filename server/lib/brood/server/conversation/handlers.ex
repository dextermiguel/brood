defmodule Brood.Server.Conversation.Handlers do
  @moduledoc false
  # GenServer callbacks for Conversation. Injected via `__using__` so clauses
  # can call the parent module's private helpers without making them public.

  defmacro __using__(_opts) do
    quote do
      # Aliases must live inside the quote: quote expands them in this
      # module's context, not the caller's.
      alias Brood.Server.{
        AgentMetadata,
        AgentRepl,
        Compaction,
        ConversationStore,
        Goal,
        Identity,
        Mentions,
        Question,
        PermissionContext,
        SecretRequest,
        Secrets,
        Skill,
        Soul,
        Todo
      }

      alias Brood.Server.Provider.Router

      alias Brood.Server.Conversation.{
        Inbox,
        Live,
        Messages,
        Projection,
        Usage
      }

      @impl true
      def handle_call(:manual_snapshot, {pid, _}, %{manual_owner: pid} = state) when is_pid(pid),
        do: {:reply, {:ok, Brood.Server.ManualTurns.peers(state.steer_queue)}, state}

      def handle_call(:manual_snapshot, _, state), do: {:reply, {:error, :unavailable}, state}

      def handle_call({:manual_run, expected, permission, ref}, {owner, _}, state)
          when is_reference(ref) do
        case Brood.Server.ManualTurns.prepare(state, owner, permission, expected) do
          {:ok, fresh, entries} -> begin_manual_turn(fresh, entries, ref, permission)
          error -> {:reply, error, state}
        end
      end

      def handle_call(:drain_inbox, _, %{manual_owner: pid} = state) when is_pid(pid),
        do: {:reply, [], state}

      # Managed conversations admit one reviewed batch through manual_run only.
      def handle_call(request, _, %{manual_owner: pid} = state)
          when is_pid(pid) and
                 (request in [:steer, :unsteer, :resume_goal, :unqueue, :reload_settings] or
                    (is_tuple(request) and
                       elem(request, 0) in [
                         :send_queued_now,
                         :remove_from_queue,
                         :set_goal,
                         :compact,
                         :request_agent_compact,
                         :seed_transcript,
                         :reorder_queue
                       ])),
          do: {:reply, {:error, "manual turns only"}, state}

      def handle_call(:snapshot, _from, state), do: {:reply, conversation(state), state}

      def handle_call(:repl, _from, state), do: {:reply, state.repl, state}
      def handle_call(:inbox, _from, state), do: {:reply, state.inbox, state}

      def handle_call(:context, _from, state), do: {:reply, context_report(state), state}

      def handle_call({:tool_feedback, call_id}, _from, state),
        do: {:reply, Usage.tool_feedback(state, call_id), state}

      def handle_call({:prune_tool_calls, call_ids}, _from, state) do
        case Projection.prune_tool_calls(state.metadata[:projection], state.messages, call_ids) do
          {:ok, projection} ->
            {state, result} = apply_context_projection(state, projection)
            {:reply, {:ok, result}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
      end

      def handle_call({:prune_keep_last, keep_last}, _from, state) do
        case Projection.prune_keep_last(state.metadata[:projection], state.messages, keep_last) do
          {:ok, projection} ->
            {state, result} = apply_context_projection(state, projection)
            {:reply, {:ok, result}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
      end

      def handle_call({:restore_tool_calls, call_ids}, _from, state) do
        case Projection.restore_tool_calls(state.metadata[:projection], call_ids) do
          {:ok, projection} ->
            {state, result} = apply_context_projection(state, projection)
            {:reply, {:ok, result}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
      end

      def handle_call({:compact, focus}, _from, state)
          when is_nil(focus) or is_binary(focus) do
        focus = if is_binary(focus), do: String.trim(focus), else: nil
        focus = if focus == "", do: nil, else: focus

        cond do
          not is_nil(state.compact_task) ->
            {:reply, {:error, "compaction already in progress"}, state}

          not is_nil(state.task) ->
            state = defer_compaction(state, focus)
            {:reply, {:ok, conversation(state)}, state}

          not Compaction.needed?(state.messages) ->
            {:reply, {:error, "nothing to compact yet"}, state}

          true ->
            case reload_strict_settings(state) do
              {:ok, state} ->
                state =
                  start_compaction(state, focus: focus, resume: false, automatic?: false)

                {:reply, {:ok, conversation(state)}, state}

              {:error, reason} ->
                {:reply, {:error, AgentMetadata.format_error(reason)}, state}
            end
        end
      end

      def handle_call({:compact, _focus}, _from, state),
        do: {:reply, {:error, "focus must be a string"}, state}

      def handle_call({:request_agent_compact, focus}, _from, state)
          when is_nil(focus) or is_binary(focus) do
        focus = if is_binary(focus), do: String.trim(focus), else: nil
        focus = if focus == "", do: nil, else: focus

        cond do
          not is_nil(state.compact_task) ->
            {:reply, {:ok, %{accepted: true, deferred: false, status: "compacting"}}, state}

          is_nil(state.task) ->
            if Compaction.needed?(state.messages) do
              case reload_strict_settings(state) do
                {:ok, state} ->
                  state =
                    start_compaction(state, focus: focus, resume: false, automatic?: false)

                  {:reply, {:ok, %{accepted: true, deferred: false}}, state}

                {:error, reason} ->
                  {:reply, {:error, AgentMetadata.format_error(reason)}, state}
              end
            else
              {:reply, {:error, "nothing to compact yet"}, state}
            end

          true ->
            {:reply, {:ok, %{accepted: true, deferred: true}}, defer_compaction(state, focus)}
        end
      end

      def handle_call({:request_agent_compact, _focus}, _from, state),
        do: {:reply, {:error, "focus must be a string"}, state}

      def handle_call({:ensure_context_fits, provider, model}, _from, state) do
        {:reply, context_fits(state, provider, model), state}
      end

      def handle_call(:reload_settings, _from, state) do
        previous_settings = state.settings
        state = refresh_settings(state)
        settings = state.settings

        context_changed? =
          settings.provider != previous_settings.provider or
            settings.model != previous_settings.model

        # A turn already streaming was started with the old provider/model pinned
        # into its task; a settings change cannot reach it, so finishing there
        # would silently keep spending the model the user just switched away
        # from. Halt the run now and restart it below: the durable transcript
        # replays, so the turn resumes on the new model with nothing lost.
        restart_run? = context_changed? and not is_nil(state.task)

        state =
          if restart_run? do
            stop_task(state.task)
            state = invalidate_provider_session(state)
            broadcast(state, %{event: "assistant.cancelled"})

            {daemon, user} = Enum.split_with(state.steer_queue ++ state.inbox, &daemon_item?/1)
            user = fold_steer_into_inbox(state, user)

            state
            |> Map.merge(%{
              task: nil,
              inbox: user,
              steer_queue: [],
              turn_question_raised?: false,
              turn_secret_raised?: false,
              run_id: state.run_id + 1
            })
            |> put_daemon_inbox(daemon_inbox(state) ++ daemon)
            |> persist_cancelled_tools()
            |> flush_reasoning()
            |> persist_cancelled_draft()
          else
            state
          end

        metadata = metadata_with_settings(state.metadata, settings)

        # Dropping the native continuation changes what the next run sends: the
        # old model's measured usage no longer describes it. Restate usage from
        # the in-memory transcript that will actually be replayed.
        metadata =
          if context_changed? do
            metadata
            |> Map.put(:input_tokens, projected_tokens(state))
            |> Map.put(:input_tokens_source, :estimated)
          else
            metadata
          end

        if state.store?, do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)
        :ok = AgentRepl.set_permission_mode(state.repl, settings.permission_mode)

        state =
          if context_changed? do
            # Provider-native continuation items are only valid for the exact model
            # that created them. Replaying this agent's durable transcript on the
            # next turn preserves history after a provider/model switch instead of
            # sending a stale, partial native context that makes the agent forget.
            %{
              state
              | settings: settings,
                metadata: metadata,
                input: [],
                context_provider: nil,
                context_model: nil
            }
          else
            %{state | settings: settings, metadata: metadata}
          end

        broadcast(state, %{
          event: "metadata.updated",
          metadata: metadata,
          context: context_summary(state)
        })

        state = if restart_run?, do: start_inference(state), else: state

        {:reply, :ok, state}
      end

      def handle_call({:subscribe, subscriber}, _from, state) do
        {:reply, :ok, attach_listener(state, subscriber, :session)}
      end

      def handle_call({:subscribe_observer, subscriber}, _from, state) do
        {:reply, :ok, attach_listener(state, subscriber, :observer)}
      end

      def handle_call({:request_manual_approval, call_id, payload}, {waiter, _}, state) do
        if MapSet.size(state.subscribers) == 0 do
          {:reply, :deny, state}
        else
          {:reply, :ok, enqueue_manual_approval(state, call_id, payload, waiter)}
        end
      end

      def handle_call({:resolve_manual_approval, call_id, decision}, _from, state) do
        case normalize_manual_decision(decision) do
          nil ->
            {:reply, {:error, "invalid decision"}, state}

          normalized ->
            if Enum.any?(pending_manual_approvals(state), &(&1.call_id == call_id)) do
              state = settle_manual_approval(state, call_id, normalized)
              {:reply, {:ok, conversation(state)}, state}
            else
              {:reply, {:error, "no manual approval pending"}, state}
            end
        end
      end

      def handle_call(:cancel, _from, %{task: nil, compact_task: %{ref: ref, pid: pid}} = state) do
        Process.demonitor(ref, [:flush])
        if is_pid(pid) and Process.alive?(pid), do: Process.exit(pid, :kill)
        state = %{state | compact_task: nil}
        broadcast(state, %{event: "conversation.compact_skipped", reason: "cancelled"})

        state =
          state
          |> deny_all_manual_approvals()
          |> pause_goal("cancelled")
          |> maybe_wake_daemon()
          |> enforce_at_rest()

        {:reply, {:ok, conversation(state)}, state}
      end

      def handle_call(:cancel, _from, %{task: nil} = state) do
        state =
          state
          |> deny_all_manual_approvals()
          |> pause_goal("cancelled")
          |> maybe_wake_daemon()
          |> enforce_at_rest()

        {:reply, {:ok, conversation(state)}, state}
      end

      def handle_call(:cancel, _from, state) do
        state = deny_all_manual_approvals(state)
        stop_task(state.task)
        state = invalidate_provider_session(state)

        # Preserve each undelivered message's semantic lane. A cancelled run
        # must not turn peer steering into terminal QUEUE entries; the next
        # explicit resume still drains steer before user inbox traffic.
        {daemon, non_daemon} =
          Enum.split_with(state.steer_queue ++ state.inbox, &daemon_item?/1)

        durable = fold_steer_into_inbox(state, non_daemon)
        {steer, user} = Enum.split_with(durable, &steer_item?/1)

        state =
          state
          |> Map.merge(%{
            task: nil,
            submit_started_at: nil,
            inbox: user,
            steer_queue: steer,
            committed_draft: "",
            boundary_text: nil,
            turn_question_raised?: false,
            turn_secret_raised?: false,
            run_id: state.run_id + 1
          })
          |> put_daemon_inbox(daemon_inbox(state) ++ daemon)

        state =
          state
          |> persist_cancelled_tools()
          |> flush_reasoning()
          |> persist_cancelled_draft()
          |> pause_goal("cancelled")

        # The killed run's tool calls and partial reply were persisted as they
        # streamed, but the provider-native continuation only learns about a turn
        # when it completes. Keeping it would make the next run resume a context
        # that never saw anything the cancelled turn did — the transcript is the
        # single source of truth here, so force a replay from it.
        state =
          %{state | input: [], context_provider: nil, context_model: nil}
          |> resync_context_usage()

        broadcast(state, %{event: "assistant.cancelled"})
        state = state |> maybe_wake_daemon() |> enforce_at_rest()
        {:reply, {:ok, conversation(state)}, state}
      end

      def handle_call({:set_goal, text}, _from, state) do
        with {:ok, goal} <- Goal.normalize_text(text),
             :ok <-
               AgentMetadata.update(state.agent_id, %{
                 goal: goal,
                 goal_status: "active",
                 goal_turns: 0
               }) do
          state = clear_goal_wait(state)
          state = refresh_settings(state)
          broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})

          # Kick the loop if idle; if busy, the active goal applies on the next settle.
          state =
            if state.task do
              state
            else
              {_, state} =
                commit_inbox(state, [
                  %{
                    sender: "user",
                    text: "Standing goal activated:\n#{goal}\n\nBegin working toward it.",
                    hops: 8
                  }
                ])

              start_inference(state)
            end

          {:reply, {:ok, conversation(state)}, state}
        else
          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
      end

      def handle_call(:clear_goal, _from, state) do
        case AgentMetadata.update(state.agent_id, %{
               goal: "",
               goal_status: "none",
               goal_turns: 0
             }) do
          :ok ->
            state = state |> clear_goal_wait() |> refresh_settings()
            broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})
            {:reply, {:ok, conversation(state)}, state}

          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
      end

      def handle_call(:resume_goal, _from, state) do
        case reload_strict_settings(state) do
          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}

          {:ok, reloaded_state} ->
            settings = reloaded_state.settings

            cond do
              not is_binary(settings.goal) or settings.goal == "" ->
                {:reply, {:error, "no goal to resume"}, state}

              settings.goal_status == "complete" ->
                {:reply, {:error, "goal is already complete; set a new one with /goal"}, state}

              state.task != nil ->
                case AgentMetadata.update(state.agent_id, %{
                       goal_status: "active",
                       goal_turns: 0
                     }) do
                  :ok ->
                    # Drop any parked wait only after persistence succeeds.
                    state = reloaded_state |> clear_goal_wait() |> refresh_settings()

                    broadcast(state, %{
                      event: "goal.updated",
                      goal: goal_snapshot(state.settings)
                    })

                    {:reply, {:ok, conversation(state)}, state}

                  {:error, reason} ->
                    {:reply, {:error, AgentMetadata.format_error(reason)}, state}
                end

              true ->
                case AgentMetadata.update(state.agent_id, %{
                       goal_status: "active",
                       goal_turns: 0
                     }) do
                  :ok ->
                    # Drop any parked wait only after persistence succeeds so
                    # the resume turn does not count as a woken goal turn.
                    state = reloaded_state |> clear_goal_wait() |> refresh_settings()

                    broadcast(state, %{
                      event: "goal.updated",
                      goal: goal_snapshot(state.settings)
                    })

                    {_, state} =
                      commit_inbox(state, [
                        %{
                          sender: "user",
                          text: "Resume standing goal:\n#{state.settings.goal}",
                          hops: 8
                        }
                      ])

                    state = start_inference(state)
                    {:reply, {:ok, conversation(state)}, state}

                  {:error, reason} ->
                    {:reply, {:error, AgentMetadata.format_error(reason)}, state}
                end
            end
        end
      end

      def handle_call({:seed_transcript, messages}, _from, %{messages: []} = state)
          when is_list(messages) do
        # A rewind index addresses visible history. Recreate its boundaries so
        # that only the segment containing the fork point becomes model input.
        result =
          Enum.reduce_while(messages, {:ok, []}, fn message, {:ok, rows} ->
            compact_res =
              if rows != [] and message[:kind] == "summary" and state.store? do
                ConversationStore.append_compact(state.agent_id, 0)
              else
                :ok
              end

            rows = if rows != [] and message[:kind] == "summary", do: [], else: rows

            with :ok <- compact_res,
                 :ok <-
                   if(state.store?,
                     do: ConversationStore.append_message(message, state.agent_id),
                     else: :ok
                   ) do
              {:cont, {:ok, [message | rows]}}
            else
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)

        case result do
          {:ok, active} ->
            {:reply, :ok, %{state | messages: Enum.reverse(active), input: []}}

          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
      end

      def handle_call({:seed_transcript, _messages}, _from, state),
        do: {:reply, {:error, "conversation is not empty"}, state}

      def handle_call({:submit, text, attachments, submitted_at}, _from, state) do
        enqueue_message(state, "user", text, 8, attachments, "inbox", submitted_at)
      end

      # Brood.ask/2: the question becomes a durable assistant message (so it
      # replays, counts as unread, and reads naturally in the transcript) plus
      # structured pending state that interactive surfaces render as pickers.
      # The call is synchronous so the asking eval only returns once the pending
      # flag is set — the provider loop's halt? check cannot race it.
      def handle_call({:ask, payload}, _from, state) do
        text = Question.render(payload)
        now_iso = DateTime.utc_now() |> DateTime.to_iso8601()
        message = %{role: "assistant", text: text, at: now_iso}

        if state.store?,
          do:
            append_store_best_effort(
              ConversationStore.append_message(message, state.agent_id),
              state.agent_id,
              "ask"
            )

        metadata = Map.put(state.metadata, :pending_question, payload)
        if state.store?, do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)

        state = %{
          state
          | messages: state.messages ++ [message],
            metadata: metadata,
            turn_question_raised?: not is_nil(state.task)
        }

        # An idle ask is itself a finalized, question-halted turn. During an active
        # run, the normal assistant.completed path marks the agent unread instead.
        if state.store? and is_nil(state.task),
          do: update_metadata_best_effort(state.agent_id, %{unread: true}, "ask")

        broadcast(state, %{event: "message.created", message: message})
        broadcast(state, %{event: "question.pending", question: payload})
        {:reply, :ok, state}
      end

      # Brood.ask_secret/1: durable assistant prose plus structured pending
      # state. The value never enters metadata, the transcript, or this reply.
      def handle_call({:ask_secret, payload}, _from, state) do
        text = SecretRequest.render(payload)
        now_iso = DateTime.utc_now() |> DateTime.to_iso8601()
        message = %{role: "assistant", text: text, at: now_iso}

        if state.store?,
          do:
            append_store_best_effort(
              ConversationStore.append_message(message, state.agent_id),
              state.agent_id,
              "ask_secret"
            )

        metadata = Map.put(state.metadata, :pending_secret, payload)
        if state.store?, do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)

        state = %{
          state
          | messages: state.messages ++ [message],
            metadata: metadata,
            turn_secret_raised?: not is_nil(state.task)
        }

        if state.store? and is_nil(state.task),
          do: update_metadata_best_effort(state.agent_id, %{unread: true}, "ask_secret")

        broadcast(state, %{event: "message.created", message: message})
        broadcast(state, %{event: "secret.pending", secret: payload})
        {:reply, :ok, state}
      end

      def handle_call({:store_secret, value}, _from, state) do
        case pending_secret(state) do
          nil ->
            {:reply, {:error, "no secret request pending"}, state}

          payload ->
            case Secrets.put(payload.name, value, %{prompt: payload.prompt}) do
              :ok ->
                state = clear_pending_secret(state)
                enqueue_message(state, "user", SecretRequest.render_stored(payload.name), 8)

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end
        end
      end

      def handle_call(:cancel_secret, _from, state) do
        case pending_secret(state) do
          nil ->
            {:reply, {:error, "no secret request pending"}, state}

          payload ->
            state = clear_pending_secret(state)
            enqueue_message(state, "user", SecretRequest.render_declined(payload.name), 8)
        end
      end

      def handle_call(
            {:note_model_change, {from_provider, from_model}, {to_provider, to_model}},
            _from,
            state
          ) do
        note = %{
          role: "system",
          text: "Model changed: #{from_provider}/#{from_model} -> #{to_provider}/#{to_model}."
        }

        {:reply, :ok, persist_system(state, note)}
      end

      def handle_call(:question_pending?, _from, state),
        do: {:reply, question_pending_state?(state), state}

      def handle_call(:halt_after_tool_round?, _from, %{task: nil} = state),
        do: {:reply, false, state}

      def handle_call(:halt_after_tool_round?, _from, state) do
        cond do
          turn_prompt_pending?(state) ->
            {:reply, true, state}

          Compaction.needed?(state.messages) and
              (not is_nil(Map.get(state.task, :pending_compact_focus)) or
                 (state.turn_tool_calls > 0 and auto_compact_after_tool_needed?(state))) ->
            # The final usage sample can differ from the one that actually
            # stopped the tool loop. Never lose a positive handoff decision.
            {:reply, true, %{state | task: Map.put(state.task, :compact_halt?, true)}}

          true ->
            {:reply, false, state}
        end
      end

      def handle_call({:enqueue, sender, text, hops}, _from, state),
        do: enqueue_message(state, sender, text, hops)

      def handle_cast({:deliver, sender, text, hops, attachments}, state) do
        {:reply, result, state} = deliver_inbound(state, sender, text, hops, attachments)

        if is_pid(Map.get(state, :manual_owner)) and match?({:error, _}, result) do
          Brood.Server.ManualTurns.delivery_failed(
            state.manual_owner,
            state.agent_id,
            sender,
            text,
            hops,
            attachments
          )
        end

        {:noreply, state}
      end

      def handle_call({:record_sent, recipient, text}, _from, state) do
        message = %{role: "sent", text: "[to: #{recipient}]\n\n#{text}"}
        if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)
        state = %{state | messages: state.messages ++ [message]}
        broadcast(state, %{event: "message.created", message: message})
        {:reply, :ok, state}
      end

      def handle_call({:steer_message, sender, text, hops, attachments}, _from, state) do
        if daemon_sender?(sender) do
          enqueue_daemon(state, sender, text, hops, attachments)
        else
          steer_message(state, sender, text, hops, attachments)
        end
      end

      # Tool-break drain from the provider loop. Only explicitly steered messages
      # inject mid-run; the inbox proper is delivered when the run settles.
      def handle_call(:drain_inbox, _from, %{steer_queue: []} = state), do: {:reply, [], state}

      def handle_call(:drain_inbox, _from, state) do
        {messages, state} = commit_inbox(%{state | steer_queue: []}, state.steer_queue)
        {:reply, messages, state}
      end

      def handle_call(:steer, _from, %{task: nil, compact_task: nil, inbox: []} = state),
        do: {:reply, {:ok, conversation(state)}, state}

      def handle_call(
            :steer,
            _from,
            %{task: nil, compact_task: nil, inbox: [head | tail]} = state
          ) do
        {_, state} = commit_inbox(%{state | inbox: tail}, [head])
        state = start_inference(state)
        {:reply, {:ok, conversation(state)}, state}
      end

      def handle_call(:steer, _from, %{inbox: []} = state),
        do: {:reply, {:ok, conversation(state)}, state}

      def handle_call(:steer, _from, %{inbox: [head | tail]} = state) do
        state = %{state | steer_queue: state.steer_queue ++ [head], inbox: tail}

        broadcast(state, %{
          event: "inbox.steering",
          steer_count: length(state.steer_queue),
          queue_count: length(tail),
          queued_messages: Enum.map(tail, &inbox_message/1)
        })

        {:reply, {:ok, conversation(state)}, state}
      end

      def handle_call(:unsteer, _from, state) do
        reversed_index =
          state.steer_queue
          |> Enum.reverse()
          |> Enum.find_index(&(&1.sender == "user"))

        case reversed_index do
          nil ->
            {:reply, {:error, "nothing steered to return"}, state}

          reversed ->
            index = length(state.steer_queue) - 1 - reversed
            {item, steer_queue} = List.pop_at(state.steer_queue, index)
            inbox = state.inbox ++ [item]
            state = %{state | steer_queue: steer_queue, inbox: inbox}

            broadcast(state, %{
              event: "inbox.unsteered",
              steer_count: length(steer_queue),
              queue_count: length(inbox),
              index: index,
              queued_messages: Enum.map(inbox, &inbox_message/1),
              steered_messages: Enum.map(steer_queue, &inbox_message/1)
            })

            {:reply, {:ok, conversation(state)}, state}
        end
      end

      def handle_call({:reorder_queue, order}, _from, state) when is_list(order) do
        state = %{state | inbox: permute_inbox(state.inbox, order)}

        broadcast(state, %{
          event: "inbox.drained",
          queue_count: length(state.inbox),
          queued_messages: Enum.map(state.inbox, &inbox_message/1)
        })

        {:reply, {:ok, conversation(state)}, state}
      end

      def handle_call({:remove_from_queue, inbox_id}, _from, state) do
        case take_queued_item(state, inbox_id) do
          :error ->
            {:reply, {:error, "unknown queued message"}, state}

          {item, state} ->
            if state.store? and is_binary(item[:id]),
              do: :ok = ConversationStore.append_inbox_recalled(item.id, state.agent_id)

            broadcast(state, %{
              event: "inbox.drained",
              queue_count: length(state.inbox),
              queued_messages: Enum.map(state.inbox, &inbox_message/1)
            })

            {:reply, {:ok, conversation(state)}, state}
        end
      end

      def handle_call({:send_queued_now, inbox_id}, _from, state) do
        case take_queued_item(state, inbox_id) do
          :error ->
            {:reply, {:error, "unknown queued message"}, state}

          {item, state} ->
            if is_nil(state.task) and is_nil(state.compact_task) do
              {_, state} = commit_inbox(state, [item])
              state = start_inference(state)
              {:reply, {:ok, conversation(state)}, state}
            else
              state = %{state | steer_queue: [item | state.steer_queue]}

              broadcast(state, %{
                event: "inbox.steering",
                steer_count: length(state.steer_queue),
                queue_count: length(state.inbox),
                queued_messages: Enum.map(state.inbox, &inbox_message/1)
              })

              {:reply, {:ok, conversation(state)}, state}
            end
        end
      end

      def handle_call(:unqueue, _from, state) do
        reversed_index =
          state.inbox |> Enum.reverse() |> Enum.find_index(&(&1.sender == "user"))

        case reversed_index do
          nil ->
            {:reply, {:error, "nothing queued to edit"}, state}

          reversed ->
            index = length(state.inbox) - 1 - reversed
            {item, inbox} = List.pop_at(state.inbox, index)
            state = %{state | inbox: inbox}

            # Tombstone the journal entry so a recalled message does not resurrect
            # and redeliver after a restart.
            if state.store? and is_binary(item[:id]),
              do: :ok = ConversationStore.append_inbox_recalled(item.id, state.agent_id)

            broadcast(state, %{event: "inbox.popped", queue_count: length(inbox), index: index})
            {:reply, {:ok, %{text: item.text, queue_count: length(inbox), index: index}}, state}
        end
      end

      @impl true
      def handle_cast({:notify, event}, state) do
        broadcast(state, event)
        {:noreply, state}
      end

      def handle_cast({:system_note, %{text: text} = note}, state) when is_binary(text) do
        # Role is forced here: a companion process records observations, it does
        # not get to inject user or assistant rows into the transcript.
        note = note |> Map.take([:kind, :text]) |> Map.put(:role, "system")
        {:noreply, persist_system(state, note)}
      end

      def handle_cast({:request_handoff, token, target_agent_id, countdown_seconds}, state) do
        broadcast(state, %{
          event: "handoff.requested",
          token: token,
          target_agent_id: target_agent_id,
          countdown_seconds: countdown_seconds
        })

        {:noreply, state}
      end

      def handle_cast({:handoff_committed, token, target_agent_id}, state) do
        broadcast(state, %{
          event: "handoff.committed",
          token: token,
          target_agent_id: target_agent_id
        })

        {:noreply, state}
      end

      @impl true
      # A child subagent left running/compacting (Agents forwards the notice
      # after any relay of its report). Resume a parked standing goal when
      # this agent is at rest and no child remains active.
      def handle_cast({:child_settled, child_id}, state),
        do: {:noreply, state |> resolve_goal_child(child_id) |> maybe_resume_goal_wait()}

      # Agents restarted and may have lost a child's settle notice: resolve
      # every awaited child that is no longer active, then re-check the wait.
      def handle_cast(:reconcile_goal_wait, state),
        do: {:noreply, state |> reconcile_goal_children() |> maybe_resume_goal_wait()}

      # The LiveStatus table owner restarted (table recreated empty). Nothing
      # to do here: after_callback republishes this conversation's row.
      def handle_cast(:republish_live_status, state), do: {:noreply, state}

      def handle_info({:subscribe_async, subscriber}, state) do
        {:noreply, attach_listener(state, subscriber, :session)}
      end

      def handle_info({:subscribe_observer_async, subscriber}, state) do
        {:noreply, attach_listener(state, subscriber, :observer)}
      end

      @impl true
      def handle_info(
            {:tool_event, run_id, %{event: "tool.completed"} = event},
            %{run_id: run_id} = state
          ) do
        # Completed tool calls join the transcript so they survive reloads and
        # agent switches instead of existing only as live events.
        now_iso = DateTime.utc_now() |> DateTime.to_iso8601()

        message =
          %{
            role: "tool",
            tool: event.tool,
            call_id: event.call_id,
            code: event.code,
            description: Map.get(event, :description),
            status: event.status,
            output: event.output,
            at: now_iso
          }
          |> Map.merge(Map.take(event, [:files_changed, :lines_changed]))
          |> put_diff(Map.get(event, :diff))
          |> put_tool_attachments(event)
          |> put_thought_signature(Map.get(event, :thought_signature))

        # Reasoning and prose that preceded this call are flushed first so the
        # durable order matches what the user watched stream by.
        state = flush_live_text(state)
        if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)

        state =
          %{
            state
            | messages: state.messages ++ [message],
              turn_tool_calls: state.turn_tool_calls + 1
          }
          |> drop_live_tool(event.call_id)
          |> refresh_todos()
          |> checkpoint_provider_session()

        broadcast(
          state,
          event
          |> Map.delete(:thought_signature)
          |> Map.put(:context, Usage.live_context_summary(state))
        )

        {:noreply, state}
      end

      def handle_info(
            {:tool_event, run_id, %{event: "metadata.updated", metadata: metadata} = event},
            %{run_id: run_id} = state
          ) do
        incoming = strip_provider_context_limit(metadata)
        account? = Map.get(event, :account_usage?, true)

        metadata =
          if projection_invalidated?(state) do
            state
            |> merge_metadata_after_projection(incoming)
            |> then(fn m -> if account?, do: account_usage(m, incoming), else: m end)
          else
            state.metadata
            |> merge_provider_metadata(incoming, incoming[:provider] || state.settings.provider)
            |> put_effective_context_limit(state)
            |> then(fn m -> if account?, do: account_usage(m, incoming), else: m end)
          end

        if account? and state.store?,
          do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)

        state =
          state
          |> Map.put(:metadata, metadata)
          |> then(fn s ->
            if not projection_invalidated?(s) and Usage.measured_usage?(incoming),
              do: Map.put(s, :context_measurement_message_count, length(s.messages)),
              else: s
          end)
          |> then(fn s ->
            if account? do
              s
              |> Map.put(
                :turn_usage_accounted?,
                s.turn_usage_accounted? or Usage.measured_usage?(incoming)
              )
              |> accumulate_turn_output(incoming)
            else
              s
            end
          end)

        broadcast(
          state,
          event
          |> Map.delete(:account_usage?)
          |> Map.put(:metadata, metadata)
          |> Map.put(:context, Usage.live_context_summary(state))
        )

        {:noreply, state}
      end

      # Prose the model emits alongside tool calls is a settled assistant message
      # — the run's final text never includes it. Persist it at the round boundary
      # so switching agents or restarting replays what the user watched stream; the
      # draft resets because its content is now durable. No message.created
      # broadcast: subscribers already rendered these deltas, and the snapshot
      # carries the row for anyone who reconnects.
      #
      # Two writers can report the same prose. A tool call arriving mid-stream
      # flushes the draft (`flush_draft/1`) before the provider loop reports the
      # round's text here, so on providers that both stream deltas and emit an
      # explicit `message.completed` — every Provider.Loop provider — the boundary
      # already committed exactly this text. Writing it again duplicated the
      # transcript row and, because both writers broadcast, made live surfaces
      # send the message twice.
      def handle_info(
            {:tool_event, run_id, %{event: "message.completed", text: text}},
            %{run_id: run_id} = state
          )
          when is_binary(text) do
        if String.trim(text) == "" do
          # Whitespace-only prose alongside a tool call is noise, not a settled
          # assistant row: storing it splits the tool sequence with blank turns.
          {:noreply, state}
        else
          if settled_at_boundary?(state, text) do
            {:noreply, %{state | boundary_text: nil}}
          else
            state = flush_reasoning(state)
            message = %{role: "assistant", text: text}
            if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)
            broadcast(state, %{event: "message.completed", text: text})

            state =
              %{
                state
                | messages: state.messages ++ [message],
                  draft: "",
                  committed_draft: state.committed_draft <> text,
                  boundary_text: nil
              }
              |> checkpoint_provider_session()

            {:noreply, state}
          end
        end
      end

      # Reasoning summaries are transcript content, not live-only chrome. A part
      # boundary closes the previous summary, so persist it: switching agents or
      # restarting must replay the thinking the user already saw instead of
      # silently dropping it.
      def handle_info(
            {:tool_event, run_id, %{event: "reasoning.part"} = event},
            %{run_id: run_id} = state
          ) do
        state = flush_reasoning(state)
        broadcast(state, event)
        {:noreply, state}
      end

      def handle_info(
            {:tool_event, run_id, %{event: "reasoning.delta", text: text} = event},
            %{run_id: run_id} = state
          )
          when is_binary(text) do
        broadcast(state, event)
        state = stamp_live_start(state, :reasoning, :reasoning_seq)
        {:noreply, %{state | reasoning: state.reasoning <> text}}
      end

      # The three live phases of a call: its code streaming in, its start, and its
      # output streaming in. Each is mirrored into state.live_tools so a snapshot
      # can replay the in-flight call to a client that attaches mid-turn.
      def handle_info(
            {:tool_event, run_id, %{event: "tool.call.delta", call_id: call_id} = event},
            %{run_id: run_id} = state
          ) do
        state = flush_live_text(state)
        broadcast(state, event)

        {:noreply,
         upsert_live_tool(state, call_id, event, fn live ->
           %{live | code: live.code <> (event[:code] || "")}
         end)}
      end

      # A round truncated by its output cap never executes the calls it was
      # streaming. Drop those still-forming rows so neither live surfaces nor
      # reattach snapshots keep a phantom pending card for the rest of the turn.
      def handle_info(
            {:tool_event, run_id, %{event: "tool.calls.discarded"}},
            %{run_id: run_id} = state
          ) do
        {discarded, kept} = Enum.split_with(state.live_tools, &(&1.status == "pending"))

        Enum.each(discarded, fn live ->
          broadcast(state, %{event: "tool.discarded", call_id: live.call_id, tool: live.tool})
        end)

        {:noreply, %{state | live_tools: kept}}
      end

      def handle_info(
            {:tool_event, run_id, %{event: "tool.started", call_id: call_id} = event},
            %{run_id: run_id} = state
          ) do
        state = flush_live_text(state)
        broadcast(state, event)

        {:noreply, start_live_tool(state, call_id, event)}
      end

      def handle_info(
            {:tool_event, run_id, %{event: "tool.output", call_id: call_id} = event},
            %{run_id: run_id} = state
          ) do
        broadcast(state, event)

        {:noreply,
         upsert_live_tool(state, call_id, event, fn live ->
           %{live | output: live.output <> (event[:text] || "")}
         end)}
      end

      def handle_info(
            {:tool_event, run_id, %{event: "provider.retry", text: text}},
            %{run_id: run_id} = state
          )
          when is_binary(text) and text != "" do
        {:noreply, persist_system(state, %{role: "system", text: text})}
      end

      def handle_info(
            {:tool_event, run_id, %{event: "provider.session", session: session}},
            %{run_id: run_id} = state
          )
          when is_map(session) do
        case committed_provider_session(state.task, session, state.messages) do
          nil ->
            {:noreply, state}

          provider_session ->
            if state.store?,
              do:
                :ok = ConversationStore.append_provider_session(provider_session, state.agent_id)

            {:noreply, %{state | provider_session: provider_session}}
        end
      end

      def handle_info({:tool_event, run_id, event}, %{run_id: run_id} = state) do
        broadcast(state, event)
        {:noreply, state}
      end

      def handle_info({:tool_event, _run_id, _event}, state), do: {:noreply, state}

      @impl true
      def handle_info({:assistant_delta, run_id, delta}, %{run_id: run_id} = state) do
        previous = state.draft
        draft = previous <> delta

        # Providers may stream whitespace-only output alongside a tool call. Keep
        # leading whitespace buffered until real prose arrives: broadcasting it
        # immediately opens an empty row in the TUI and an empty rich draft in
        # Telegram, where it also seals the current tool batch. If later text does
        # arrive, broadcast the whole buffered prefix once so genuine formatting is
        # preserved.
        {state, live_delta} =
          cond do
            String.trim(draft) == "" ->
              {%{state | draft: draft}, nil}

            String.trim(previous) == "" ->
              {stamp_live_start(state, :draft, :draft_seq), draft}

            true ->
              {state, delta}
          end

        if live_delta do
          # A visible delta opens a new segment, so the previous boundary's prose
          # can no longer be what an incoming `message.completed` is reporting.
          state = record_submit_first_token(state)
          state = %{state | draft: draft, boundary_text: nil}
          broadcast(state, %{event: "assistant.delta", text: live_delta})
          {:noreply, state}
        else
          {:noreply, state}
        end
      end

      def handle_info({:assistant_delta, _run_id, _delta}, state), do: {:noreply, state}

      def handle_info({ref, {:ok, response}}, %{task: %{ref: ref}} = state) do
        Process.demonitor(ref, [:flush])

        %{
          text: text,
          metadata: metadata,
          context_items: context_items,
          next_input: next_input,
          provider_session: response_session,
          account_final_usage?: account_final_usage?,
          committed_prefix: committed_prefix
        } = normalize_response(response)

        # Any reasoning streamed during this turn belongs ahead of the reply text.
        state = flush_reasoning(state)

        # The provider reports the tier it used, which may be "default" even for
        # a request sent with Fast Mode. Fast Mode is user intent persisted in
        # agent metadata, so a completed turn must not overwrite it with that
        # Provider runtime observations must not overwrite durable user intent.
        # Reload durable settings without overwriting provider runtime observations.
        settings = refresh_settings(state).settings

        # Provider responses describe runtime usage, but they do not consistently
        # include provider identity (and may report an alias). The selected task is
        # authoritative for the conversation's active model and its context window.
        incoming = metadata
        pending_compact = Map.get(state.task, :pending_compact_focus)
        compact_requested? = not is_nil(pending_compact)
        compact_focus = if is_binary(pending_compact), do: pending_compact, else: nil

        projection_invalidated? = projection_invalidated?(state)

        account_final? =
          case account_final_usage? do
            value when is_boolean(value) -> value
            _ -> not state.turn_usage_accounted?
          end

        metadata =
          if projection_invalidated? do
            state
            |> merge_metadata_after_projection(incoming)
            |> Map.put(:provider, state.task.provider)
            |> Map.put(:model, state.task.model)
            |> Map.put(:fast_mode, settings.fast_mode)
            |> then(fn m ->
              if account_final?, do: account_usage(m, incoming), else: m
            end)
          else
            state.metadata
            |> merge_provider_metadata(incoming, state.task.provider)
            |> Map.put(:provider, state.task.provider)
            |> Map.put(:model, state.task.model)
            |> Map.put(
              :context_limit,
              AgentMetadata.context_limit(state.task.provider, state.task.model)
            )
            |> Map.put(:fast_mode, settings.fast_mode)
            |> then(fn m ->
              if account_final?, do: account_usage(m, incoming), else: m
            end)
          end

        # Prose committed at a tool boundary is already in the transcript; the
        # provider's final text repeats it verbatim. A cap recovery reports the
        # exact head it already committed via `message.completed`.
        text =
          text
          |> strip_committed_draft(committed_prefix)
          |> strip_committed_draft(state.committed_draft)

        {text, goal_decision} =
          if Goal.active?(settings), do: Goal.split_status(text), else: {text, :none}

        response_metrics = turn_response_metrics(state, incoming, account_final_usage?)
        now_iso = DateTime.utc_now() |> DateTime.to_iso8601()
        message = %{role: "assistant", text: text, at: now_iso}

        # A question-halted run settles with no final text: its prose (if any)
        # was committed at the round boundary and the question itself is already
        # a transcript message. An empty assistant row would only add noise.
        commit_message? = String.trim(text) != ""

        committed_messages =
          if commit_message?, do: state.messages ++ [message], else: state.messages

        # When a provider omits measured context tokens (e.g. an ephemeral Codex
        # turn or a rollout-free fallback), refresh the estimated meter from the
        # settled transcript so the UI bar, runtime context, and auto-compaction
        # never stay frozen at 0 or a stale post-compaction estimate.
        metadata =
          if not projection_invalidated? and not state.turn_usage_accounted? and
               not Usage.measured_usage?(incoming) and
               is_nil(Usage.measured_input_tokens(metadata)) do
            estimated =
              Usage.projected_tokens(%{state | messages: committed_messages, metadata: metadata})

            metadata
            |> Map.put(:input_tokens, estimated)
            |> Map.put(:input_tokens_source, :estimated)
          else
            metadata
          end

        # The settled turn's speed is journaled only on this turn's settle record;
        # `state.metadata` never carries it, so later metadata writes cannot
        # re-journal a previous turn's figures.
        if state.store?,
          do:
            :ok =
              ConversationStore.append_metadata(
                Map.put(metadata, :response_metrics, response_metrics),
                state.agent_id
              )

        if state.store? and commit_message? do
          :ok = ConversationStore.append_message(message, state.agent_id)
        end

        prompt_halted? = turn_prompt_pending?(state)
        compact_halt? = Map.get(state.task, :compact_halt?, false)

        # A trailer-only reply after tool rounds strips to empty text, but an
        # explicit <goal-status> is a final answer, not an interrupted round.
        explicit_goal_decision? = goal_decision in [:continue, :complete]

        interrupted_mid_turn? =
          compact_halt? or
            (state.turn_tool_calls > 0 and not commit_message? and not explicit_goal_decision?)

        resume_after_compact? = interrupted_mid_turn? and not prompt_halted?
        pending_after_turn? = pending_work?(state)

        # A `continue` with child subagents still running parks the goal
        # (see settle_goal/2) instead of reprompting, so it is not immediate
        # work and must not by itself trigger post-turn auto-compaction.
        goal_continuing? =
          Goal.active?(settings) and goal_decision == :continue and
            (settings.goal_turns || 0) + 1 < Goal.max_turns()

        goal_reprompting? = goal_continuing? and goal_ready_to_continue?(state)

        # Trigger automatic post-turn compaction when context crossed the
        # threshold and work is still in flight (a tool round halted mid-turn
        # without a final reply, queued messages are waiting, or a standing
        # goal is continuing). When a turn finishes normally with nothing
        # queued, stay idle and let the next submit compact before running.
        automatic_compact? =
          not prompt_halted? and
            (interrupted_mid_turn? or pending_after_turn? or goal_reprompting?) and
            Compaction.needed?(committed_messages) and
            (compact_halt? or
               auto_compact_after_tool_needed?(%{
                 state
                 | metadata: metadata,
                   messages: committed_messages
               }))

        provider_session =
          if projection_invalidated?,
            do: nil,
            else: committed_provider_session(state.task, response_session, committed_messages)

        if state.store? do
          if provider_session,
            do: :ok = ConversationStore.append_provider_session(provider_session, state.agent_id),
            else: :ok = ConversationStore.clear_provider_session(state.agent_id)
        end

        state = %{
          state
          | messages: committed_messages,
            task: nil,
            submit_started_at: nil,
            turn_started_at: nil,
            turn_first_token_ms: nil,
            turn_output_tokens: 0,
            turn_usage_accounted?: false,
            turn_response_metrics: response_metrics,
            turn_question_raised?: false,
            turn_secret_raised?: false,
            provider_session: provider_session,
            draft: "",
            committed_draft: "",
            boundary_text: nil,
            live_tools: [],
            metadata: metadata,
            # `state.input` can be empty after a process restart or canonical-replay
            # recovery. Rebuild from what this run actually sent instead of retaining
            # only its response items, which would make the following turn forget all
            # earlier messages. Provider loops return the exact next input, including
            # interleaved tool results and steered inbox messages.
            input:
              if(projection_invalidated?,
                do: [],
                else:
                  next_input || Map.get(state.task, :request_input, state.input) ++ context_items
              ),
            context_measurement_message_count:
              if(not projection_invalidated? and Usage.measured_usage?(incoming),
                do: length(committed_messages),
                else: state.context_measurement_message_count
              ),
            context_provider: if(projection_invalidated?, do: nil, else: state.task.provider),
            context_model: if(projection_invalidated?, do: nil, else: state.task.model),
            settings: settings
        }

        # A projection committed from a tool call invalidates the request that is
        # still finishing around that call. Its final assistant row belongs in the
        # uncovered tail, but its stale native continuation and measured context do
        # not. Restate usage after that row is durable so the TUI and next request
        # both describe the same projected view immediately, without a restart.
        state = if projection_invalidated?, do: resync_context_usage(state), else: state

        # An interrupted tool round is not a final answer. In particular a
        # parent must not receive its child's progress as a settled report.
        continuing? = resume_after_compact? and (compact_requested? or automatic_compact?)

        state =
          if continuing? do
            state
          else
            # Unread is an agent-level finalized-turn state, not a count of transcript
            # messages. Intermediate durable messages and streamed output never set it.
            if state.store?,
              do:
                update_metadata_best_effort(
                  state.agent_id,
                  %{unread: true},
                  "assistant.completed"
                )

            completed_message = if commit_message?, do: message, else: nil

            broadcast(state, %{
              event: "assistant.completed",
              message: completed_message,
              metadata: Map.merge(state.metadata, response_metrics),
              context: context_summary(state)
            })

            # A subagent's settled reply is the report: relay it to the parent's
            # inbox automatically so a missed report is impossible, instead of
            # relying on the child to remember Brood.send. Cast rather than call -
            # a busy or gone Agents registry must never block this conversation's
            # own settle path. Brood.send/2 stays available for extra reports.
            if commit_message? and AgentMetadata.role(settings) == "subagent" do
              token = make_ref()

              GenServer.cast(
                Brood.Server.Agents,
                {:relay_last_message, state.agent_id, text, token}
              )

              Map.put(state, :settle_token, token)
            else
              state
            end
          end

        state =
          cond do
            compact_requested? and Compaction.needed?(state.messages) ->
              start_compaction(state,
                focus: compact_focus,
                resume: resume_after_compact?,
                mid_turn?: resume_after_compact?,
                automatic?: false,
                goal_decision: if(Goal.active?(settings), do: goal_decision, else: nil)
              )

            automatic_compact? ->
              focus = automatic_compact_focus(state, settings, goal_continuing?)

              start_compaction(state,
                focus: focus,
                resume: interrupted_mid_turn?,
                mid_turn?: interrupted_mid_turn?,
                automatic?: true,
                goal_decision: if(Goal.active?(settings), do: goal_decision, else: nil)
              )

            # Drain exactly one queued item per turn. A terminal goal decision
            # (complete, missing trailer, budget pause) still applies first;
            # only a synthetic continuation yields to the queued work.
            pending_work?(state) ->
              state |> settle_terminal_goal(goal_decision) |> drain_and_start()

            Goal.active?(state.settings) ->
              settle_goal(state, goal_decision)

            true ->
              state
          end

        # Slice 2 (card 3695): when this settle lands the agent at rest, prove
        # the live backlog still reconstitutes from the journal.
        {:noreply, enforce_at_rest(state)}
      end

      def handle_info({ref, {:error, reason}}, %{task: %{ref: ref}} = state) do
        Process.demonitor(ref, [:flush])
        {:noreply, state |> invalidate_provider_session() |> fail_run(reason)}
      end

      def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %{ref: ref}} = state) do
        if reason == :normal do
          {:noreply,
           %{
             state
             | task: nil,
               submit_started_at: nil,
               draft: "",
               live_tools: [],
               turn_question_raised?: false,
               turn_secret_raised?: false
           }}
        else
          {:noreply, state |> invalidate_provider_session() |> fail_run(inspect(reason))}
        end
      end

      def handle_info({ref, result}, %{compact_task: %{ref: ref}} = state) do
        Process.demonitor(ref, [:flush])
        {:noreply, finish_compaction(state, result)}
      end

      def handle_info({:DOWN, ref, :process, _pid, reason}, %{compact_task: %{ref: ref}} = state) do
        {:noreply, finish_compaction(state, {:error, reason})}
      end

      def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
          when is_map_key(state.goal_child_monitors, ref) do
        {child_id, _pid} = Map.fetch!(state.goal_child_monitors, ref)
        {:noreply, goal_child_down(state, child_id)}
      end

      # A retried delivery this parked goal waited on finished: delivered (its
      # message is already in this mailbox, ahead of this DOWN), gave up, or
      # was killed. Re-check the wait.
      def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
          when is_map_key(state, :goal_delivery_monitors) and
                 is_map_key(state.goal_delivery_monitors, ref) do
        state = Map.update!(state, :goal_delivery_monitors, &Map.delete(&1, ref))
        {:noreply, maybe_resume_goal_wait(state)}
      end

      # Explicit drain only. Conversation.init restores a leftover inbox
      # but does not send this — a process start must not infer.
      def handle_info(:resume_inbox, %{task: nil, compact_task: nil} = state) do
        if pending_work?(state) do
          {:noreply, drain_and_start(state)}
        else
          {:noreply, state}
        end
      end

      def handle_info(:resume_inbox, state), do: {:noreply, state}

      def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
        state = %{
          state
          | subscribers: MapSet.delete(state.subscribers, pid),
            observers: MapSet.delete(state.observers, pid)
        }

        state = drop_manual_waiter(state, pid)

        state =
          if MapSet.size(state.subscribers) == 0,
            do: deny_all_manual_approvals(state),
            else: state

        {:noreply, state}
      end

      def handle_info(_message, state), do: {:noreply, state}

      # Automatic handoff is decided in Agents when the pending user request arrives.

      @impl true
      def terminate(_reason, state) do
        if is_map(state) and is_binary(state[:agent_id]),
          do: Brood.Server.LiveStatus.delete(state.agent_id)

        :ok
      end

      # Publish the post-callback run status exactly once per callback, after
      # every transition inside it has landed. Wrapping here (instead of at
      # each task/compact_task assignment) means the lock-free registry can
      # never miss a transition, and a subagent's settle notice is cast only
      # after any report relay the same callback already sent.
      defoverridable handle_call: 3, handle_cast: 2, handle_info: 2

      @impl true
      def handle_call(message, from, state),
        do: message |> super(from, state) |> after_callback()

      @impl true
      def handle_cast(message, state), do: message |> super(state) |> after_callback()

      @impl true
      def handle_info(message, state), do: message |> super(state) |> after_callback()

      defp after_callback({:reply, reply, state}), do: {:reply, reply, sync_live_status(state)}

      defp after_callback({:reply, reply, state, extra}),
        do: {:reply, reply, sync_live_status(state), extra}

      defp after_callback({:noreply, state}), do: {:noreply, sync_live_status(state)}

      defp after_callback({:noreply, state, extra}),
        do: {:noreply, sync_live_status(state), extra}

      defp after_callback(other), do: other
    end
  end
end
