defmodule Brood.Server.Conversation do
  @moduledoc "Owns the single active conversation and its agent REPL session."

  use GenServer
  use Brood.Server.Conversation.Handlers

  require Logger

  alias Brood.Server.{
    AgentMetadata,
    AgentRepl,
    Compaction,
    ContextTokens,
    ConversationRead,
    ConversationStore,
    Goal,
    Identity,
    LiveStatus,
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

  @default_name __MODULE__

  def start_link(options \\ []) do
    case Keyword.get(options, :name, @default_name) do
      nil -> GenServer.start_link(__MODULE__, options)
      name -> GenServer.start_link(__MODULE__, options, name: name)
    end
  end

  def snapshot(server \\ @default_name), do: GenServer.call(server, :snapshot)
  # `opts` may carry `:attachments` — stored image metadata maps (see
  # Brood.Server.Attachments) that ride the queued user message into the
  # transcript exactly like the steer path.
  def submit(text, server \\ @default_name, opts \\ []) do
    submitted_at = Keyword.get(opts, :submitted_at, System.monotonic_time())

    GenServer.call(
      server,
      {:submit, text, List.wrap(Keyword.get(opts, :attachments, [])), submitted_at}
    )
  end

  def question_pending?(server), do: GenServer.call(server, :question_pending?)

  def ask(payload, server \\ @default_name), do: GenServer.call(server, {:ask, payload})

  def ask_secret(payload, server \\ @default_name),
    do: GenServer.call(server, {:ask_secret, payload})

  def store_secret(value, server \\ @default_name),
    do: GenServer.call(server, {:store_secret, value})

  def cancel_secret(server \\ @default_name), do: GenServer.call(server, :cancel_secret)

  def enqueue(sender, text, hops, server \\ @default_name),
    do: GenServer.call(server, {:enqueue, sender, text, hops})

  # Slice 3 (card 3695): peer/background/relay delivery is a cast into the
  # recipient, not a 5s GenServer.call. The sender is acknowledged as soon as
  # the message is accepted into the mailbox (or refused only when absent).
  # Conversation still journals on handle_cast — durability stays on-arrival
  # inside the recipient, independent of run-state — but senders no longer
  # queue behind the recipient's mailbox or time out with it. Lane choice
  # (steer vs inbox vs daemon) happens in the recipient, so deliver/5 does
  # not snapshot the target first.
  @deliver_mailbox_limit 1_024
  @deliver_retry_attempts 40
  @deliver_retry_base_ms 50
  @deliver_retry_max_ms 500

  def deliver(sender, text, hops, server \\ @default_name, opts \\ [])

  def deliver(sender, text, hops, server, opts)
      when is_binary(sender) and
             (is_binary(text) or
                (is_tuple(text) and tuple_size(text) == 2 and
                   elem(text, 0) == :background_completions and is_list(elem(text, 1)))) and
             is_integer(hops) do
    attachments = List.wrap(Keyword.get(opts, :attachments, []))
    # Runs once a deferred (retried) delivery has landed or given up, so the
    # caller can release anything it held back behind this message.
    after_retry = Keyword.get(opts, :after_retry)

    case Application.get_env(:brood_server, :manual_turns) do
      {_, owner, _} when is_pid(owner) ->
        deliver_manual(owner, server, sender, text, hops, attachments)

      nil ->
        deliver_ordinary(server, sender, text, hops, attachments, after_retry, opts)
    end
  end

  # A detached retry can disappear without a receiving journal entry.
  # Report refusal to the controller before the caller sees the result.
  defp deliver_manual(owner, server, sender, text, hops, attachments) do
    target =
      try do
        deliver_destination(server)
      rescue
        ArgumentError -> :error
      catch
        :exit, _ -> :error
      end

    case target do
      {:ok, pid, backlog} when backlog < @deliver_mailbox_limit ->
        GenServer.cast(pid, {:deliver, sender, text, hops, attachments})
        {:ok, :accepted}

      refused ->
        Brood.Server.ManualTurns.delivery_failed(owner, server, sender, text, hops, attachments)
        if refused == :error, do: {:error, :absent}, else: {:error, :overloaded}
    end
  end

  defp deliver_ordinary(server, sender, text, hops, attachments, after_retry, opts) do
    case deliver_destination(server) do
      {:ok, pid, backlog} when backlog >= @deliver_mailbox_limit ->
        key = Keyword.get_lazy(opts, :delivery_ref, &make_ref/0)

        retry =
          start_delivery_retry(server, pid, key, sender, text, hops, attachments, after_retry)

        # Callers that must track the retry (Agents) get its pid directly, so
        # a slow registration is never mistaken for a finished retry.
        if Keyword.get(opts, :return_retry_pid, false),
          do: {:ok, :retrying, retry},
          else: {:ok, :retrying}

      {:ok, pid, _backlog} ->
        GenServer.cast(pid, {:deliver, sender, text, hops, attachments})
        {:ok, :accepted}

      :error ->
        {:error, :absent}
    end
  end

  # A retried delivery registers itself under the target's pid for its whole
  # life (see inflight_deliveries/1), so the recipient can tell an undelivered
  # message is still on its way regardless of what happened to the sender or
  # to Agents. The entry dies with the task, so a killed retry never lingers.
  # Registration is acknowledged before this returns, so it is visible to
  # anyone acting on the {:ok, :retrying} result.
  defp start_delivery_retry(server, target, key, sender, text, hops, attachments, after_retry) do
    # A revocable alias: an acknowledgment arriving after the caller stopped
    # waiting is dropped instead of landing in Agents' mailbox.
    ack = Process.alias()

    retry = fn ->
      _ =
        registry_safe(
          fn ->
            Registry.register(
              Brood.Server.AgentRegistry,
              {:inflight_delivery, target, key},
              sender
            )
          end,
          :ok
        )

      send(ack, {ack, :registered})
      result = retry_delivery(server, sender, text, hops, attachments, 1)
      # Unregister before the callback, so a re-check it triggers sees the
      # delivery resolved.
      _ =
        registry_safe(
          fn ->
            Registry.unregister(Brood.Server.AgentRegistry, {:inflight_delivery, target, key})
          end,
          :ok
        )

      if is_function(after_retry, 0), do: after_retry.()
      result
    end

    pid =
      case Task.Supervisor.start_child(Brood.Server.TaskSupervisor, retry) do
        {:ok, pid} -> pid
        {:error, _reason} -> elem(Task.start(retry), 1)
      end

    # Monitor while waiting so a retry that dies before acknowledging never
    # stalls the caller (Agents) for the full timeout.
    mon = Process.monitor(pid)

    receive do
      {^ack, :registered} -> :ok
      {:DOWN, ^mon, :process, _, _} -> :ok
    after
      1_000 -> :ok
    end

    Process.unalias(ack)
    Process.demonitor(mon, [:flush])

    receive do
      {^ack, :registered} -> :ok
    after
      0 -> :ok
    end

    pid
  end

  # AgentRegistry may be absent (standalone tests) or restarting.
  defp registry_safe(fun, fallback) do
    fun.()
  rescue
    ArgumentError -> fallback
  end

  @doc "Pids of retry tasks still trying to deliver a message to `target`."
  def inflight_deliveries(target) when is_pid(target) do
    fn ->
      Registry.select(Brood.Server.AgentRegistry, [
        {{{:inflight_delivery, target, :_}, :"$1", :_}, [], [:"$1"]}
      ])
    end
    |> registry_safe([])
    # The registry drops a dead task's entry asynchronously.
    |> Enum.filter(&Process.alive?/1)
  end

  defp retry_delivery(server, sender, text, hops, attachments, attempt)
       when attempt <= @deliver_retry_attempts do
    Process.sleep(min(@deliver_retry_base_ms * attempt, @deliver_retry_max_ms))

    case deliver_destination(server) do
      {:ok, pid, backlog} when backlog < @deliver_mailbox_limit ->
        GenServer.cast(pid, {:deliver, sender, text, hops, attachments})

      _busy_or_restarting ->
        retry_delivery(server, sender, text, hops, attachments, attempt + 1)
    end
  end

  defp retry_delivery(server, sender, _text, _hops, _attachments, _attempt) do
    Logger.error(
      "delivery from #{sender} to #{inspect(server)} remained overloaded after retries"
    )

    :error
  end

  defp deliver_destination(pid) when is_pid(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> {:ok, pid, n}
      nil -> :error
    end
  end

  defp deliver_destination(name) when is_atom(name) or is_tuple(name) do
    case GenServer.whereis(name) do
      nil -> :error
      pid -> deliver_destination(pid)
    end
  end

  # Records successful outbound peer traffic in the sender's durable transcript.
  # It is local UI history only and is excluded from provider-facing context.
  def record_sent(recipient, text, server \\ @default_name),
    do: GenServer.call(server, {:record_sent, recipient, text})

  # Explicit durable compaction. Replies immediately while summarization runs
  # asynchronously in a supervised task; results arrive via conversation.replaced.
  def compact(server \\ @default_name),
    do: GenServer.call(server, {:compact, nil}, 60_000)

  def compact(focus, server) when is_nil(focus) or is_binary(focus),
    do: GenServer.call(server, {:compact, focus}, 60_000)

  def request_agent_compact(focus, server \\ @default_name),
    do: GenServer.call(server, {:request_agent_compact, focus}, 60_000)

  def prune_tool_calls(call_ids, server \\ @default_name),
    do: GenServer.call(server, {:prune_tool_calls, call_ids})

  def prune_keep_last(keep_last, server \\ @default_name),
    do: GenServer.call(server, {:prune_keep_last, keep_last})

  def restore_tool_calls(call_ids, server \\ @default_name),
    do: GenServer.call(server, {:restore_tool_calls, call_ids})

  def cancel(server \\ @default_name), do: GenServer.call(server, :cancel)
  def repl(server \\ @default_name), do: GenServer.call(server, :repl)
  def inbox(server \\ @default_name), do: GenServer.call(server, :inbox)

  # Marks the queued inbox for delivery at the next settled tool call instead
  # of waiting for the active run to finish. If cancellation left queued work
  # idle, steering commits it and starts a new inference run; an empty inbox is
  # still a no-op.
  def steer(server \\ @default_name), do: GenServer.call(server, :steer)

  # Inserts a directive directly into the steering lane. Unlike `enqueue/4`,
  # this never appears as a queued user message: while running it is delivered
  # at the next provider tool break; while idle it starts a turn immediately.
  # `opts` may carry `:attachments` — image metadata maps stored via
  # Brood.Server.Attachments — which ride the message into the transcript.
  def steer(sender, text, hops, server \\ @default_name, opts \\ []),
    do:
      GenServer.call(
        server,
        {:steer_message, sender, text, hops, List.wrap(Keyword.get(opts, :attachments, []))}
      )

  # Removes the newest user-queued message so the terminal can pull it back
  # into the composer for editing. Inter-agent messages are not eligible.
  def unqueue(server \\ @default_name), do: GenServer.call(server, :unqueue)

  def reorder_queue(order, server \\ @default_name) when is_list(order),
    do: GenServer.call(server, {:reorder_queue, order})

  def remove_from_queue(inbox_id, server \\ @default_name) when is_binary(inbox_id),
    do: GenServer.call(server, {:remove_from_queue, inbox_id})

  def send_queued_now(inbox_id, server \\ @default_name) when is_binary(inbox_id),
    do: GenServer.call(server, {:send_queued_now, inbox_id})

  # Moves the newest user-steered message back onto the inbox so it waits
  # behind the run again. Peer steers stay put.
  def unsteer(server \\ @default_name), do: GenServer.call(server, :unsteer)

  def seed_transcript(messages, server \\ @default_name) when is_list(messages),
    do: GenServer.call(server, {:seed_transcript, messages})

  # Tells terminal subscribers currently viewing this conversation to open a
  # recipient selected by an agent tool call. The transcript itself is not
  # mutated; this is a client-navigation event.
  def request_handoff(token, target_agent_id, countdown_seconds, server \\ @default_name),
    do: GenServer.cast(server, {:request_handoff, token, target_agent_id, countdown_seconds})

  def handoff_committed(token, target_agent_id, server \\ @default_name),
    do: GenServer.cast(server, {:handoff_committed, token, target_agent_id})

  def subscribe(subscriber, server \\ @default_name),
    do: GenServer.call(server, {:subscribe, subscriber})

  def subscribe_observer(subscriber, server \\ @default_name),
    do: GenServer.call(server, {:subscribe_observer, subscriber})

  def request_manual_approval(call_id, payload, server \\ @default_name)
      when is_binary(call_id) and is_map(payload) do
    GenServer.call(server, {:request_manual_approval, call_id, payload})
  end

  def resolve_manual_approval(call_id, decision, server \\ @default_name)
      when is_binary(call_id) do
    GenServer.call(server, {:resolve_manual_approval, call_id, decision})
  end

  @manual_approval_timeout_ms :timer.minutes(10)

  def manual_approval_timeout_ms do
    Application.get_env(:brood_server, :manual_approval_timeout_ms, @manual_approval_timeout_ms)
  end

  def await_manual_approval(call_id, payload, server \\ @default_name)
      when is_binary(call_id) and is_map(payload) do
    case request_manual_approval(call_id, payload, server) do
      :ok -> wait_manual_approval(call_id, server)
      :deny -> :deny
    end
  end

  defp wait_manual_approval(call_id, server) do
    receive do
      {:manual_approval_resolved, ^call_id, decision} ->
        decision
    after
      manual_approval_timeout_ms() ->
        case resolve_manual_approval(call_id, :deny, server) do
          {:ok, _} ->
            flush_manual_approval(call_id)
            :timeout

          {:error, _} ->
            receive do
              {:manual_approval_resolved, ^call_id, decision} -> decision
            after
              0 -> :timeout
            end
        end
    end
  end

  defp flush_manual_approval(call_id) do
    receive do
      {:manual_approval_resolved, ^call_id, _decision} -> :ok
    after
      0 -> :ok
    end
  end

  # Fleet/session recovery must never block the central Agents process on a
  # conversation that is busy, suspended, or already dying. Delivery to a
  # live GenServer mailbox is immediate; conversation restarts announce the
  # replacement pid and trigger another attachment.
  def subscribe_async(subscriber, server) do
    send(server, {:subscribe_async, subscriber})
    :ok
  end

  def subscribe_observer_async(subscriber, server) do
    send(server, {:subscribe_observer_async, subscriber})
    :ok
  end

  # Lets a companion process (the curator) announce something about this agent
  # on the conversation's own event stream. The transcript is not touched: the
  # event is live UI, stamped with this conversation's agent id like every other.
  def notify(%{event: _} = event, server \\ @default_name),
    do: GenServer.cast(server, {:notify, event})

  # A durable lifecycle note from a companion process. Unlike notify/2 this
  # writes the transcript: the row survives restart, agent switches, and
  # replay, exactly like every other system note. `kind` names the origin
  # ("memory") so the terminal keeps its distinct quiet glyph on replay.
  def system_note(note, server \\ @default_name),
    do: GenServer.cast(server, {:system_note, note})

  def set_goal(text, server \\ @default_name),
    do: GenServer.call(server, {:set_goal, text})

  def clear_goal(server \\ @default_name), do: GenServer.call(server, :clear_goal)

  def resume_goal(server \\ @default_name), do: GenServer.call(server, :resume_goal)

  # Re-read agent settings into the live conversation and refresh the context
  # limit for the selected provider. Rejects a switch that would leave the
  # current transcript over the destination model's limit.
  def reload_settings(server \\ @default_name), do: GenServer.call(server, :reload_settings)

  # Durable system-only marker so the transcript delimits exactly when the
  # model changed, regardless of whether a user or an agent made the switch.
  def note_model_change(from, to, server),
    do: GenServer.call(server, {:note_model_change, from, to})

  def ensure_context_fits(provider, model, server \\ @default_name),
    do: GenServer.call(server, {:ensure_context_fits, provider, model})

  @impl true
  def init(options) do
    agent_id = Keyword.get(options, :agent_id, "agent-1")
    store? = Keyword.get(options, :store, true)

    case load_initial_settings(agent_id, options) do
      {:ok, settings} ->
        init_with_settings(agent_id, settings, store?, options)

      {:error, reason} ->
        Logger.warning(
          "Conversation refusing to start for #{agent_id}: #{AgentMetadata.format_error(reason)}"
        )

        {:stop, {:metadata_error, agent_id, reason}}
    end
  end

  defp init_with_settings(agent_id, settings, store?, options) do
    # Production path: AgentWorker starts the REPL as a sibling and passes its
    # via-tuple here. Standalone/test path: own a linked REPL as before.
    # Providers guard on is_pid(repl), so always store a concrete pid.
    repl =
      case Keyword.get(options, :repl) do
        nil ->
          {:ok, pid} =
            AgentRepl.start_link(
              agent_id: agent_id,
              permission_mode: settings.permission_mode,
              checkpoint?: store?
            )

          pid

        external ->
          resolve_repl!(external)
      end

    {:ok, restored} =
      if(store?,
        do: ConversationStore.load_with_context(Keyword.get(options, :agent_id, "agent-1")),
        else: {:ok, %{messages: [], input: [], context_provider: nil}}
      )

    # A conversation (re)started by its supervisor boots with an empty
    # subscriber set. Announce so Agents re-attaches terminal subscribers;
    # without this a restarted conversation streams to nobody until the next
    # request-path heal (snapshot/submit) happens to touch it.
    if store?, do: start_crash_reporter(agent_id)

    if Keyword.get(options, :register?, true),
      do: GenServer.cast(Brood.Server.Agents, {:conversation_started, agent_id, self()})

    # A (re)started conversation is at rest. If a crashed predecessor left a
    # running/compacting row behind, this transition also wakes a parent whose
    # standing goal is waiting on this child.
    publish_live_status(agent_id, settings, "idle")

    restored_inbox = Map.get(restored, :inbox, [])
    {restored_daemon, restored_non_daemon} = Enum.split_with(restored_inbox, &daemon_item?/1)

    {restored_steer, restored_user} =
      Enum.split_with(restored_non_daemon, &Inbox.steer_item?/1)

    # Stop: restore the queue for the badge / unqueue / a later live send,
    # but never drain it. Starting this process — daemon boot, a TUI
    # snapshot that demand-revives the agent, a supervisor restart — is
    # not permission to spend tokens on leftover work.

    {:ok,
     %{
       agent_id: agent_id,
       settings: settings,
       messages: restored.messages,
       input: restored.input,
       context_provider: restored.context_provider,
       context_model: Map.get(restored, :context_model),
       provider_session: Map.get(restored, :provider_session),
       repl: repl,
       inference: Keyword.get(options, :inference),
       manual_owner: Brood.Server.ManualTurns.controller!(),
       subscribers: MapSet.new(),
       observers: MapSet.new(),
       task: nil,
       submit_started_at: nil,
       # Response metrics span the whole run, including provider/tool rounds.
       turn_started_at: nil,
       turn_first_token_ms: nil,
       turn_output_tokens: 0,
       turn_usage_accounted?: false,
       # The last settled turn's speed. Kept out of `metadata` so later metadata
       # writes never re-journal it, and cleared when the next turn starts.
       turn_response_metrics: nil,
       compact_task: nil,
       compact_request: nil,
       overflow_compacted: false,
       inbox: restored_user,
       # Messages promoted out of the inbox by :steer. The provider's next
       # tool-break drain injects only this queue mid-run; the inbox proper
       # waits for the run to settle (or a later :steer).
       steer_queue: restored_steer,
       # Job notices and other daemon-origin wake-ups. Same journal as inbox,
       # different live lane: never queue_count, never inbox.queued, never
       # painted as something the user typed.
       daemon_inbox: restored_daemon,
       draft: "",
       reasoning: "",
       # One monotonic counter stamped on every live item as it first appears.
       # Without it the three live buckets (draft, reasoning, tool calls) reach
       # a reattaching client with no relative order, and the client can only
       # guess one - which rendered prose the model streamed BEFORE a tool call
       # underneath that call's card. Arrival order is data, not a render policy.
       # Prose already committed to the transcript from the draft buffer this
       # run. Providers that stream text and tool calls in one turn (claude_code)
       # report the concatenation of every text block as the run's final text,
       # so the part already durable is stripped from it instead of stored twice.
       committed_draft: "",
       # The prose a tool boundary just committed, so an explicit provider
       # `message.completed` reporting the same text is not stored twice.
       boundary_text: nil,
       live_seq: 0,
       draft_seq: nil,
       reasoning_seq: nil,
       # Tool calls that have started but not completed. They exist only as
       # live events until completion, so without this a client that opens (or
       # reopens) a conversation mid-call renders nothing and the turn looks
       # dead. Ordered by arrival; a completed call leaves here and enters the
       # durable transcript instead.
       live_tools: [],
       # Seeded from the defaults so every later update is a merge onto a
       # complete map: a partial provider report can never leave a key missing.
       metadata:
         default_metadata(settings)
         |> Map.merge(Map.get(restored, :metadata, %{}))
         |> restore_pending_question()
         |> restore_pending_secret()
         |> metadata_with_settings(settings)
         |> seed_baseline_if_unmeasured(settings),
       run_id: 0,
       # A single recovery retry may rebuild provider-native context after a
       # bad-request response. It is reset for each new user/inbox turn.
       recovery_attempt: false,
       todos: Todo.read(agent_id),
       # Per-turn accumulators for the live staleness nudge. `turn_start_todos`
       # snapshots the plan at the turn's start and `turn_tool_calls` counts the
       # settled tool calls in it, so the next turn's start can tell whether a
       # work-heavy turn left an unfinished plan untouched.
       turn_start_todos: Todo.read(agent_id),
       turn_tool_calls: 0,
       turn_question_raised?: false,
       turn_secret_raised?: false,
       turn_start_message_count: length(restored.messages),
       context_measurement_message_count: length(restored.messages),
       store?: store?,
       pending_manual_approvals: [],
       manual_approval_waiters: %{},
       # A standing goal that settled with `continue` while child subagents
       # were still running parks here instead of reprompting. Child settle
       # notices (and monitors on the children) resume it once none remain.
       goal_waiting_children?: false,
       published_status: "idle",
       settle_token: nil,
       goal_child_monitors: %{},
       goal_delivery_monitors: %{}
     }}
  end

  defp enqueue_message(
         state,
         sender,
         text,
         hops,
         attachments \\ [],
         lane \\ "inbox",
         submitted_at \\ nil
       ) do
    if daemon_sender?(sender) do
      enqueue_daemon(state, sender, text, hops, attachments)
    else
      enqueue_user_lane(state, sender, text, hops, attachments, lane, submitted_at)
    end
  end

  # Cast-path lane choice: the recipient decides from its own state, so the
  # sender never snapshots first. A running/compacting agent steers peers;
  # everyone else (including daemon senders) takes the enqueue path.
  defp deliver_inbound(state, sender, text, hops, attachments) do
    busy? = not is_nil(state.task) or not is_nil(state.compact_task)

    if busy? and not daemon_sender?(sender) and is_nil(Map.get(state, :manual_owner)) do
      steer_message(state, sender, text, hops, attachments)
    else
      enqueue_message(state, sender, text, hops, attachments, Inbox.delivery_lane(sender))
    end
  end

  defp take_queued_item(state, inbox_id) do
    cond do
      match = take_lane(state.inbox, inbox_id) ->
        {item, rest} = match
        {item, %{state | inbox: rest}}

      match = take_lane(state.steer_queue, inbox_id) ->
        {item, rest} = match
        {item, %{state | steer_queue: rest}}

      match = take_lane(daemon_inbox(state), inbox_id) ->
        {item, rest} = match
        {item, put_daemon_inbox(state, rest)}

      true ->
        :error
    end
  end

  defp take_lane(items, inbox_id) do
    case Enum.split_with(items, &(queued_item_id(&1) == inbox_id)) do
      {[item], rest} -> {item, rest}
      _ -> nil
    end
  end

  defp queued_item_id(%{id: id}) when is_binary(id), do: id
  defp queued_item_id(%{"id" => id}) when is_binary(id), do: id
  defp queued_item_id(_item), do: nil

  defp permute_inbox(inbox, order) do
    wanted = order |> Enum.filter(&is_binary/1) |> Enum.uniq()

    {selected, rest} =
      Enum.reduce(wanted, {[], inbox}, fn id, {taken, remaining} ->
        case take_lane(remaining, id) do
          {item, leftover} -> {taken ++ [item], leftover}
          nil -> {taken, remaining}
        end
      end)

    selected ++ rest
  end

  defp enqueue_user_lane(state, sender, text, hops, attachments, lane, submitted_at) do
    # Validate strict metadata BEFORE clearing pending questions or writing
    # inbox.enqueued to the durable journal so a rejected submission leaves
    # no ghost item behind.
    case reload_strict_settings(state) do
      {:error, reason} ->
        {:reply, {:error, AgentMetadata.format_error(reason)}, state}

      {:ok, state} ->
        now_iso = DateTime.utc_now() |> DateTime.to_iso8601()

        {text, mention_context, attachments} =
          resolve_user_mentions(state, sender, text, attachments)

        item =
          case Brood.Server.Attachments.normalize(attachments) do
            [] ->
              %{id: inbox_id(), sender: sender, text: text, hops: hops}

            normalized ->
              %{id: inbox_id(), sender: sender, text: text, hops: hops, attachments: normalized}
          end

        item = put_mention_context(item, %{mention_context: mention_context})
        manual? = is_pid(Map.get(state, :manual_owner))
        lane = if manual?, do: Inbox.delivery_lane(sender), else: lane
        item = Map.put(item, :lane, lane)
        item = Map.put_new(item, :at, now_iso)

        item =
          if is_integer(submitted_at),
            do: Map.put(item, :telemetry_submitted_at, submitted_at),
            else: item

        inbox_result =
          if state.store? do
            ConversationStore.append_inbox(
              Map.delete(item, :telemetry_submitted_at),
              state.agent_id
            )
          else
            :ok
          end

        case inbox_result do
          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}

          :ok ->
            state = if manual?, do: state, else: clear_pending_question(state, text)

            # Receipt is durable so the idle reaper makes the same decision after a
            # restart. This covers both terminal submits and inter-process sends,
            # including messages queued behind an active run.
            update_metadata_best_effort(
              state.agent_id,
              %{last_received_at: now_iso},
              "enqueue"
            )

            cond do
              manual? and lane == "steer" ->
                state = %{state | steer_queue: state.steer_queue ++ [item]}

                broadcast(state, %{
                  event: "inbox.steering",
                  steer_count: length(state.steer_queue),
                  queue_count: length(state.inbox),
                  message: inbox_message(item)
                })

                {:reply, {:ok, conversation(state)}, state}

              # A live turn or active compaction queues new work durably.
              manual? || state.compact_task || state.task ->
                state = %{state | inbox: state.inbox ++ [item]}

                broadcast(state, %{
                  event: "inbox.queued",
                  queue_count: length(state.inbox),
                  message: inbox_message(item)
                })

                {:reply, {:ok, conversation(state)}, state}

              true ->
                {_, state} = commit_inbox(state, [item])
                state = start_inference(state)
                {:reply, {:ok, conversation(state)}, state}
            end
        end
    end
  end

  # Same wake-up as a user enqueue (idle → commit + infer; busy → wait), but
  # the wait lane is `daemon_inbox`. Never `inbox.queued`, never queue_count.
  defp enqueue_daemon(state, sender, {:background_completions, jobs}, hops, _attachments) do
    acknowledged = ConversationStore.background_acknowledgements(state.agent_id)

    items =
      jobs
      |> Enum.reject(&MapSet.member?(acknowledged, &1.id))
      |> Enum.map(fn job ->
        %{id: job.id, sender: sender, text: "", hops: hops, lane: "daemon", completion: job}
      end)

    Enum.each(items, fn item ->
      if state.store?,
        do:
          append_store_best_effort(
            ConversationStore.append_inbox(item, state.agent_id),
            state.agent_id,
            "enqueue_daemon.completions"
          )
    end)

    state = put_daemon_inbox(state, daemon_inbox(state) ++ items)

    if Map.get(state, :manual_owner) || state.compact_task || state.task || items == [] do
      {:reply, {:ok, conversation(state)}, state}
    else
      state = drain_and_start(state)
      {:reply, {:ok, conversation(state)}, state}
    end
  end

  defp enqueue_daemon(state, sender, text, hops, attachments) do
    update_metadata_best_effort(
      state.agent_id,
      %{last_received_at: DateTime.utc_now() |> DateTime.to_iso8601()},
      "enqueue_daemon"
    )

    item =
      case Brood.Server.Attachments.normalize(attachments) do
        [] ->
          %{id: inbox_id(), sender: sender, text: text, hops: hops}

        normalized ->
          %{id: inbox_id(), sender: sender, text: text, hops: hops, attachments: normalized}
      end

    item = Map.put(item, :lane, "daemon")

    if state.store?,
      do:
        append_store_best_effort(
          ConversationStore.append_inbox(item, state.agent_id),
          state.agent_id,
          "enqueue_daemon"
        )

    if Map.get(state, :manual_owner) || state.compact_task || state.task do
      state = put_daemon_inbox(state, daemon_inbox(state) ++ [item])
      {:reply, {:ok, conversation(state)}, state}
    else
      {_, state} = commit_inbox(state, [item])
      state = start_inference(state)
      {:reply, {:ok, conversation(state)}, state}
    end
  end

  defp steer_message(%{manual_owner: pid} = state, sender, text, hops, attachments)
       when is_pid(pid),
       do: enqueue_message(state, sender, text, hops, attachments)

  defp steer_message(state, sender, text, hops, attachments) do
    state = clear_pending_question(state, text)

    # Steered messages are control input, not user inbox entries. Keep them
    # out of `inbox` so queue counts, editing, and queued-message UI remain
    # exclusively about messages waiting behind the active run.
    update_metadata_best_effort(
      state.agent_id,
      %{last_received_at: DateTime.utc_now() |> DateTime.to_iso8601()},
      "steer"
    )

    # Slice 2 (card 3695): a steer item is journaled on arrival with a durable
    # id, exactly like a queued message, BEFORE it mutates live state. Delivery
    # durability is therefore independent of the recipient's run-state — a peer
    # message to a RUNNING recipient is no longer an unjournaled steer item that
    # a crash would drop. The steer_queue lane is retained purely as a live
    # materialized view; the consumption policy (drain at the next model
    # boundary) is unchanged, and commit_inbox retires the entry via
    # append_inbox_message. This is what makes the slice-1 fold trivial.
    item =
      case Brood.Server.Attachments.normalize(attachments) do
        [] ->
          %{id: inbox_id(), sender: sender, text: text, hops: hops}

        normalized ->
          %{id: inbox_id(), sender: sender, text: text, hops: hops, attachments: normalized}
      end

    item = Map.put(item, :lane, "steer")

    if state.store?,
      do:
        append_store_best_effort(
          ConversationStore.append_inbox(item, state.agent_id),
          state.agent_id,
          "steer"
        )

    if state.compact_task || state.task do
      state = %{state | steer_queue: state.steer_queue ++ [item]}

      broadcast(state, %{
        event: "inbox.steering",
        steer_count: length(state.steer_queue),
        queue_count: length(state.inbox),
        message: inbox_message(item)
      })

      {:reply, {:ok, conversation(state)}, state}
    else
      {_, state} = commit_inbox(state, [item])
      state = start_inference(state)
      {:reply, {:ok, conversation(state)}, state}
    end
  end

  # Usage figures describe one provider's accounting of one turn. Providers do
  # not agree on which of them they report - claude_code reports cache reads,
  # anthropic reports none - so a plain Map.merge/2 lets a key the new provider
  # never emits survive the switch and be attributed to it. A live transcript
  # showed cached_input_tokens frozen at an xai value for 242 consecutive
  # claude_code turns. Usage is therefore dropped whenever the reporting
  # provider changes, so a missing figure reads as absent rather than as a
  # fabricated carry-over.
  defp merge_provider_metadata(current, incoming, provider),
    do: Usage.merge_provider_metadata(current, incoming, provider)

  defp merge_metadata_after_projection(state, incoming),
    do: Usage.merge_metadata_after_projection(state, incoming)

  defp projection_invalidated?(state), do: Usage.projection_invalidated?(state)

  defp account_usage(metadata, incoming), do: Usage.account_usage(metadata, incoming)

  defp strip_provider_context_limit(metadata), do: Usage.strip_provider_context_limit(metadata)

  defp run_started_at(state), do: Usage.run_started_at(state)

  defp begin_manual_turn(state, items, ref, permission) do
    {_, state} = commit_inbox(state, items)
    # A failed/partial write must not authorize any effect.
    case ConversationStore.strict_pending(state.agent_id) do
      {:ok, pending} ->
        if Brood.Server.ManualTurns.peers(pending) == [] do
          gate = Brood.Server.ManualTurns.inference(state.manual_owner, ref, permission)
          started = start_inference_task(%{state | inference: gate})
          {:reply, :prepared, %{started | inference: state.inference}}
        else
          {:stop, :unconfirmed_commit, :uncertain, state}
        end

      _ ->
        {:stop, :unconfirmed_commit, :uncertain, state}
    end
  end

  defp start_inference(state, opts \\ [])
  defp start_inference(%{manual_owner: pid} = state, _) when is_pid(pid), do: state

  defp start_inference(state, opts) do
    recovery? = Keyword.get(opts, :recovery, false)
    skip_auto_compact? = Keyword.get(opts, :skip_auto_compact, false)

    case reload_strict_settings(state) do
      {:ok, state} ->
        state =
          state
          |> count_woken_goal_turn()
          |> clear_goal_wait()
          |> Map.put(:recovery_attempt, recovery?)
          |> Map.put(:compact_request, if(recovery?, do: state.compact_request))
          |> Map.put(
            :overflow_compacted,
            if(recovery?, do: state.overflow_compacted, else: false)
          )
          |> maybe_clear_completed_todos(recovery?)

        if not skip_auto_compact? and auto_compact_needed?(state) and
             Compaction.needed?(state.messages) do
          start_compaction(state, resume: true, automatic?: true)
        else
          start_inference_task(state)
        end

      {:error, reason} ->
        fail_closed_metadata_error(state, reason)
    end
  end

  defp fail_closed_metadata_error(state, reason) do
    error = "refusing to run turn: #{AgentMetadata.format_error(reason)}"
    Logger.warning("Conversation #{state.agent_id} #{error}")
    publish_live_status(state.agent_id, state.settings, "idle")
    broadcast(state, %{event: "assistant.failed", error: error})
    %{state | task: nil}
  end

  defp start_inference_task(state) do
    owner = self()
    run_id = state.run_id

    # The unclaimed-identity notice is synthesized per dispatch and injected
    # into the provider payload only. It never enters state.messages, the
    # durable store, or a message.created broadcast, so it cannot be replayed
    # on later rounds, included in generated handoff context, counted by the
    # provider-session cursor, or rendered by a client.
    messages = projected_messages(state)
    notice = Identity.message_suffix(state.settings, state.agent_id)
    trailing = Identity.trailing_user_count(messages)

    # Did the previous turn do real work yet leave an unfinished plan untouched?
    # Computed from the accumulators before they are reset for this turn below.
    stale? = Todo.stale?(state.turn_start_todos, state.todos, state.turn_tool_calls)

    input =
      state
      |> provider_input()
      |> Identity.insert_before_trailing(Enum.map(notice, &input_item/1), trailing)
      |> Kernel.++(goal_input_suffix(state.settings))
      |> Kernel.++(stale_nudge_input_suffix(stale?))

    payload_messages =
      messages
      |> Identity.insert_before_trailing(notice, trailing)
      |> Kernel.++(goal_message_suffix(state.settings))
      |> Kernel.++(stale_nudge_message_suffix(stale?))

    if state.store? and compatible_provider_session?(state) do
      :ok = ConversationStore.clear_provider_session(state.agent_id)
    end

    # Publish before the task composes its prompt, so this agent's own roster
    # entry already reads running (after_callback would publish it too late).
    LiveStatus.put(state.agent_id, "running", state.settings[:parent_id])

    task =
      Task.Supervisor.async_nolink(Brood.Server.TaskSupervisor, fn ->
        # Provider streams capture worktree diffs from this process. Tag it
        # with the agent so a directory-scoped agent diffs its own project
        # rather than the daemon-global root.
        Process.put(:brood_agent_id, state.agent_id)
        Process.put(:brood_conversation, owner)

        infer(
          state.inference,
          payload_messages,
          input,
          state.repl,
          fn delta -> send(owner, {:assistant_delta, run_id, delta}) end,
          fn event -> deliver_tool_event(owner, run_id, event) end,
          fn -> safe_drain_inbox(owner) end,
          fn -> safe_end_of_round_halt?(owner) end,
          state.agent_id,
          state.settings,
          state.provider_session,
          context_report(state)
        )
      end)

    state = %{
      state
      | task:
          task
          |> Map.put(:provider, state.settings.provider)
          |> Map.put(:model, state.settings.model)
          |> Map.put(:started_at, DateTime.utc_now())
          |> Map.put(:request_input, input),
        provider_session: nil,
        draft: "",
        # Start of a new turn: snapshot plan and response accounting. These
        # clocks intentionally cover every provider and tool round until settle.
        turn_start_todos: state.todos,
        turn_tool_calls: 0,
        turn_question_raised?: false,
        turn_secret_raised?: false,
        turn_start_message_count: length(state.messages),
        context_measurement_message_count: length(state.messages),
        turn_started_at: System.monotonic_time(),
        turn_first_token_ms: nil,
        turn_output_tokens: 0,
        turn_usage_accounted?: false,
        turn_response_metrics: nil
    }

    # Runs the server starts on its own — inbox drains at settle, goal loops,
    # inter-agent sends — have no request/response pair telling the terminal a
    # generation is live. Without this event Esc, the watchdog, and the
    # queue-vs-send decision all think the agent is idle.
    broadcast(state, %{
      event: "run.started"
    })

    state
  end

  defp record_submit_first_token(state) do
    now = System.monotonic_time()

    if is_integer(state.submit_started_at) do
      :telemetry.execute(
        [:brood, :conversation, :first_token],
        %{duration: max(now - state.submit_started_at, 0)},
        %{
          agent_id: state.agent_id,
          provider: state.settings.provider,
          model: state.settings.model,
          run_id: state.run_id
        }
      )
    end

    first_token_ms =
      if is_nil(state.turn_first_token_ms) and is_integer(state.turn_started_at),
        do: native_duration_ms(state.turn_started_at, now),
        else: state.turn_first_token_ms

    %{state | submit_started_at: nil, turn_first_token_ms: first_token_ms}
  end

  defp native_duration_ms(started_at, finished_at) do
    max(finished_at - started_at, 0)
    |> System.convert_time_unit(:native, :millisecond)
  end

  defp accumulate_turn_output(state, metadata) do
    tokens = Map.get(metadata, :output_tokens, 0)
    tokens = if is_integer(tokens) and tokens >= 0, do: tokens, else: 0

    first_token_ms =
      case {state.turn_first_token_ms, Map.get(metadata, :ttft_ms)} do
        {nil, ttft} when is_integer(ttft) and ttft >= 0 -> ttft
        {current, _} -> current
      end

    %{
      state
      | turn_first_token_ms: first_token_ms,
        turn_output_tokens: state.turn_output_tokens + tokens
    }
  end

  defp valid_metric(metadata, key) do
    case Map.get(metadata, key) do
      value when is_integer(value) and value >= 0 -> value
      _ -> nil
    end
  end

  # A final round the loop already reported via `metadata.updated` settles with
  # `account_final_usage?: false`; its tokens are already in turn_output_tokens.
  defp turn_response_metrics(state, final_metadata, account_final_usage?) do
    now = System.monotonic_time()
    final_tokens = Map.get(final_metadata, :output_tokens, 0)

    final_tokens =
      if account_final_usage? != false and is_integer(final_tokens) and final_tokens >= 0,
        do: final_tokens,
        else: 0

    duration_ms =
      if is_integer(state.turn_started_at),
        do: native_duration_ms(state.turn_started_at, now),
        else: nil

    output_tokens = state.turn_output_tokens + final_tokens

    %{
      ttft_ms: state.turn_first_token_ms || valid_metric(final_metadata, :ttft_ms),
      duration_ms: duration_ms,
      output_tokens: output_tokens,
      output_tokens_per_sec:
        Brood.Server.Provider.Timing.tokens_per_second(output_tokens, duration_ms)
    }
  end

  # The inference task is supervised independently from its Conversation. If
  # the conversation dies while a provider round is still unwinding, a later
  # tool-break drain must not crash that orphaned task with :noproc.
  defp safe_drain_inbox(owner) do
    GenServer.call(owner, :drain_inbox)
  catch
    :exit, {:noproc, _} -> []
    :exit, {:normal, _} -> []
    :exit, {{:noproc, _}, _} -> []
  end

  defp deliver_tool_event(owner, run_id, event) do
    send(owner, {:tool_event, run_id, event})

    case event do
      %{event: "tool.completed", call_id: call_id} -> safe_tool_feedback(owner, call_id)
      _ -> :ok
    end
  end

  defp safe_tool_feedback(owner, call_id) do
    GenServer.call(owner, {:tool_feedback, call_id})
  catch
    :exit, _ -> nil
  end

  # The provider loop checks this after all calls in a tool round have settled.
  # Besides interactive questions, crossing the handoff threshold must stop the
  # loop before another provider request can overrun the context window.
  defp question_pending_state?(state) do
    is_map(state.metadata[:pending_question]) or is_map(state.metadata[:pending_secret])
  end

  defp turn_prompt_pending?(state) do
    (state.turn_question_raised? and is_map(state.metadata[:pending_question])) or
      (state.turn_secret_raised? and is_map(state.metadata[:pending_secret]))
  end

  defp safe_end_of_round_halt?(owner) do
    GenServer.call(owner, :halt_after_tool_round?)
  catch
    :exit, {:noproc, _} -> false
    :exit, {:normal, _} -> false
    :exit, {{:noproc, _}, _} -> false
  end

  defp goal_message_suffix(settings), do: Messages.goal_message_suffix(settings)

  defp goal_input_suffix(settings), do: Messages.goal_input_suffix(settings)

  defp stale_nudge_input_suffix(stale?), do: Messages.stale_nudge_input_suffix(stale?)
  defp stale_nudge_message_suffix(stale?), do: Messages.stale_nudge_message_suffix(stale?)

  defp settle_goal(state, :complete) do
    update_metadata_best_effort(
      state.agent_id,
      %{
        goal_status: "complete",
        goal_turns: state.settings.goal_turns
      },
      "settle_goal.complete"
    )

    state = refresh_settings(state)
    broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})
    note = %{role: "system", text: "Standing goal marked complete."}
    persist_system(state, note)
  end

  defp settle_goal(state, :continue) do
    cond do
      # Out of budget: pause now instead of parking, so a report-woken turn
      # can never run past Goal.max_turns() (continue_goal pauses here).
      (state.settings.goal_turns || 0) + 1 >= Goal.max_turns() ->
        continue_goal(clear_goal_wait(state))

      true ->
        # A message still being retried into this agent (e.g. a child report
        # deferred by backpressure) must land before a synthetic continuation.
        # This also covers recovery paths (child DOWN, Agents restart
        # reconciliation) that resolve children without Agents' ordering.
        inflight = inflight_deliveries(self())

        case LiveStatus.active_children(state.agent_id) do
          [] when inflight == [] ->
            continue_goal(clear_goal_wait(state))

          children ->
            state |> wait_for_goal_children(children) |> watch_goal_deliveries(inflight)
        end
    end
  end

  defp settle_goal(state, :missing) do
    update_metadata_best_effort(state.agent_id, %{goal_status: "paused"}, "settle_goal.missing")
    state = refresh_settings(state)
    broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})

    note = %{
      role: "system",
      text:
        "Standing goal paused: the assistant did not include a <goal-status> trailer. Use /goal resume to continue."
    }

    persist_system(state, note)
  end

  defp settle_goal(state, _), do: state

  # Park behind in-flight deliveries. The delivered message wakes this agent
  # through the inbox; a retry that gives up or is killed resolves via DOWN.
  defp watch_goal_deliveries(state, pids) do
    watched = Map.get(state, :goal_delivery_monitors, %{})

    watched =
      Enum.reduce(pids, watched, fn pid, acc ->
        if pid in Map.values(acc), do: acc, else: Map.put(acc, Process.monitor(pid), pid)
      end)

    state |> Map.put(:goal_waiting_children?, true) |> Map.put(:goal_delivery_monitors, watched)
  end

  # Apply a goal decision that ends or pauses the goal without starting a
  # turn, so queued work drained right after cannot erase it. A continuation
  # with budget left is skipped: the drained turn's own settle re-decides.
  defp settle_terminal_goal(state, decision) do
    terminal? =
      decision in [:complete, :missing] or
        (decision == :continue and (state.settings.goal_turns || 0) + 1 >= Goal.max_turns())

    if terminal? and Goal.active?(state.settings),
      do: settle_goal(state, decision),
      else: state
  end

  # Child subagents are still working: reprompting now would spend a goal turn
  # (and tokens) re-reading the same state. Stay at rest; the child's relayed
  # report wakes this agent normally, and a child that stops without one
  # (failure, cancel, empty reply, crash) is caught by :child_settled or by
  # the monitor armed here.
  #
  # Each awaited child is resolved only by its own :child_settled notice or
  # its DOWN, never by a registry rescan alone. Agents forwards the notice
  # after the child's report relay, so a child that already reads idle in the
  # registry but whose report is still in flight keeps the goal parked until
  # the report lands (which wakes this agent through the inbox instead).
  defp wait_for_goal_children(state, children) do
    already_waiting? = Map.get(state, :goal_waiting_children?, false)
    monitors = Map.get(state, :goal_child_monitors, %{})

    monitors =
      Enum.reduce(children, monitors, fn {id, pid}, acc ->
        if Enum.any?(acc, fn {_ref, {watched_id, _}} -> watched_id == id end),
          do: acc,
          else: Map.put(acc, Process.monitor(pid), {id, pid})
      end)

    state =
      state |> Map.put(:goal_waiting_children?, true) |> Map.put(:goal_child_monitors, monitors)

    if already_waiting? or children == [] do
      state
    else
      broadcast(state, %{
        event: "goal.waiting",
        goal: goal_snapshot(state.settings),
        children: Enum.map(children, &elem(&1, 0))
      })

      persist_system(state, %{
        role: "system",
        text: "Standing goal waiting on #{length(children)} active subagent(s) before continuing."
      })
    end
  end

  # A parked goal woken by inbound work (a child's report, a user message)
  # runs a goal turn without passing through continue_goal/1. Count it so a
  # spawn-and-continue loop still hits Goal.max_turns(); the next continue
  # then pauses at the budget as usual.
  defp count_woken_goal_turn(state) do
    if Map.get(state, :goal_waiting_children?, false) and Goal.active?(state.settings) do
      turns = (state.settings.goal_turns || 0) + 1
      update_metadata_best_effort(state.agent_id, %{goal_turns: turns}, "woken_goal_turn")
      state = refresh_settings(state)
      broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})
      state
    else
      state
    end
  end

  defp clear_goal_wait(state) do
    state
    |> Map.get(:goal_child_monitors, %{})
    |> Enum.each(fn {ref, _child} -> Process.demonitor(ref, [:flush]) end)

    state
    |> Map.get(:goal_delivery_monitors, %{})
    |> Enum.each(fn {ref, _pid} -> Process.demonitor(ref, [:flush]) end)

    state
    |> Map.put(:goal_waiting_children?, false)
    |> Map.put(:goal_child_monitors, %{})
    |> Map.put(:goal_delivery_monitors, %{})
  end

  # Whether a `continue` would reprompt now rather than park: no active child
  # and no message still being retried into this agent. Shared by the
  # post-turn compaction predicate so both paths agree.
  defp goal_ready_to_continue?(state) do
    LiveStatus.active_children(state.agent_id) == [] and inflight_deliveries(self()) == []
  end

  # An awaited child died. Its report relay may still sit unprocessed in
  # Agents' mailbox (cast before it died, so ahead of anything sent now), and
  # no retry is registered yet. Route the DOWN through Agents as a barrier: it
  # answers with :child_settled only after that relay is delivered or its
  # retry resolves. The entry stays awaited until then; an Agents restart
  # resolves it via :reconcile_goal_wait (the dead child reads inactive).
  defp goal_child_down(state, child_id) do
    case Process.whereis(Brood.Server.Agents) do
      pid when is_pid(pid) ->
        GenServer.cast(pid, {:child_down, child_id, self()})
        state

      nil ->
        state |> resolve_goal_child(child_id) |> maybe_resume_goal_wait()
    end
  end

  # Stop awaiting one child (its settle notice or DOWN arrived).
  defp resolve_goal_child(state, child_id) do
    {resolved, kept} =
      state
      |> Map.get(:goal_child_monitors, %{})
      |> Enum.split_with(fn {_ref, {id, _pid}} -> id == child_id end)

    Enum.each(resolved, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
    Map.put(state, :goal_child_monitors, Map.new(kept))
  end

  defp reconcile_goal_children(state) do
    state
    |> Map.get(:goal_child_monitors, %{})
    |> Enum.reject(fn {_ref, {id, pid}} ->
      LiveStatus.status(id, pid) in LiveStatus.active_statuses()
    end)
    # Same barrier as a DOWN: a report the child relayed before this cast may
    # still be queued behind it, so let Agents answer after that report.
    |> Enum.reduce(state, fn {_ref, {id, _pid}}, acc -> goal_child_down(acc, id) end)
  end

  # Re-evaluate a parked goal. Resume only when this agent is genuinely at
  # rest, every awaited child has reported settled, and no child is active.
  defp maybe_resume_goal_wait(state) do
    cond do
      not Map.get(state, :goal_waiting_children?, false) ->
        state

      not is_nil(state.task) or not is_nil(state.compact_task) ->
        state

      not Goal.active?(state.settings) ->
        clear_goal_wait(state)

      # Queued work arrived while parked (e.g. during a compaction): run it;
      # that turn's own settle re-decides the goal.
      pending_work?(state) ->
        drain_and_start(state)

      map_size(Map.get(state, :goal_child_monitors, %{})) > 0 ->
        state

      # A sibling retry may have already cast its message (queued ahead of
      # its own DOWN) and unregistered; wait for every watched delivery's DOWN.
      map_size(Map.get(state, :goal_delivery_monitors, %{})) > 0 ->
        state

      true ->
        state |> clear_goal_wait() |> settle_goal(:continue)
    end
  end

  # Publish this conversation's run status to the lock-free registry. A
  # subagent leaving running/compacting tells Agents, which forwards the
  # notice to the parent after any relay this same callback already cast, so
  # a waiting parent sees the child's report before deciding to continue.
  defp sync_live_status(state) when is_map(state) do
    status =
      cond do
        state.task -> "running"
        state.compact_task -> "compacting"
        true -> "idle"
      end

    parent_id = state.settings[:parent_id]
    LiveStatus.put(state.agent_id, status, parent_id)

    # The transition is derived from this process's own memory, not from the
    # ETS row's history, so a recreated (emptied) table can never swallow a
    # settle notice. Only subagents notify; a reparent reloads settings and
    # Agents itself tells the former parent. The token pairs this notice with
    # a report relay cast in the same callback (see Agents deferred relays).
    if status == "idle" and Map.get(state, :published_status) in LiveStatus.active_statuses() and
         is_binary(parent_id) do
      GenServer.cast(
        Brood.Server.Agents,
        {:child_settled, state.agent_id, Map.get(state, :settle_token)}
      )
    end

    state |> Map.put(:published_status, status) |> Map.put(:settle_token, nil)
  end

  defp publish_live_status(agent_id, settings, status) when is_binary(agent_id) do
    parent_id = if is_map(settings), do: settings[:parent_id]
    previous = LiveStatus.put(agent_id, status, parent_id)

    # Init only: a crashed predecessor's leftover active row signals the
    # transition (the parent's monitor on the old pid covers a lost table).
    if status == "idle" and previous in LiveStatus.active_statuses() and is_binary(parent_id) do
      GenServer.cast(Brood.Server.Agents, {:child_settled, agent_id})
    end

    :ok
  end

  defp publish_live_status(_agent_id, _settings, _status), do: :ok

  defp continue_goal(state) do
    turns = (state.settings.goal_turns || 0) + 1

    if turns >= Goal.max_turns() do
      update_metadata_best_effort(
        state.agent_id,
        %{goal_status: "paused", goal_turns: turns},
        "continue_goal.budget"
      )

      state = refresh_settings(state)
      broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})

      note = %{
        role: "system",
        text:
          "Standing goal paused: reached the #{Goal.max_turns()}-turn budget. Use /goal resume to continue."
      }

      persist_system(state, note)
    else
      update_metadata_best_effort(state.agent_id, %{goal_turns: turns}, "continue_goal")
      state = refresh_settings(state)
      broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})

      {_, state} =
        commit_inbox(state, [
          %{sender: "goal", text: Goal.continuation_prompt(state.settings.goal), hops: 8}
        ])

      start_inference(state)
    end
  end

  defp pause_goal(state, reason) do
    if Goal.active?(state.settings) do
      case update_metadata_best_effort(state.agent_id, %{goal_status: "paused"}, "pause_goal") do
        :ok ->
          state = state |> clear_goal_wait() |> refresh_settings()
          broadcast(state, %{event: "goal.updated", goal: goal_snapshot(state.settings)})

          note = %{
            role: "system",
            text: "Standing goal paused (#{reason}). Use /goal resume to continue."
          }

          persist_system(state, note)

        :error ->
          state
      end
    else
      clear_goal_wait(state)
    end
  end

  defp persist_system(state, message) do
    message = Map.put_new(message, :at, DateTime.utc_now() |> DateTime.to_iso8601())
    if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)
    state = %{state | messages: state.messages ++ [message]}
    broadcast(state, %{event: "message.created", message: message})
    state
  end

  defp goal_snapshot(settings), do: Messages.goal_snapshot(settings)

  # Settle-time drain: exactly one pending message per turn, steered first,
  # in arrival order. Draining the whole queue at once collapses distinct
  # user intents into a single turn; delivering one message per settle gives
  # each queued message its own full response, and the settle path naturally
  # delivers the next one when this turn completes.
  defp drain_inbox(state) do
    acknowledged =
      if Enum.any?(daemon_inbox(state), &(Map.get(&1, :completion) != nil)),
        do: ConversationStore.background_acknowledgements(state.agent_id),
        else: MapSet.new()

    state =
      put_daemon_inbox(
        state,
        Enum.reject(daemon_inbox(state), fn item ->
          Map.get(item, :completion) != nil and MapSet.member?(acknowledged, item.id)
        end)
      )

    cond do
      state.steer_queue != [] ->
        [head | rest] = state.steer_queue
        commit_inbox(%{state | steer_queue: rest}, [head])

      state.inbox != [] ->
        [head | rest] = state.inbox
        commit_inbox(%{state | inbox: rest}, [head])

      daemon_inbox(state) != [] ->
        [head | _] = items = daemon_inbox(state)
        {structured, legacy} = Enum.split_with(items, &(Map.get(&1, :completion) != nil))
        texts = Enum.map(legacy, & &1.text)

        texts =
          if structured == [],
            do: texts,
            else:
              texts ++
                [Brood.Server.BackgroundJobs.notice_text(Enum.map(structured, & &1.completion))]

        text = Enum.join(texts, "\n\n")

        text =
          if String.length(text) > 8_000,
            do:
              String.slice(text, 0, 7_900) <>
                "\n… (notice truncated; use Brood.background_jobs/0)",
            else: text

        item = %{head | text: text} |> Map.put(:completion_ids, Enum.map(items, & &1.id))
        commit_inbox(put_daemon_inbox(state, []), [item])

      true ->
        {[], state}
    end
  end

  defp commit_inbox(state, inbox) do
    state = flush_reasoning(state)
    now_iso = DateTime.utc_now() |> DateTime.to_iso8601()

    messages =
      Enum.map(inbox, fn item ->
        item |> Inbox.to_message() |> Map.put_new(:at, now_iso)
      end)

    submitted_at = Enum.find_value(inbox, &Map.get(&1, :telemetry_submitted_at))
    if inbox != [], do: AgentRepl.set_hops(state.repl, inbox |> Enum.map(& &1.hops) |> Enum.min())

    if state.store? do
      Enum.zip(inbox, messages)
      |> Enum.each(fn {item, message} ->
        case Map.get(item, :id) do
          id when is_binary(id) ->
            result =
              ConversationStore.append_inbox_message(
                message,
                Map.get(item, :completion_ids, [id]),
                state.agent_id
              )

            if Map.get(state, :manual_owner), do: :ok = result
            result

          _ ->
            ConversationStore.append_message(message, state.agent_id)
        end
      end)
    end

    state = %{
      state
      | messages: state.messages ++ messages,
        input: state.input ++ Enum.map(messages, &input_item/1),
        submit_started_at: submitted_at
    }

    # Clear transient queued rows before publishing their durable counterparts.
    # This lets clients replace the queued display without briefly rendering it
    # twice. A steer-queue drain leaves the inbox proper intact, so the event
    # carries what is still pending for clients to re-render.
    if inbox != [],
      do:
        broadcast(state, %{
          event: "inbox.drained",
          queue_count: length(state.inbox),
          queued_messages: Enum.map(state.inbox, &inbox_message/1)
        })

    Enum.each(messages, &broadcast(state, %{event: "message.created", message: &1}))
    {messages, state}
  end

  defp inbox_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  # When a run stops — a cancel, or a model/settings switch that restarts the
  # turn — steered-but-undelivered messages fall back into the user inbox.
  # Since slice 2 (card 3695) every steer item is journaled on arrival with an
  # `:id`, so this fold is trivial: the items already have durable
  # `inbox.enqueued` backing and are carried across unchanged. This clause is
  # retained only as a defensive promoter for any legacy id-less item that a
  # hot-reload may leave on `steer_queue`: assign an id and journal
  # `inbox.enqueued` in the exact shape `enqueue` writes, so disk == memory and
  # `commit_inbox` later retires it via `append_inbox_message`.
  defp fold_steer_into_inbox(state, items) do
    Enum.map(items, fn item ->
      case Map.get(item, :id) do
        id when is_binary(id) ->
          item

        _ ->
          promoted = Map.put(item, :id, inbox_id())
          if state.store?, do: :ok = ConversationStore.append_inbox(promoted, state.agent_id)
          promoted
      end
    end)
  end

  defp inbox_message(item), do: Map.put(Inbox.to_message(item), :id, item.id)

  # Daemon-origin traffic (job notices today) must not share the user inbox:
  # that lane is the terminal QUEUE, unqueue, and "what I typed while it ran".
  # A background sender in `inbox` is how a job finish becomes a You-row and a
  # queued user message. Keep this allow-list tight; new daemon senders add a
  # clause here, not a new special case in the TUI.
  defp daemon_sender?(sender), do: Inbox.daemon_sender?(sender)
  defp daemon_item?(item), do: Inbox.daemon_item?(item)
  defp steer_item?(item), do: Inbox.steer_item?(item)

  # Hot-reload: live conversations started before this field existed have no
  # key. Map.get/Map.put so a `|` update cannot KeyError mid-turn.
  defp daemon_inbox(state), do: Map.get(state, :daemon_inbox, [])
  defp put_daemon_inbox(state, items), do: Map.put(state, :daemon_inbox, items)

  defp pending_work?(state) do
    Inbox.pending?(state.inbox, state.steer_queue, daemon_inbox(state))
  end

  defp automatic_compact_focus(state, settings, goal_continuing?) do
    queued_focus =
      (state.steer_queue ++ state.inbox ++ daemon_inbox(state))
      |> Enum.find_value(fn item ->
        case Map.get(item, :text) do
          text when is_binary(text) ->
            trimmed = String.trim(text)
            if trimmed != "", do: trimmed, else: nil

          _ ->
            nil
        end
      end)

    cond do
      is_binary(queued_focus) ->
        queued_focus

      goal_continuing? and is_binary(settings.goal) and String.trim(settings.goal) != "" ->
        "Continue the standing goal: " <> String.trim(settings.goal)

      true ->
        nil
    end
  end

  # Slice 2 (card 3695): the at-rest invariant. Whenever the agent is idle
  # (no inference or projection-rewrite task), the live delivery backlog
  # (inbox + steer_queue + daemon_inbox) MUST be exactly reproducible by
  # replaying its own journal: every live item has a durable `inbox.enqueued`
  # and nothing durable is missing. Journaling steer on arrival keeps this true
  # through steer, cancel, and settle, which makes queue_count a projection of
  # the journal rather than a trusted live count. In dev/test a divergence is a
  # bug and raises loudly; in prod it must never crash a live agent, so it logs
  # and self-heals by rebuilding the lanes from the journal.
  defp enforce_at_rest(%{task: nil, compact_task: nil, store?: true} = state) do
    live = state.inbox ++ state.steer_queue ++ daemon_inbox(state)
    live_ids = live |> Enum.map(&Map.get(&1, :id)) |> Enum.reject(&is_nil/1) |> MapSet.new()
    journal = ConversationStore.journaled_inbox(state.agent_id)
    journal_ids = journal |> Enum.map(&Map.get(&1, :id)) |> Enum.reject(&is_nil/1) |> MapSet.new()

    if live_ids == journal_ids do
      state
    else
      diag = %{
        agent_id: state.agent_id,
        live_only: MapSet.difference(live_ids, journal_ids) |> MapSet.to_list(),
        journal_only: MapSet.difference(journal_ids, live_ids) |> MapSet.to_list()
      }

      if Application.get_env(:brood_server, :environment) in [:test, :dev] do
        raise "at-rest inbox invariant violated: #{inspect(diag)}"
      else
        Logger.error(
          "at-rest inbox invariant violated, self-healing from journal: #{inspect(diag)}"
        )

        heal_inbox_from_journal(state, journal)
      end
    end
  end

  defp enforce_at_rest(state), do: state

  # Rebuild every semantic lane from the journal. Peer traffic remains steer
  # traffic even when the production self-heal runs while the agent is idle.
  defp heal_inbox_from_journal(state, journal) do
    {daemon, non_daemon} = Enum.split_with(journal, &daemon_item?/1)
    {steer, user} = Enum.split_with(non_daemon, &steer_item?/1)
    %{state | inbox: user, steer_queue: steer} |> put_daemon_inbox(daemon)
  end

  # Job notices exist to wake an idle owner. After cancel the user inbox still
  # waits in QUEUE, but a daemon-only backlog would otherwise sit forever
  # because it is invisible there.
  defp drain_and_start(%{manual_owner: pid} = state) when is_pid(pid), do: state

  defp drain_and_start(state) do
    case drain_inbox(state) do
      {[], state} -> state
      {_, state} -> start_inference(state)
    end
  end

  defp maybe_wake_daemon(%{task: task} = state) when not is_nil(task), do: state
  defp maybe_wake_daemon(%{compact_task: task} = state) when not is_nil(task), do: state

  defp maybe_wake_daemon(state) do
    if state.inbox == [] and daemon_inbox(state) != [] do
      drain_and_start(state)
    else
      state
    end
  end

  # Native Responses items are opaque provider continuations. The durable
  # transcript is always the fallback boundary; use an opaque continuation only
  # for the provider that produced it.
  defp compatible_provider_session?(state), do: Messages.compatible_provider_session?(state)

  defp stored_provider_session_valid?(state), do: Messages.stored_provider_session_valid?(state)

  defp invalidate_provider_session(%{task: %{provider: provider}} = state)
       when provider in ["claude_code", "antigravity", "codex"] do
    if state.store?, do: :ok = ConversationStore.clear_provider_session(state.agent_id)

    %{
      state
      | provider_session: nil,
        input: [],
        context_provider: nil,
        context_model: nil
    }
  end

  defp invalidate_provider_session(state), do: state

  defp provider_input(state), do: Messages.provider_input(state)

  defp replayable(messages), do: Messages.replayable(messages)

  # Read legacy stored projections so pre-handoff transcripts still replay.
  defp projected_messages(state), do: Messages.projected_messages(state)

  # Public pure entry point — kept on Conversation for existing callers/tests.
  def projected_context(messages, projection),
    do: Projection.projected_context(messages, projection)

  # Token figure for the context bar: the projection is what the next run
  # actually sends, so the bar must rate that, not the full journal.
  defp projected_tokens(state), do: Usage.projected_tokens(state)

  # tool.started reconciles a call's forming entry
  # tool.started reconciles a call's forming entry with the id its execution
  # carries. The two need not agree: a provider streams argument deltas keyed by
  # a placeholder id before the real call id is known (chat_completions uses
  # "streaming"), or keys them off a different namespace than the tool_use id
  # the start/completion carry. If tool.started simply upserted its own id it
  # would leave the forming entry stranded — and because drop_live_tool removes
  # only the completed id, that orphan survives every later snapshot as a
  # perpetual in-flight (⏳) row beside the call's own settled (✅) row. This is
  # the shared upstream cause of the ✅/⏳ duplication both the TUI and Telegram
  # exhibited; both clients reconcile the same id churn in place, so the server
  # must heal it once here for every surface.
  defp start_live_tool(state, call_id, event) do
    {live_tools, live_seq} =
      Live.start_tool(state.live_tools, state.live_seq, call_id, event)

    %{state | live_tools: live_tools, live_seq: live_seq}
  end

  defp upsert_live_tool(state, call_id, event, update) do
    {live_tools, live_seq} =
      Live.upsert_tool(state.live_tools, state.live_seq, call_id, event, update)

    %{state | live_tools: live_tools, live_seq: live_seq}
  end

  defp stamp_live_start(state, buffer, seq_key) do
    {buffer_seq, live_seq} =
      Live.stamp_start(Map.get(state, buffer), Map.get(state, seq_key), state.live_seq)

    state
    |> Map.put(seq_key, buffer_seq)
    |> Map.put(:live_seq, live_seq)
  end

  defp drop_live_tool(state, call_id),
    do: %{state | live_tools: Live.drop_tool(state.live_tools, call_id)}

  # Assistant prose that precedes a tool call is a settled message the moment
  # the call begins. Providers that emit `message.completed` say so explicitly;
  # claude_code does not, and its text lived in the draft buffer until the run
  # ended - which appended it to the transcript AFTER every tool row of the
  # turn. Live rendering hid this (the deltas arrive in order), so it only
  # surfaced on reattach, where the durable order is the only order there is.
  defp flush_draft(%{draft: draft} = state) when is_binary(draft) do
    if String.trim(draft) == "" do
      # Repeated tool-call fragments flush an already-empty draft. Keep the
      # previous boundary marker until new visible prose arrives so the round's
      # later message.completed event cannot persist that prose a second time.
      %{state | draft: "", draft_seq: nil}
    else
      message = %{role: "assistant", text: draft}
      if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)
      # Same event the explicit providers use: subscribers already rendered
      # these deltas and only need to know the row settled here.
      broadcast(state, %{event: "message.completed", text: draft})

      %{
        state
        | messages: state.messages ++ [message],
          draft: "",
          draft_seq: nil,
          committed_draft: state.committed_draft <> draft,
          boundary_text: draft
      }
    end
  end

  defp flush_draft(state), do: state

  # Whether an incoming `message.completed` is only re-reporting the prose the
  # tool boundary just committed. Compared trimmed: the provider's round text
  # and the concatenated deltas describe the same prose but need not agree on
  # trailing whitespace.
  defp settled_at_boundary?(%{boundary_text: settled}, text),
    do: Live.settled_at_boundary?(settled, text)

  defp settled_at_boundary?(_state, _text), do: false

  # A tool boundary closes both live text buffers, reasoning first: that is the
  # order they were produced in.
  defp flush_live_text(state), do: state |> flush_reasoning() |> flush_draft()

  # The run's final text repeats prose already committed at a tool boundary.
  # Drop that exact prefix rather than storing the same sentences twice.
  defp strip_committed_draft(text, committed), do: Live.strip_committed(text, committed)

  defp flush_reasoning(%{reasoning: buffer} = state) when is_binary(buffer) do
    if String.trim(buffer) == "" do
      %{state | reasoning: ""}
    else
      message = %{role: "reasoning", text: buffer}
      if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)
      # No message.created broadcast: subscribers already rendered these deltas
      # live, and the snapshot carries the row for anyone who reconnects.
      %{state | messages: state.messages ++ [message], reasoning: ""}
    end
  end

  defp flush_reasoning(state), do: state

  # An empty diff is simply absent: transcripts stay compact, and a reload of an
  # older entry that never carried one takes the identical path.
  defp put_diff(message, [_ | _] = diff), do: Map.put(message, :diff, diff)
  defp put_diff(message, _diff), do: message

  defp put_thought_signature(message, sig) when is_binary(sig) and sig != "",
    do: Map.put(message, :thought_signature, sig)

  defp put_thought_signature(message, _sig), do: message

  defp put_tool_attachments(message, %{attachments: [_ | _] = attachments}),
    do: Map.put(message, :attachments, Brood.Server.Attachments.normalize(attachments))

  defp put_tool_attachments(message, _event), do: message

  # Context usage has exactly one authority: the provider's measured usage
  # while its native continuation is intact, and the in-memory transcript's
  # estimate the moment we fall back to replaying it. Every transition that
  # invalidates the native context resyncs through here, so the number on
  # screen always describes the context the next run will actually send.
  defp resync_context_usage(state) do
    metadata = Usage.resync_metadata(state)

    if state.store?, do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)
    state = %{state | metadata: metadata}

    broadcast(state, %{
      event: "metadata.updated",
      metadata: metadata,
      context: context_summary(state)
    })

    state
  end

  # A cancelled run's partial reply already streamed to the user; dropping it
  # would make the durable transcript (and the model's replayed context)
  # disagree with what they watched happen.
  # An interrupted call is still something the user watched happen. Dropping it
  # from live_tools without a stored row makes the next snapshot (and every
  # re-entry) look as if the tool never existed. Persist a cancelled tombstone
  # so the transcript, the replayed context, and the TUI all agree.
  defp persist_cancelled_tools(%{live_tools: []} = state), do: state

  defp persist_cancelled_tools(state) do
    Enum.reduce(state.live_tools, %{state | live_tools: []}, fn live, acc ->
      message = Live.cancelled_tool_message(live)

      if acc.store?, do: :ok = ConversationStore.append_message(message, acc.agent_id)

      broadcast(acc, %{
        event: "tool.completed",
        tool: live.tool,
        call_id: live.call_id,
        code: live.code,
        description: live.description,
        status: "cancelled",
        output: message.output
      })

      %{acc | messages: acc.messages ++ [message]}
    end)
  end

  defp persist_cancelled_draft(%{draft: draft} = state) do
    if String.trim(draft) == "" do
      %{state | draft: ""}
    else
      message = %{role: "assistant", text: draft}
      if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)
      # No message.created broadcast: subscribers already rendered the deltas.
      %{state | messages: state.messages ++ [message], draft: ""}
    end
  end

  defp infer(
         nil,
         messages,
         input,
         repl,
         on_delta,
         on_tool,
         on_inbox,
         halt?,
         agent_id,
         settings,
         provider_session,
         context
       ) do
    case Application.get_env(:brood_server, :default_inference) do
      nil ->
        Router.complete(settings.provider, input, repl, on_delta, on_tool, on_inbox,
          halt?: halt?,
          agent_id: agent_id,
          role: AgentMetadata.role(settings),
          agent_name: settings[:name],
          channel: settings[:channel_owner],
          soul: Soul.read(agent_id),
          skills: Skill.index_for(agent_id),
          mcp: Brood.Server.MCP.registry(),
          provider: settings.provider,
          model: settings.model,
          effort: settings.effort,
          service_tier: settings.service_tier,
          fast_mode: settings.fast_mode,
          orchestrator: Map.get(settings, :orchestrator, false),
          provider_session: provider_session,
          context: context,
          inject_runtime_context: true,
          authorization_context: PermissionContext.snapshot(agent_id, messages),
          conversation: Process.get(:brood_conversation)
        )

      fun when is_function(fun, 2) ->
        fun.(messages, settings)

      fun when is_function(fun, 1) ->
        fun.(messages)

      :forbidden ->
        raise "Live inference is disabled in test. Mock inference for agent #{inspect(agent_id)} (#{settings.provider}/#{settings.model})."
    end
  end

  defp infer(
         inference,
         messages,
         _input,
         _repl,
         _on_delta,
         _on_tool,
         _on_inbox,
         _halt?,
         _agent_id,
         _settings,
         _provider_session,
         _context
       )
       when is_function(inference, 1),
       do: inference.(messages)

  # Test seam for tool-break behavior: a 2-arity inference also receives the
  # on_inbox drain callback the real providers call at settled tool calls.
  defp infer(
         inference,
         messages,
         _input,
         _repl,
         _on_delta,
         _on_tool,
         on_inbox,
         _halt?,
         _agent_id,
         _settings,
         _provider_session,
         _context
       )
       when is_function(inference, 2),
       do: inference.(messages, on_inbox)

  # Test seam for live-turn behavior: a 3-arity inference also receives the
  # streaming callbacks the real providers drive, so a test can emit assistant
  # deltas and tool lifecycle events exactly as a provider would.
  defp infer(
         inference,
         messages,
         _input,
         _repl,
         on_delta,
         on_tool,
         _on_inbox,
         _halt?,
         _agent_id,
         _settings,
         _provider_session,
         _context
       )
       when is_function(inference, 3),
       do: inference.(messages, on_delta, on_tool)

  # Test seam for provider-loop boundaries: a 4-arity inference can emit tool
  # events and ask whether the server would stop before another provider round.
  defp infer(
         inference,
         messages,
         _input,
         _repl,
         on_delta,
         on_tool,
         _on_inbox,
         halt?,
         _agent_id,
         _settings,
         _provider_session,
         _context
       )
       when is_function(inference, 4),
       do: inference.(messages, on_delta, on_tool, halt?)

  # Failed runs are committed to the transcript so the model (and the user) can
  # see that an attempt happened and why it died, instead of it silently vanishing.
  defp fail_run(%{manual_owner: pid} = state, reason) when is_pid(pid),
    do: persist_failure(state, reason)

  # Reactive context-overflow recovery runs before generic 400 recovery so a
  # prompt-too-long rejection immediately compacts in-place and retries once.
  defp fail_run(%{overflow_compacted: false} = state, reason) when is_binary(reason) do
    cond do
      Compaction.context_overflow?(reason) and Compaction.needed?(state.messages) ->
        if state.store?, do: :ok = ConversationStore.clear_provider_session(state.agent_id)

        :telemetry.execute(
          [:brood, :compaction, :overflow_recovery],
          %{count: 1},
          %{agent_id: state.agent_id}
        )

        state = %{
          state
          | task: nil,
            draft: "",
            committed_draft: "",
            boundary_text: nil,
            live_tools: [],
            input: [],
            provider_session: nil,
            context_provider: nil,
            context_model: nil,
            reasoning: "",
            overflow_compacted: true,
            turn_question_raised?: false,
            turn_secret_raised?: false
        }

        mid_turn? =
          case List.last(replayable(state.messages)) do
            %{role: "user"} = msg -> Compaction.summary_row?(msg)
            _ -> true
          end

        start_compaction(state,
          resume: true,
          mid_turn?: mid_turn?,
          automatic?: true,
          reason: "context_overflow",
          overflow_reason: reason
        )

      not state.recovery_attempt and (bad_request?(reason) or stale_provider_session?(reason)) ->
        # Provider-native response items and CLI sessions are an optimization, not
        # durable truth. A 400 or missing CLI session ("conversation ... not found")
        # can happen after a model switch, interrupted tool round, or daemon restart.
        # Retry once from the canonical transcript before surfacing the failure.
        if state.store?, do: :ok = ConversationStore.clear_provider_session(state.agent_id)

        state = %{
          state
          | task: nil,
            draft: "",
            live_tools: [],
            input: [],
            provider_session: nil,
            context_provider: nil,
            context_model: nil,
            reasoning: "",
            turn_question_raised?: false,
            turn_secret_raised?: false
        }

        start_inference(state, recovery: true)

      true ->
        persist_failure(state, reason)
    end
  end

  defp fail_run(%{recovery_attempt: false} = state, reason) when is_binary(reason) do
    if bad_request?(reason) or stale_provider_session?(reason) do
      if state.store?, do: :ok = ConversationStore.clear_provider_session(state.agent_id)

      state = %{
        state
        | task: nil,
          draft: "",
          live_tools: [],
          input: [],
          provider_session: nil,
          context_provider: nil,
          context_model: nil,
          reasoning: "",
          turn_question_raised?: false,
          turn_secret_raised?: false
      }

      start_inference(state, recovery: true)
    else
      persist_failure(state, reason)
    end
  end

  defp fail_run(state, reason), do: persist_failure(state, reason)

  defp persist_failure(state, reason) do
    state = flush_reasoning(state)
    message = %{role: "system", text: "The assistant run failed before completing: #{reason}"}
    if state.store?, do: :ok = ConversationStore.append_message(message, state.agent_id)

    state = %{
      state
      | messages: state.messages ++ [message],
        task: nil,
        submit_started_at: nil,
        draft: "",
        live_tools: [],
        turn_question_raised?: false,
        turn_secret_raised?: false
    }

    broadcast(state, %{event: "message.created", message: message})
    broadcast(state, %{event: "assistant.failed", error: reason})

    if pending_work?(state),
      do: drain_and_start(state),
      else: state
  end

  defp bad_request?(reason), do: String.contains?(reason, "HTTP 400")

  defp stale_provider_session?(reason) when is_binary(reason) do
    Regex.match?(~r/conversation\s+"[^"]+"\s+not found/i, reason) or
      Regex.match?(~r/codex\s+thread\s+[^\s]+\s+not found/i, reason) or
      Regex.match?(~r/no\s+rollout\s+found\s+for\s+thread/i, reason) or
      String.contains?(reason, "No conversation found with session ID") or
      String.contains?(reason, "No saved session found")
  end

  # This process is deliberately unlinked from the conversation. It observes
  # every exit, including :kill and linked-process failures for which a GenServer
  # terminate callback cannot run, and journals abnormal reasons before exiting.
  defp resolve_repl!(pid) when is_pid(pid), do: pid

  defp resolve_repl!(name) do
    case GenServer.whereis(name) do
      pid when is_pid(pid) -> pid
      nil -> raise "agent REPL is not running: " <> inspect(name)
    end
  end

  defp start_crash_reporter(agent_id) do
    conversation = self()

    spawn(fn ->
      monitor = Process.monitor(conversation)

      receive do
        {:DOWN, ^monitor, :process, ^conversation, reason} ->
          unless normal_exit?(reason) do
            reason = reason |> Exception.format_exit() |> String.slice(0, 16_384)
            _ = ConversationStore.append_crash(agent_id, inspect(conversation), reason)
            # Live channels (terminal, Telegram) must hear about the crash,
            # not just the durable transcript: a silent crash looks like the
            # agent simply stopped replying.
            GenServer.cast(Brood.Server.Agents, {:conversation_crashed, agent_id, reason})
          end
      end
    end)
  end

  defp normal_exit?(:normal), do: true
  defp normal_exit?(:shutdown), do: true
  defp normal_exit?({:shutdown, _reason}), do: true
  defp normal_exit?(_reason), do: false

  # The todo list is a plain file the agent edits during evals (todo_path in
  # its bindings); the harness re-reads it at settled tool calls and projects
  # changes to the terminal. TODO.md never round-trips through the provider.
  # Any inbound message answers (or supersedes) an open clarifying question:
  # free text is a valid answer, so the pending state must not linger and
  # re-prompt surfaces after the user has already replied.
  defp clear_pending_question(%{metadata: %{pending_question: _pending}} = state, _answer) do
    metadata = Map.delete(state.metadata, :pending_question)
    if state.store?, do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)
    state = %{state | metadata: metadata, turn_question_raised?: false}
    broadcast(state, %{event: "question.cleared"})
    state
  end

  defp clear_pending_question(state, _answer), do: state

  # Restored metadata crossed the JSON boundary, so the payload carries
  # string keys; interactive surfaces and the halt check expect the same
  # atom-keyed shape a live ask produces. An invalid stored payload drops.
  defp restore_pending_question(metadata) do
    case Map.fetch(metadata, :pending_question) do
      {:ok, stored} ->
        case Question.restore(stored) do
          nil -> Map.delete(metadata, :pending_question)
          payload -> Map.put(metadata, :pending_question, payload)
        end

      :error ->
        metadata
    end
  end

  defp restore_pending_secret(metadata) do
    case Map.fetch(metadata, :pending_secret) do
      {:ok, stored} ->
        case SecretRequest.restore(stored) do
          nil -> Map.delete(metadata, :pending_secret)
          payload -> Map.put(metadata, :pending_secret, payload)
        end

      :error ->
        metadata
    end
  end

  defp pending_secret(state) do
    case state.metadata[:pending_secret] do
      %{name: name} = payload when is_binary(name) -> payload
      _ -> nil
    end
  end

  defp clear_pending_secret(state) do
    case pending_secret(state) do
      nil ->
        state

      _payload ->
        metadata = Map.delete(state.metadata, :pending_secret)
        if state.store?, do: :ok = ConversationStore.append_metadata(metadata, state.agent_id)
        state = %{state | metadata: metadata, turn_secret_raised?: false}
        broadcast(state, %{event: "secret.cleared"})
        state
    end
  end

  defp refresh_todos(state) do
    todos = Todo.read(state.agent_id)

    if todos == state.todos do
      state
    else
      state = %{state | todos: todos}
      broadcast(state, %{event: "todos.updated", todos: todos})
      state
    end
  end

  defp stop_task(nil), do: :ok
  defp stop_task(task), do: Task.shutdown(task, :brutal_kill)

  defp attach_listener(state, subscriber, kind) do
    known? =
      MapSet.member?(state.subscribers, subscriber) or
        MapSet.member?(state.observers, subscriber)

    unless known?, do: Process.monitor(subscriber)

    case kind do
      :session ->
        %{
          state
          | subscribers: MapSet.put(state.subscribers, subscriber),
            observers: MapSet.delete(state.observers, subscriber)
        }

      :observer ->
        %{
          state
          | subscribers: MapSet.delete(state.subscribers, subscriber),
            observers: MapSet.put(state.observers, subscriber)
        }
    end
  end

  defp broadcast(state, event) do
    event = Map.put(event, :agent_id, state.agent_id)
    Enum.each(state.subscribers, &send(&1, {:conversation_event, event}))
    Enum.each(state.observers, &send(&1, {:conversation_event, event}))
  end

  defp pending_manual_approvals(state), do: Map.get(state, :pending_manual_approvals, [])

  defp manual_approval_waiters(state), do: Map.get(state, :manual_approval_waiters, %{})

  defp put_manual_approvals(state, queue, waiters) do
    state
    |> Map.put(:pending_manual_approvals, queue)
    |> Map.put(:manual_approval_waiters, waiters)
  end

  defp manual_approval_payload(call_id, payload) do
    %{
      call_id: call_id,
      tool: Map.get(payload, :tool) || Map.get(payload, "tool") || "elixir_repl",
      description: Map.get(payload, :description) || Map.get(payload, "description") || "",
      source: Map.get(payload, :source) || Map.get(payload, "source") || "",
      reason: Map.get(payload, :reason) || Map.get(payload, "reason")
    }
  end

  defp enqueue_manual_approval(state, call_id, payload, waiter) do
    Process.monitor(waiter)
    entry = manual_approval_payload(call_id, payload)
    queue = pending_manual_approvals(state)

    queue =
      if Enum.any?(queue, &(&1.call_id == call_id)),
        do: queue,
        else: queue ++ [entry]

    waiters =
      Map.update(
        manual_approval_waiters(state),
        call_id,
        MapSet.new([waiter]),
        &MapSet.put(&1, waiter)
      )

    state = put_manual_approvals(state, queue, waiters)
    broadcast(state, Map.put(entry, :event, "manual_approval.pending"))
    state
  end

  defp settle_manual_approval(state, call_id, decision) do
    waiters = Map.get(manual_approval_waiters(state), call_id, MapSet.new())
    Enum.each(waiters, &send(&1, {:manual_approval_resolved, call_id, decision}))

    queue = Enum.reject(pending_manual_approvals(state), &(&1.call_id == call_id))
    waiters_map = Map.delete(manual_approval_waiters(state), call_id)
    state = put_manual_approvals(state, queue, waiters_map)

    broadcast(state, %{
      event: "manual_approval.resolved",
      call_id: call_id,
      decision: manual_decision_name(decision)
    })

    state
  end

  defp drop_manual_waiter(state, pid) do
    waiters = manual_approval_waiters(state)

    Enum.reduce(waiters, state, fn {call_id, pids}, acc ->
      if MapSet.member?(pids, pid) do
        remaining = MapSet.delete(pids, pid)

        if MapSet.size(remaining) == 0 do
          settle_manual_approval(acc, call_id, :deny)
        else
          put_manual_approvals(
            acc,
            pending_manual_approvals(acc),
            Map.put(manual_approval_waiters(acc), call_id, remaining)
          )
        end
      else
        acc
      end
    end)
  end

  defp deny_all_manual_approvals(state) do
    Enum.reduce(pending_manual_approvals(state), state, fn payload, acc ->
      settle_manual_approval(acc, payload.call_id, :deny)
    end)
  end

  defp manual_decision_name(:allow), do: "allow"
  defp manual_decision_name(:deny), do: "deny"
  defp manual_decision_name("allow"), do: "allow"
  defp manual_decision_name("deny"), do: "deny"

  defp normalize_manual_decision(decision) when decision in [:allow, :deny], do: decision
  defp normalize_manual_decision("allow"), do: :allow
  defp normalize_manual_decision("deny"), do: :deny
  defp normalize_manual_decision(_), do: nil

  defp committed_provider_session(
         %{provider: provider, model: model},
         %{session_id: session_id} = response_session,
         messages
       )
       when provider in ["claude_code", "antigravity", "codex"] and is_binary(session_id) and
              session_id != "" do
    base = %{
      provider: provider,
      model: model,
      session_id: session_id,
      cursor: length(replayable(messages))
    }

    base =
      case Map.get(response_session, :version) do
        version when is_integer(version) -> Map.put(base, :version, version)
        _ -> base
      end

    case Map.get(response_session, :cwd) do
      cwd when is_binary(cwd) and cwd != "" -> Map.put(base, :cwd, cwd)
      _ -> base
    end
  end

  defp committed_provider_session(_task, _session, _messages), do: nil

  defp checkpoint_provider_session(
         %{
           task: %{provider: provider, model: model},
           provider_session: %{provider: provider, model: model, session_id: session_id} = session
         } = state
       )
       when is_binary(session_id) and session_id != "" do
    updated = %{session | cursor: length(replayable(state.messages))}
    if state.store?, do: :ok = ConversationStore.append_provider_session(updated, state.agent_id)
    %{state | provider_session: updated}
  end

  defp checkpoint_provider_session(state), do: state

  # A response reports only what it measured. Filling absent keys from module
  # defaults here would silently reset the context bar to input_tokens: 0
  # whenever a provider replies without usage; the conversation's own metadata
  # (seeded from the defaults at init) supplies everything not restated.
  defp normalize_response(text) when is_binary(text),
    do: %{
      text: text,
      metadata: %{},
      context_items: [],
      next_input: nil,
      provider_session: nil,
      account_final_usage?: nil,
      committed_prefix: ""
    }

  defp normalize_response(%{text: text} = response) do
    %{
      text: text,
      metadata:
        Map.drop(response, [
          :text,
          :context_items,
          :next_input,
          :provider_session,
          :account_final_usage?,
          :committed_prefix
        ]),
      context_items: Map.get(response, :context_items, []),
      next_input: Map.get(response, :next_input),
      provider_session: Map.get(response, :provider_session),
      account_final_usage?: Map.get(response, :account_final_usage?),
      committed_prefix: Map.get(response, :committed_prefix, "")
    }
  end

  defp input_item(message), do: Messages.input_item(message)

  # Attachment metadata rides the message/input item
  # Attachment metadata rides the message/input item; providers hydrate the
  # bytes at request-build time and skip files that no longer exist.
  defp put_mention_context(target, source), do: Inbox.put_mention_context(target, source)

  defp resolve_user_mentions(state, "user", text, attachments) do
    root = AgentMetadata.load(state.agent_id)[:project_root]
    {text, context, extra} = Mentions.resolve(text, root, state.agent_id)
    {text, context, List.wrap(attachments) ++ extra}
  end

  defp resolve_user_mentions(_state, _sender, text, attachments), do: {text, nil, attachments}

  defp default_metadata(_settings) do
    baseline = ContextTokens.estimate([])

    %{
      provider: "codex",
      model: "gpt-5.6-luna",
      context_limit: 272_000,
      input_tokens: baseline,
      input_tokens_source: :estimated,
      effort: "medium",
      service_tier: "default",
      fast_mode: false,
      orchestrator: false
    }
  end

  defp seed_baseline_if_unmeasured(metadata, _settings) do
    baseline = ContextTokens.estimate([])

    case metadata[:input_tokens] do
      n when is_integer(n) and n > 0 ->
        metadata

      _ ->
        metadata
        |> Map.put(:input_tokens, baseline)
        |> Map.put(:input_tokens_source, :estimated)
    end
  end

  defp metadata_with_settings(metadata, settings),
    do: Usage.metadata_with_settings(metadata, settings)

  defp put_effective_context_limit(metadata, state),
    do: Usage.put_effective_context_limit(metadata, state)

  @doc """
  Context accounting for this conversation: what the next run will send, the
  active model's limit, and how close automatic compaction is.
  """
  def context(server), do: GenServer.call(server, :context)

  defp context_report(state), do: Usage.context_report(state)

  defp context_summary(state), do: Usage.context_summary(state)

  defp auto_compact_needed?(state, pending \\ nil),
    do: Usage.auto_compact_needed?(state, pending)

  defp auto_compact_after_tool_needed?(state),
    do: Usage.auto_compact_after_tool_needed?(state)

  # ---- In-place durable compaction ----------------------------------------

  defp compaction_fork_input(_state, _settings, _kept, "context_overflow"), do: nil

  defp compaction_fork_input(
         %{
           context_provider: provider,
           context_model: model,
           input: [_ | _] = input
         } = state,
         %{provider: provider, model: model},
         kept,
         _reason
       )
       when is_binary(provider) and is_binary(model) do
    if projection_invalidated?(state) do
      nil
    else
      kept_user_count = Enum.count(kept, &(&1[:role] == "user"))

      cond do
        kept_user_count == 0 ->
          input

        length(input) > kept_user_count ->
          {prefix, tail} = Enum.split(input, length(input) - kept_user_count)
          if Enum.all?(tail, &trailing_user_input_item?/1), do: prefix, else: nil

        true ->
          nil
      end
    end
  end

  defp compaction_fork_input(_state, _settings, _kept, _reason), do: nil

  defp trailing_user_input_item?(%{type: "message", role: "user"}), do: true
  defp trailing_user_input_item?(%{"type" => "message", "role" => "user"}), do: true
  defp trailing_user_input_item?(%{role: "user"}), do: true
  defp trailing_user_input_item?(%{"role" => "user"}), do: true
  defp trailing_user_input_item?(_), do: false

  # Deferral is a live tool-loop signal, never work to run on the next
  # unrelated submit after cancellation or a daemon restart.
  defp defer_compaction(state, focus) do
    %{state | task: Map.put(state.task, :pending_compact_focus, focus || true)}
  end

  # The provider loop checks for a halt *before* draining steering. Consume
  # those directives before the resumed provider can take another action.
  # Ordinary queued turns still wait until the current request finishes.
  defp resume_inference(%{steer_queue: []} = state), do: start_inference_task(state)

  defp resume_inference(state) do
    {_, state} = commit_inbox(%{state | steer_queue: []}, state.steer_queue)
    start_inference_task(state)
  end

  defp start_compaction(%{manual_owner: pid} = state, _) when is_pid(pid), do: state

  defp start_compaction(state, opts) do
    case reload_strict_settings(state) do
      {:ok, state} ->
        do_start_compaction(state, opts)

      {:error, reason} ->
        fail_closed_metadata_error(state, reason)
    end
  end

  defp do_start_compaction(state, opts) do
    resume? = Keyword.get(opts, :resume, false)
    mid_turn? = Keyword.get(opts, :mid_turn?, false)
    automatic? = Keyword.get(opts, :automatic?, false)
    focus = Keyword.get(opts, :focus)
    reason = Keyword.get(opts, :reason)
    overflow_reason = Keyword.get(opts, :overflow_reason)
    goal_decision = Keyword.get(opts, :goal_decision)

    {dropped, kept} =
      if mid_turn? do
        {state.messages, []}
      else
        Compaction.partition(state.messages, resume: resume?)
      end

    settings = state.settings
    limit = AgentMetadata.context_limit(settings.provider, settings.model)
    before_tokens = Usage.deciding_tokens(state)
    projection = Map.get(state.metadata, :projection)

    %{inference: inference, repl: repl, agent_id: agent_id} = state
    fork_input = compaction_fork_input(state, settings, kept, reason)
    stored? = state.store?

    # Capture the turn anchor before the summarizer can fail. Even a fallback
    # run on the uncompressed transcript starts a new provider measurement.
    {request, handoff} =
      Compaction.handoff(
        dropped,
        projection,
        state.compact_request,
        if(mid_turn?, do: state.turn_start_message_count)
      )

    prompt_opts = [
      role: AgentMetadata.role(settings),
      agent_name: settings[:name],
      channel: settings[:channel_owner],
      soul: Soul.read(agent_id),
      skills: Skill.index_for(agent_id),
      mcp: Brood.Server.MCP.registry()
    ]

    task =
      Task.Supervisor.async_nolink(Brood.Server.TaskSupervisor, fn ->
        Process.put(:brood_agent_id, agent_id)

        Compaction.summarize(
          dropped,
          settings,
          [
            focus: focus,
            projection: projection,
            context_limit: limit,
            inference: inference,
            fork_input: fork_input,
            allow_fork?: reason != "context_overflow",
            prompt_opts: prompt_opts
          ],
          agent_id,
          repl
        )
        |> case do
          {:ok, body} ->
            # Build only a bounded display prefix off the conversation process.
            # The retained tail will be appended exactly once after the marker.
            snapshot = %{agent_id: agent_id, messages: dropped}
            history = if stored?, do: ConversationRead.for_display(snapshot), else: snapshot
            {:ok, body, ConversationRead.transport(history)}

          error ->
            error
        end
      end)

    compact = %{
      ref: task.ref,
      pid: task.pid,
      baseline: state.messages,
      dropped: dropped,
      handoff: handoff,
      kept: kept,
      before_tokens: before_tokens,
      context_limit: limit,
      resume?: resume?,
      mid_turn?: mid_turn?,
      automatic?: automatic?,
      overflow_reason: overflow_reason,
      goal_decision: goal_decision
    }

    event = %{
      event: "conversation.compacting",
      agent_id: state.agent_id,
      before_tokens: before_tokens,
      context_limit: limit,
      automatic: automatic?
    }

    event = if is_binary(reason), do: Map.put(event, :reason, reason), else: event
    broadcast(state, event)

    %{
      state
      | settings: settings,
        compact_task: compact,
        compact_request: if(mid_turn?, do: request)
    }
  end

  defp finish_compaction(%{compact_task: compact} = state, result) do
    state = %{state | compact_task: nil}

    cond do
      not is_nil(state.task) ->
        broadcast(state, %{event: "conversation.compact_skipped", reason: "a run started"})
        state

      not List.starts_with?(state.messages, compact.baseline) ->
        broadcast(state, %{event: "conversation.compact_skipped", reason: "transcript changed"})
        state

      true ->
        case result do
          {:ok, body, history} when is_binary(body) ->
            case apply_compact(state, compact, body, history) do
              {:ok, state} ->
                deliver_queued_after_compact(state, compact)

              {:error, reason} ->
                handle_compact_failure(state, compact, reason)
            end

          {:error, reason} ->
            handle_compact_failure(state, compact, reason)

          other ->
            handle_compact_failure(state, compact, other)
        end
    end
  end

  defp handle_compact_failure(state, compact, reason) do
    formatted = Compaction.format_reason(reason)

    broadcast(state, %{
      event: "conversation.compact_skipped",
      reason: "summarizer failed: #{formatted}"
    })

    cond do
      is_binary(compact.overflow_reason) ->
        persist_failure(
          state,
          "#{compact.overflow_reason} (automatic compaction also failed: #{formatted})"
        )

      compact.resume? ->
        limit = compact.context_limit

        if is_integer(limit) and limit > 0 and compact.before_tokens > limit do
          persist_failure(
            state,
            "context exceeds model limit (#{compact.before_tokens}/#{limit} tokens) and automatic compaction failed: #{formatted}"
          )
        else
          resume_inference(state)
        end

      true ->
        # A failed idle compact must not strand work queued during it.
        deliver_queued_after_compact(state, compact)
    end
  end

  defp apply_compact(state, compact, body, history) do
    suffix = Enum.drop(state.messages, length(compact.baseline))

    bindings =
      try do
        AgentRepl.binding_digest(state.repl)
      catch
        :exit, _ -> []
      end

    case Compaction.build_summary(body,
           handoff: compact.handoff,
           bindings: bindings,
           todos: state.todos,
           mid_turn?: compact.mid_turn?
         ) do
      {:error, reason} ->
        {:error, reason}

      {:ok, summary_text} ->
        summary = Compaction.summary_message(summary_text)
        marker = compact_marker(state, compact, summary, suffix)
        messages = [summary, marker | compact.kept ++ suffix]
        after_tokens = ContextTokens.estimate(messages)

        metadata =
          state.metadata
          |> Map.drop([:cached_input_tokens, :output_tokens, :projection])
          |> metadata_with_settings(state.settings)
          |> Map.put(:input_tokens, after_tokens)
          |> Map.put(:input_tokens_source, :estimated)

        if state.store? do
          append_store_best_effort(
            ConversationStore.append_compact(
              state.agent_id,
              length(compact.kept) + length(suffix)
            ),
            state.agent_id,
            "apply_compact"
          )

          Enum.each(
            messages,
            &append_store_best_effort(
              ConversationStore.append_message(&1, state.agent_id),
              state.agent_id,
              "apply_compact.message"
            )
          )

          rejournal_pending_inbox(state)

          append_store_best_effort(
            ConversationStore.append_metadata(metadata, state.agent_id),
            state.agent_id,
            "apply_compact.metadata"
          )

          append_store_best_effort(
            ConversationStore.clear_provider_session(state.agent_id),
            state.agent_id,
            "apply_compact.clear_session"
          )
        end

        state = %{
          state
          | messages: messages,
            metadata: metadata,
            input: [],
            provider_session: nil,
            context_provider: nil,
            context_model: nil,
            context_measurement_message_count: 0
        }

        :telemetry.execute(
          [:brood, :compaction, :completed],
          %{
            before_tokens: compact.before_tokens,
            after_tokens: after_tokens,
            dropped_messages: length(compact.dropped)
          },
          %{agent_id: state.agent_id, automatic: compact.automatic?}
        )

        display =
          conversation(state)
          |> Map.put(:messages, history.messages ++ messages)
          |> Map.put(:history_omitted, history.history_omitted)
          |> ConversationRead.transport()

        broadcast(state, %{event: "conversation.replaced", conversation: display})
        {:ok, state}
    end
  end

  defp rejournal_pending_inbox(state) do
    (state.steer_queue ++ state.inbox ++ daemon_inbox(state))
    |> Enum.each(fn item ->
      :ok =
        ConversationStore.append_inbox(
          Map.delete(item, :telemetry_submitted_at),
          state.agent_id
        )
    end)
  end

  defp deliver_queued_after_compact(state, compact) do
    cond do
      not is_nil(state.task) ->
        state

      compact.resume? ->
        resume_inference(state)

      # Queued work first (as on a normal settle): a report that landed
      # during the compaction must run before any synthetic continuation;
      # that turn's own settle re-decides the goal.
      pending_work?(state) ->
        state |> settle_terminal_goal(compact.goal_decision) |> drain_and_start()

      # The turn's own decision survives compaction (settle_goal applies the
      # budget pause, completion, or a missing-trailer pause as usual).
      not is_nil(compact.goal_decision) and Goal.active?(state.settings) ->
        state |> settle_goal(compact.goal_decision) |> enforce_at_rest()

      # A child's settle notice that arrived mid-compaction was deferred
      # (not at rest); re-check now so the parked goal cannot strand.
      true ->
        state |> maybe_resume_goal_wait() |> enforce_at_rest()
    end
  end

  defp compact_marker(state, compact, summary, suffix) do
    limit = AgentMetadata.context_limit(state.settings.provider, state.settings.model)
    before_tokens = compact.before_tokens
    after_tokens = ContextTokens.estimate([summary | compact.kept ++ suffix])

    pct_label =
      if is_integer(limit) and limit > 0 do
        "#{div(before_tokens * 100, limit)}% → #{div(after_tokens * 100, limit)}%"
      else
        "#{before_tokens} → #{after_tokens} tokens"
      end

    tail_note =
      if compact.kept != [] do
        " · latest message kept verbatim"
      else
        ""
      end

    %{
      role: "system",
      kind: "compaction",
      text:
        "✂ Context compacted · #{pct_label} · summarized #{length(compact.dropped)} messages#{tail_note}"
    }
  end

  defp apply_context_projection(state, projection) do
    before = projected_tokens(state)
    metadata = Usage.project_metadata(state, projection)

    if state.store? do
      :ok = ConversationStore.append_metadata(metadata, state.agent_id)
      :ok = ConversationStore.clear_provider_session(state.agent_id)
    end

    task =
      if is_map(state.task), do: Map.put(state.task, :projection_invalidated, true), else: nil

    state = %{
      state
      | metadata: metadata,
        task: task,
        input: [],
        context_provider: nil,
        context_model: nil,
        provider_session: nil,
        context_measurement_message_count: length(state.messages)
    }

    report = context_report(state)

    result = %{
      reclaimed_tokens_estimate: before - projected_tokens(state),
      context_tokens: report.used,
      context_limit: report.limit,
      headroom_to_compact: report.headroom_to_compact,
      compact_imminent: report.compact_imminent,
      pruned_tool_calls: projection.pruned_tool_calls
    }

    {state, result}
  end

  defp context_fits(state, provider, model), do: Usage.context_fits(state, provider, model)

  defp load_initial_settings(agent_id, _options) do
    case AgentMetadata.load_strict(agent_id) do
      {:ok, settings} -> {:ok, settings}
      {:error, :enoent} -> {:ok, AgentMetadata.load(agent_id)}
      {:error, _} = error -> error
    end
  end

  defp reload_strict_settings(state) do
    case AgentMetadata.load_strict(state.agent_id) do
      {:ok, settings} ->
        {:ok, %{state | settings: settings}}

      {:error, :enoent} when not state.store? ->
        {:ok, %{state | settings: AgentMetadata.load(state.agent_id)}}

      {:error, :enoent} ->
        {:ok, state}

      {:error, reason} ->
        Logger.warning(
          "Conversation refused to reload metadata for #{state.agent_id}: #{AgentMetadata.format_error(reason)}"
        )

        {:error, reason}
    end
  end

  defp refresh_settings(state) do
    case reload_strict_settings(state) do
      {:ok, updated} -> updated
      {:error, _reason} -> state
    end
  end

  defp update_metadata_best_effort(agent_id, changes, context) do
    case AgentMetadata.update(agent_id, changes) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Conversation skipped metadata update (#{context}) for #{agent_id}: #{AgentMetadata.format_error(reason)}"
        )

        :error
    end
  end

  defp append_store_best_effort(:ok, _agent_id, _context), do: :ok

  defp append_store_best_effort({:error, reason}, agent_id, context) do
    Logger.warning(
      "Conversation skipped store append (#{context}) for #{agent_id}: #{AgentMetadata.format_error(reason)}"
    )

    :error
  end

  defp maybe_clear_completed_todos(state, true), do: state

  defp maybe_clear_completed_todos(state, false) do
    todos = Todo.read(state.agent_id)

    if all_todos_done?(todos) do
      {:ok, []} = Todo.write(state.agent_id, [])
      state = %{state | todos: [], turn_start_todos: []}
      broadcast(state, %{event: "todos.updated", todos: []})
      state
    else
      state
    end
  end

  defp all_todos_done?([]), do: false
  defp all_todos_done?(todos), do: Enum.all?(todos, & &1.done)

  defp conversation(state) do
    state.metadata
    |> Map.merge(%{
      agent_id: state.agent_id,
      # Always the install-wide per-model window, never a value baked into this
      # conversation's metadata. Otherwise /limit on one chat leaves siblings
      # (and a TUI restart against a still-live daemon) showing the old limit.
      context_limit:
        AgentMetadata.context_limit(state.settings[:provider], state.settings[:model]),
      messages: state.messages,
      status:
        cond do
          state.task -> "running"
          state.compact_task -> "compacting"
          true -> "idle"
        end,
      # Live turn state. The transcript only gains a row when something
      # settles, so a client attaching mid-turn needs the unsettled parts too:
      # the assistant text streaming in, the reasoning buffered since the last
      # part boundary, and the tool calls still running. Without them the turn
      # renders as if nothing were happening.
      draft: state.draft,
      reasoning: state.reasoning,
      # Where each live buffer sits among the live tool calls. A client orders
      # the unsettled turn by these instead of assuming a fixed arrangement.
      draft_seq: state.draft_seq,
      reasoning_seq: state.reasoning_seq,
      live_tools: state.live_tools,
      # When this run actually started, so a client that opens (or reopens) the
      # conversation renders the true elapsed time instead of restarting the
      # clock at the moment it looked. Lives on the task, so it clears with it.
      run_started_at: run_started_at(state),
      response_metrics: state.turn_response_metrics,
      queue_count: length(state.inbox),
      queued_messages: Enum.map(state.inbox, &inbox_message/1),
      steer_count: length(state.steer_queue),
      steered_messages: Enum.map(state.steer_queue, &inbox_message/1),
      todos: state.todos,
      goal: state.settings[:goal] || "",
      goal_status: state.settings[:goal_status] || "none",
      goal_turns: state.settings[:goal_turns] || 0,
      goal_waiting_children: Map.get(state, :goal_waiting_children?, false),
      permission_mode:
        Map.get(state.settings, :permission_mode, Brood.Server.Permission.default_mode()),
      allow_outside_workdir: Map.get(state.settings, :allow_outside_workdir, false),
      orchestrator: Map.get(state.settings, :orchestrator, false),
      pending_manual_approvals: pending_manual_approvals(state),
      claude_session_compatible: stored_provider_session_valid?(state),
      claude_session_model: state.provider_session && state.provider_session.model,
      context: if(state.task, do: Usage.live_context_summary(state), else: context_summary(state))
    })
  end
end
