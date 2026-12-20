defmodule Brood.Server.Telegram.Bot do
  @moduledoc false

  use GenServer
  require Logger

  alias Brood.Server.{AgentMetadata, Agents, Attachments, SecretRequest}
  alias Brood.Server.Telegram.{Client, Render, Store}
  alias Brood.Server.ToolDescription

  @poll_timeout_seconds 30
  @retry_ms 1_000
  @typing_interval_ms 5_000
  @draft_interval_ms 800
  @draft_keepalive_ms 15_000
  @tool_publish_interval_ms 1_000
  @telegram_error_warning_cooldown_ms 10 * 60 * 1_000

  # getUpdates, webhook teardown, command registration, and durable offset /
  # binding writes are not chat delivery. Paging the bound user for those
  # turns a second poller or a channel bounce into banner spam.
  @control_plane_operations [
    "polling",
    "polling task",
    "webhook cleanup",
    "command registration",
    "offset save",
    "binding save"
  ]

  @commands [
    %{command: "new", description: "Start a new Brood agent"},
    %{command: "attach", description: "Attach to a conversation"},
    %{command: "status", description: "Show the active agent"},
    %{command: "tail", description: "Show the last assistant message"},
    %{command: "permission", description: "Show or set REPL permission mode"},
    %{command: "model", description: "Show or change the model"},
    %{command: "effort", description: "Show or set reasoning effort"},
    %{command: "fast", description: "Show or toggle fast mode"},
    %{command: "orchestrator", description: "Show or toggle orchestrator mode"},
    %{command: "daemon", description: "Daemon status and controls"},
    %{command: "limit", description: "Show or set the context limit"},
    %{command: "compact", description: "Compact context with optional focus"},
    %{command: "stop", description: "Stop the current response"},
    %{command: "help", description: "Show available commands"}
  ]

  @limit_usage "Use /limit 300k, /limit default, or /limit <provider/model> <tokens|default>."

  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  defp allowed_user_ids(options) do
    case Keyword.get(options, :allowed_user_ids) do
      ids when is_list(ids) and ids != [] -> ids
      _ -> [Keyword.fetch!(options, :allowed_user_id)]
    end
  end

  @impl true
  def init(options) do
    state_dir = Keyword.fetch!(options, :state_dir)

    client =
      Keyword.get_lazy(options, :client, fn ->
        Client.new(token: Keyword.fetch!(options, :token))
      end)

    state = %{
      client: client,
      allowed_user_ids: allowed_user_ids(options),
      offset_store: Store.new(Path.join(state_dir, "offset.json")),
      binding_store: Store.new(Path.join(state_dir, "binding.json")),
      bridge_store: Store.new(Path.join(state_dir, "bridge.json")),
      restart_pending: false,
      offset: 0,
      agent_id: nil,
      chat_id: nil,
      thread_id: nil,
      poll_timeout: Keyword.get(options, :poll_timeout, @poll_timeout_seconds),
      retry_ms: Keyword.get(options, :retry_ms, @retry_ms),
      typing_interval_ms: Keyword.get(options, :typing_interval_ms, @typing_interval_ms),
      draft_interval_ms: Keyword.get(options, :draft_interval_ms, default_draft_interval()),
      rich_drafts_enabled:
        Keyword.get(options, :rich_drafts_enabled, default_rich_drafts_enabled()),
      draft_keepalive_ms: Keyword.get(options, :draft_keepalive_ms, @draft_keepalive_ms),
      # Leave callback hooks nil by default rather than capturing local closures in
      # GenServer state; local funs become BadFunctionError after hot code reloads.
      daemon_restart: Keyword.get(options, :daemon_restart),
      tool_publish_interval_ms:
        Keyword.get(options, :tool_publish_interval_ms, default_tool_publish_interval()),
      agents: Keyword.get(options, :agents, Agents),
      attachments_base: Keyword.get(options, :attachments_base, nil),
      models: Keyword.get(options, :models),
      agents_monitor: nil,
      agents_retry_timer: nil,
      schedule_poll: Keyword.get(options, :schedule_poll, true),
      poll_task: nil,
      delivery_task: nil,
      delivery_finals: :queue.new(),
      delivery_draft: nil,
      turn_generation: 0,
      recovery_queued: false,
      run_active: false,
      agent_summaries: %{},
      running_ids: MapSet.new(),
      tree_active: false,
      typing_timer: nil,
      assistant_draft: "",
      boundary_settled_text: nil,
      rich_draft_id: nil,
      rich_draft_disabled: false,
      draft_timer: nil,
      tool_calls: [],
      tool_message_id: nil,
      tool_message_text: nil,
      sealed_tool_batches: [],
      tool_publish_timer: nil,
      turn_blocks: [],
      turn_draft_id: nil,
      turn_preview_id: nil,
      turn_draft_disabled: false,
      telegram_error: nil,
      telegram_error_incident: nil,
      telegram_error_timer: nil,
      last_telegram_warning_at: nil,
      telegram_conflict: false,
      pending_response: nil,
      pending_compaction_agent_id: nil,
      menu_message_id: nil,
      question: nil
    }

    # Trapping exits makes terminate/2 run on supervised shutdown, so the
    # clean-exit marker distinguishes an orderly stop from a crash. A crashed
    # bridge must announce itself: silence after a crash reads as a dead bot.
    Process.flag(:trap_exit, true)

    with {:ok, offset} <- Store.load(state.offset_store, "next_update_id", 0),
         {:ok, binding} <- Store.load(state.binding_store, "binding", %{}),
         {:ok, clean_exit} <- Store.load(state.bridge_store, "clean_exit", true),
         {:ok, restart_pending} <- Store.load(state.bridge_store, "restart_pending", false),
         {:ok, state} <- subscribe_agents(state) do
      # Consume restart_pending before notifying so a crash during delivery cannot
      # produce repeated recovery announcements on every subsequent boot.
      _ = Store.save(state.bridge_store, %{"clean_exit" => false, "restart_pending" => false})
      state = restore_binding(%{state | offset: offset, restart_pending: false}, binding)

      cond do
        restart_pending == true and is_integer(state.chat_id) ->
          send_text(state, "♻️ Brood Agent daemon restarted. Conversation restored.")

        clean_exit == false and is_integer(state.chat_id) ->
          send_text(
            state,
            "♻️ The Telegram bridge recovered from a crash. Conversations are intact."
          )

        true ->
          :ok
      end

      if state.run_active, do: send(self(), :resume_typing)
      if state.schedule_poll, do: send(self(), :configure)
      {:ok, state}
    else
      {:error, reason} -> {:stop, {:telegram_state, reason}}
    end
  end

  @impl true
  def handle_info(:configure, state) do
    warn_on_error(Client.delete_webhook(state.client), "webhook cleanup")
    warn_on_error(Client.set_commands(state.client, @commands), "command registration")
    send(self(), :poll)
    {:noreply, state}
  end

  def handle_info(
        {:flush_rich_draft, reference},
        %{draft_timer: {reference, _timer, _kind}} = state
      ) do
    {:noreply, state |> Map.put(:draft_timer, nil) |> flush_rich_draft()}
  end

  def handle_info({:flush_rich_draft, _reference}, state), do: {:noreply, state}

  def handle_info(
        {reference, result},
        %{delivery_task: %{task: %Task{ref: reference}, job: job}} = state
      ) do
    Process.demonitor(reference, [:flush])

    state =
      state
      |> Map.put(:delivery_task, nil)
      |> finish_delivery(job, result)
      |> pump_delivery()

    {:noreply, state}
  end

  def handle_info(
        {:DOWN, reference, :process, _pid, reason},
        %{delivery_task: %{task: %Task{ref: reference}, job: job}} = state
      ) do
    state =
      state
      |> Map.put(:delivery_task, nil)
      |> finish_delivery(job, {:error, {:delivery_task_exit, reason}})
      |> pump_delivery()

    {:noreply, state}
  end

  def handle_info(
        {:report_telegram_error, reference},
        %{telegram_error_timer: {reference, _timer}, telegram_error: reason} = state
      ) do
    state = %{state | telegram_error_timer: nil}
    warn? = telegram_warning_due?(state)
    incident = telegram_error_incident(state)

    text =
      case {state.pending_response, warn?} do
        {nil, true} -> telegram_error_text(reason, incident)
        {nil, false} -> nil
        {pending, true} -> pending <> "\n\n" <> telegram_error_text(reason, incident)
        {pending, false} -> pending
      end

    if text == nil do
      {:noreply,
       state
       |> Map.put(:telegram_error, nil)
       |> Map.put(:telegram_error_incident, nil)
       |> Map.put(:recovery_queued, false)}
    else
      job = %{
        kind: :recovery,
        incident_id: incident.id,
        incident: incident,
        warn?: warn?,
        text: text
      }

      {:noreply, state |> Map.put(:recovery_queued, true) |> enqueue_delivery(job)}
    end
  end

  def handle_info({:report_telegram_error, _reference}, state), do: {:noreply, state}

  def handle_info({:telegram_delivery_error, operation, reason}, state) do
    if chat_delivery_operation?(operation) do
      {:noreply, telegram_delivery_failed(state, operation, reason)}
    else
      log_telegram_error(operation, reason)
      {:noreply, state}
    end
  end

  # A permanent child exiting normally is restarted by the supervisor with
  # fresh state and a re-read config; the durable stores carry the binding.
  def handle_info(:restart_daemon, state) do
    state = %{state | restart_pending: true}
    _ = Store.save(state.bridge_store, %{"clean_exit" => true, "restart_pending" => true})

    try do
      _ = Brood.Server.Agents.prepare_restart()
    catch
      :exit, _ -> :ok
    end

    invoke_daemon_restart(state.daemon_restart)
    {:noreply, state}
  end

  def handle_info(:restart_bridge, state), do: {:stop, :normal, state}

  def handle_info(:resume_typing, state) do
    {:noreply, reconcile_typing(state)}
  end

  def handle_info(:poll, %{poll_task: nil} = state) do
    client = state.client
    offset = state.offset
    timeout = state.poll_timeout

    task =
      Task.Supervisor.async_nolink(Brood.Server.TaskSupervisor, fn ->
        Client.get_updates(client, offset, timeout)
      end)

    {:noreply, %{state | poll_task: task}}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({reference, result}, %{poll_task: %Task{ref: reference}} = state) do
    Process.demonitor(reference, [:flush])
    state = %{state | poll_task: nil}

    state =
      case result do
        {:ok, updates} when is_list(updates) ->
          Enum.reduce(updates, Map.put(state, :telegram_conflict, false), &handle_update/2)

        {:error, reason} ->
          log_telegram_error("polling", reason)
          state = notify_getupdates_conflict(state, reason)
          if state.schedule_poll, do: Process.send_after(self(), :poll, state.retry_ms)
          state
      end

    if state.schedule_poll and match?({:ok, updates} when is_list(updates), result),
      do: send(self(), :poll)

    {:noreply, state}
  end

  def handle_info(
        {:DOWN, reference, :process, _pid, reason},
        %{poll_task: %Task{ref: reference}} = state
      ) do
    log_telegram_error("polling task", reason)
    if state.schedule_poll, do: Process.send_after(self(), :poll, state.retry_ms)
    {:noreply, %{state | poll_task: nil}}
  end

  def handle_info(
        {:DOWN, reference, :process, _pid, _reason},
        %{agents_monitor: reference} = state
      ) do
    {:noreply, schedule_agents_resubscribe(%{state | agents_monitor: nil})}
  end

  def handle_info(:resubscribe_agents, state) do
    state = %{state | agents_retry_timer: nil}

    case subscribe_agents(state) do
      {:ok, state} -> {:noreply, state}
      {:error, _reason} -> {:noreply, schedule_agents_resubscribe(state)}
    end
  end

  def handle_info({:conversation_event, %{event: "agents.updated", agents: agents}}, state)
      when is_list(agents) do
    {:noreply, reconcile_agent_snapshot(state, agents)}
  end

  def handle_info({:conversation_event, %{agent_id: agent_id} = event}, state) do
    state = observe_agent_activity(state, event)

    state =
      if agent_id == state.pending_compaction_agent_id and
           event[:event] in ["assistant.cancelled", "assistant.failed", "agent.crashed"],
         do: %{state | pending_compaction_agent_id: nil},
         else: state

    cond do
      agent_id == state.agent_id ->
        {:noreply, render_event(event, state)}

      agent_id == state.pending_compaction_agent_id and
          Map.get(event, :event) in ["conversation.replaced", "conversation.compact_skipped"] ->
        # The user switched agents while compaction was running. Retire the old
        # lifecycle silently rather than leaking its outcome into the new chat.
        {:noreply, %{state | pending_compaction_agent_id: nil}}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:conversation_event, _event}, state), do: {:noreply, state}

  def handle_info(
        {:renew_typing, reference},
        %{typing_timer: {reference, _timer}, tree_active: true} = state
      ) do
    state = %{state | typing_timer: nil}
    send_typing(state)
    {:noreply, schedule_typing(state)}
  end

  def handle_info({:renew_typing, _reference}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    shutdown_poll_task(state.poll_task)
    shutdown_delivery_task(state.delivery_task)

    _ =
      Store.save(state.bridge_store, %{
        "clean_exit" => true,
        "restart_pending" => state.restart_pending
      })

    :ok
  end

  defp shutdown_poll_task(%Task{} = task), do: Task.shutdown(task, :brutal_kill)
  defp shutdown_poll_task(_task), do: :ok

  defp shutdown_delivery_task(%{task: %Task{} = task}), do: Task.shutdown(task, :brutal_kill)
  defp shutdown_delivery_task(_task), do: :ok

  defp handle_update(%{"update_id" => update_id} = update, state) do
    state =
      state |> dispatch_message(update["message"]) |> dispatch_callback(update["callback_query"])

    next = update_id + 1

    case Store.save(state.offset_store, %{"next_update_id" => next}) do
      :ok ->
        %{state | offset: next}

      {:error, reason} ->
        log_telegram_error("offset save", reason)
        state
    end
  end

  defp handle_update(_update, state), do: state

  defp dispatch_message(
         state,
         %{
           "from" => %{"id" => user_id},
           "chat" => %{"id" => chat_id},
           "text" => text
         } = message
       )
       when is_binary(text) do
    if user_id in state.allowed_user_ids do
      state = %{state | chat_id: chat_id, thread_id: Map.get(message, "message_thread_id")}
      state = if state.agent_id, do: bind(state, state.agent_id), else: state
      dispatch_message_text(text, message, state)
    else
      state
    end
  end

  # Telegram delivers a photo as an ascending array of PhotoSize renditions;
  # forward the largest so the model sees the full-resolution image.
  defp dispatch_message(
         state,
         %{
           "from" => %{"id" => user_id},
           "chat" => %{"id" => chat_id},
           "photo" => sizes
         } = message
       )
       when is_list(sizes) and sizes != [] do
    if user_id in state.allowed_user_ids do
      state = %{state | chat_id: chat_id, thread_id: Map.get(message, "message_thread_id")}
      state = if state.agent_id, do: bind(state, state.agent_id), else: state

      largest = Enum.max_by(sizes, fn size -> (size["width"] || 0) * (size["height"] || 0) end)
      dispatch_attachment(state, largest["file_id"], "image/jpeg", caption(message))
    else
      state
    end
  end

  defp dispatch_message(
         state,
         %{
           "from" => %{"id" => user_id},
           "chat" => %{"id" => chat_id},
           "document" => %{"file_id" => file_id} = document
         } = message
       )
       when is_binary(file_id) do
    if user_id in state.allowed_user_ids do
      state = %{state | chat_id: chat_id, thread_id: Map.get(message, "message_thread_id")}
      state = if state.agent_id, do: bind(state, state.agent_id), else: state
      media_type = document["mime_type"]

      if Attachments.image?(media_type) do
        dispatch_attachment(state, file_id, media_type, caption(message))
      else
        send_text(state, "Brood Agent can only receive image attachments for now.")
        state
      end
    else
      state
    end
  end

  defp dispatch_message(state, _message), do: state

  defp caption(message) do
    case Map.get(message, "caption") do
      caption when is_binary(caption) -> String.trim(caption)
      _ -> ""
    end
  end

  # Download failures and oversize files must be reported, never dropped:
  # a silently ignored photo reads as a dead bridge.
  defp dispatch_attachment(state, file_id, media_type, caption) do
    state = ensure_binding(state)

    result =
      with agent_id when is_binary(agent_id) <- state.agent_id || {:error, :no_agent},
           {:ok, binary} <- Client.fetch_file(state.client, file_id),
           {:ok, attachment} <-
             Attachments.store(binary, media_type, agent_id, state.attachments_base) do
        steer_attachments(state.agents, agent_id, caption, [attachment])
      end

    case result do
      {:ok, _conversation} ->
        :ok

      {:error, :no_agent} ->
        send_text(state, "Brood Agent could not create an agent.")

      {:error, reason} ->
        send_text(state, "Brood Agent could not receive that image: #{format_reason(reason)}")
    end

    state
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  defp dispatch_callback(
         state,
         %{
           "id" => callback_id,
           "from" => %{"id" => user_id},
           "data" => data
         } = callback
       )
       when is_binary(data) do
    if user_id not in state.allowed_user_ids do
      state
    else
      dispatch_authorized_callback(state, callback_id, data, callback)
    end
  end

  defp dispatch_callback(state, _callback), do: state

  defp dispatch_authorized_callback(state, callback_id, data, callback) do
    message = Map.get(callback, "message", %{})
    chat_id = get_in(message, ["chat", "id"]) || state.chat_id
    thread_id = Map.get(message, "message_thread_id") || state.thread_id
    state = %{state | chat_id: chat_id, thread_id: thread_id}
    _ = Client.answer_callback(state.client, callback_id)

    # Menu workflows (the /model picker) navigate by editing the tapped
    # message in place, so its keyboard must survive until the workflow
    # replaces it. Every other callback retires its keyboard immediately.
    menu_navigation? =
      String.starts_with?(data, "brood:model") or String.starts_with?(data, "brood:qa") or
        String.starts_with?(data, "brood:attach")

    if not menu_navigation? and is_integer(chat_id) and is_integer(message["message_id"]) do
      _ = Client.clear_keyboard(state.client, chat_id, message["message_id"])
    end

    menu_id = if menu_navigation?, do: message["message_id"], else: nil
    state = dispatch_callback_data(data, %{state | menu_message_id: menu_id})
    %{state | menu_message_id: nil}
  end

  defp dispatch_callback_data("brood:agent:" <> agent_id, state) do
    case Enum.find(list_agents(state.agents), &(agent_id(&1) == agent_id)) do
      nil ->
        send_text(state, "That agent is no longer available.")
        state

      agent ->
        state = bind(reset_stream(state), agent_id)
        send_text(state, "Switched to #{agent_label(agent)}.")
        state
    end
  end

  defp dispatch_callback_data("brood:daemon:restart", state),
    do: dispatch_text("/daemon restart", state)

  defp dispatch_callback_data("brood:daemon:restart_telegram", state),
    do: dispatch_text("/daemon restart_telegram", state)

  defp dispatch_callback_data("brood:fast:" <> value, state),
    do: dispatch_text("/fast " <> value, state)

  defp dispatch_callback_data("brood:orchestrator:" <> rest, state) do
    case String.split(rest, ":", parts: 2) do
      [value, target_agent_id] when target_agent_id != "" ->
        if state.agent_id == target_agent_id do
          dispatch_text("/orchestrator " <> value, state)
        else
          send_text(
            state,
            "That orchestrator menu is for a different agent. Run /orchestrator for the active agent."
          )

          state
        end

      [value] ->
        dispatch_text("/orchestrator " <> value, state)

      _ ->
        send_text(state, "Invalid orchestrator mode. Use /orchestrator on or /orchestrator off.")
        state
    end
  end

  defp dispatch_callback_data("brood:effort:" <> level, state),
    do: dispatch_text("/effort " <> level, state)

  defp dispatch_callback_data("brood:qa:" <> action, %{question: %{} = question} = state) do
    current = current_question(question)

    case String.split(action, ":", parts: 2) do
      ["pick", index] ->
        case option_at(current, index) do
          nil -> state
          option -> advance_question(state, [option.label])
        end

      ["toggle", index] ->
        case option_at(current, index) do
          nil ->
            state

          option ->
            selected = toggle(question.selected, option.label)
            show_question(%{state | question: %{question | selected: selected}})
        end

      ["done"] ->
        labels =
          current.options
          |> Enum.map(& &1.label)
          |> Enum.filter(&MapSet.member?(question.selected, &1))

        advance_question(state, labels)

      ["other"] ->
        edit_question(state, "✍️ Just type your answer as a normal message.", nil)
        %{state | question: nil}

      ["dismiss"] ->
        edit_question(state, "Question dismissed. It stays pending — reply anytime.", nil)
        %{state | question: nil}

      _ ->
        state
    end
  end

  defp dispatch_callback_data("brood:qa:" <> _action, state), do: state

  defp dispatch_callback_data("brood:model-provider:" <> provider, state),
    do: show_model_page(state, provider, 0)

  defp dispatch_callback_data("brood:model-page:" <> rest, state) do
    case String.split(rest, ":", parts: 2) do
      [provider, page] ->
        show_model_page(state, provider, String.to_integer(page))

      _ ->
        state
    end
  rescue
    ArgumentError -> state
  end

  defp dispatch_callback_data("brood:model-continue:" <> key, state) do
    state = ensure_binding(state)

    case String.split(key, "/", parts: 2) do
      [provider, model] when provider != "" and model != "" ->
        apply_model_switch(state, provider, model)

      _ ->
        send_text(state, "Could not change the model: invalid selection.")
    end

    state
  end

  defp dispatch_callback_data("brood:model-cancel", state) do
    send_menu(state, "Model switch cancelled.", nil)
    state
  end

  defp dispatch_callback_data("brood:model:" <> selection, state),
    do: dispatch_text("/model " <> selection, state)

  defp dispatch_callback_data("brood:permission:" <> mode, state)
       when mode in ["allow_all", "approve", "manual"],
       do: dispatch_text("/permission " <> mode, state)

  defp dispatch_callback_data("brood:attach:page:" <> page_str, state) do
    show_attach_page(state, int_or_zero(page_str))
  end

  defp dispatch_callback_data("brood:attach:pick:" <> rest, state) do
    case String.split(rest, ":") do
      [page_str, offset_str] ->
        pick_attach(state, int_or_zero(page_str), int_or_zero(offset_str))

      _ ->
        state
    end
  end

  defp dispatch_callback_data("brood:attach:cancel", state) do
    send_attach_menu(state, "Attach cancelled.", nil)
    state
  end

  defp dispatch_callback_data("brood:" <> command, state)
       when command in [
              "new",
              "status",
              "permission",
              "model",
              "fast",
              "orchestrator",
              "compact",
              "stop"
            ] do
    dispatch_text("/" <> command, state)
  end

  defp dispatch_callback_data(_data, state), do: state

  defp dispatch_message_text(text, message, state) do
    trimmed = String.trim(text)

    case pending_secret(state) do
      nil ->
        dispatch_text(trimmed, state)

      _pending when trimmed == "/cancel" ->
        case cancel_secret(state.agents, state.agent_id) do
          :ok ->
            :ok

          {:ok, _conversation} ->
            :ok

          {:error, _reason} ->
            send_text(state, "Brood Agent could not cancel the secret request.")
        end

        state

      _pending ->
        cond do
          get_in(message, ["chat", "type"]) != "private" ->
            send_text(state, "Secret values are accepted only in a private Telegram chat.")

          delete_secret_message(state, message) != :ok ->
            send_text(
              state,
              "Brood Agent could not delete that message, so the secret was not stored. Rotate it before retrying."
            )

          true ->
            case store_secret(state.agents, state.agent_id, text) do
              :ok ->
                :ok

              {:ok, _conversation} ->
                :ok

              {:error, _reason} ->
                send_text(
                  state,
                  "Brood Agent could not store that secret. Rotate it before retrying."
                )
            end
        end

        state
    end
  end

  defp pending_secret(%{agent_id: agent_id} = state) when is_binary(agent_id) do
    case snapshot(state.agents, agent_id) do
      {:ok, conversation} -> field(conversation, :pending_secret)
      {:error, _reason} -> nil
    end
  end

  defp pending_secret(_state), do: nil

  defp delete_secret_message(state, %{"message_id" => message_id}) when is_integer(message_id),
    do: Client.delete_message(state.client, state.chat_id, message_id)

  defp delete_secret_message(_state, _message), do: {:error, :missing_message_id}

  defp dispatch_text("", state), do: state

  defp dispatch_text("/new", state) do
    case create_agent(state.agents) do
      {:ok, %{id: agent_id}} ->
        state = bind(reset_stream(state), agent_id)

        lines =
          case snapshot(state.agents, agent_id) do
            {:ok, snapshot} ->
              model = model_label(field(snapshot, :provider), field(snapshot, :model))
              ["Started a new Brood agent.", "Agent: #{agent_id}", "Model: #{model}"]

            _ ->
              ["Started a new Brood agent.", "Agent: #{agent_id}"]
          end

        send_text(state, Enum.join(lines, "\n"))
        state

      {:error, reason} ->
        send_text(state, "Could not create an agent: #{reason}")
        state
    end
  end

  defp dispatch_text("/agents", state), do: dispatch_text("/attach", state)

  defp dispatch_text("/agents " <> query, state), do: dispatch_text("/attach " <> query, state)

  defp dispatch_text("/attach", state) do
    show_attach_page(state, 0)
  end

  defp dispatch_text("/attach " <> raw_query, state) do
    query = String.trim(raw_query)

    agents =
      list_agents(state.agents) |> Enum.reject(&(field(&1, :archived) == true))

    case resolve_attach(agents, query) do
      {:ok, agent} ->
        id = agent_id(agent)
        state = bind(state, id)

        send_text(
          state,
          "Attached to #{agent_label(agent)} (#{field(agent, :status) || "unknown"})."
        )

        state

      {:ambiguous, matches} ->
        send_text(state, "Ambiguous \"/attach #{query}\":\n\n" <> ambiguous_matches(matches))
        state

      :none ->
        send_text(state, "No conversation matches \"#{query}\". Run /attach to list.")
        state
    end
  end

  defp dispatch_text("/status", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        status = field(snapshot, :status) || "unknown"
        model = model_label(field(snapshot, :provider), field(snapshot, :model))
        lines = ["Active agent: #{state.agent_id}", "Status: #{status}", "Model: #{model}"]

        lines =
          if field(snapshot, :orchestrator) == true,
            do: lines ++ ["Orchestrator: on"],
            else: lines

        lines =
          case context_line(state) do
            nil -> lines
            line -> lines ++ [line]
          end

        send_text(state, Enum.join(lines, "\n"))

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/tail", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, agent_snapshot} ->
        case last_assistant_text(field(agent_snapshot, :messages) || []) do
          nil -> send_text(state, "No assistant messages yet.")
          text -> send_text(state, text)
        end

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/permission", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        mode = field(snapshot, :permission_mode) || Brood.Server.Permission.default_mode()
        send_text(state, "Permission mode: #{mode}", permission_menu())

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/permission " <> mode, state) do
    state = ensure_binding(state)
    mode = String.trim(mode)

    cond do
      mode not in ["allow_all", "approve", "manual"] ->
        send_text(
          state,
          "Invalid permission mode. Use allow_all, approve, or manual.",
          permission_menu()
        )

      not is_binary(state.agent_id) ->
        send_text(state, "No active agent.")

      true ->
        case update_metadata(state.agents, state.agent_id, %{permission_mode: mode}) do
          {:ok, _agent} ->
            send_text(state, "Permission mode set to #{mode}.")

          {:error, reason} ->
            send_text(state, "Could not change permission mode: #{reason}")
        end
    end

    state
  end

  defp dispatch_text("/daemon", state) do
    send_text(state, daemon_status_text(state), daemon_menu())
    state
  end

  defp dispatch_text("/daemon restart", state) do
    send_text(state, "♻️ Restarting the entire Brood Agent daemon…")
    Process.send_after(self(), :restart_daemon, 100)
    state
  end

  defp dispatch_text("/daemon restart_telegram", state) do
    send_text(state, "♻️ Restarting the Telegram bridge…")
    send(self(), :restart_bridge)
    state
  end

  defp dispatch_text("/fast", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        enabled = field(snapshot, :fast_mode) == true
        model = model_label(field(snapshot, :provider), field(snapshot, :model))
        status = if enabled, do: "on", else: "off"
        send_text(state, "Fast mode: #{status}\nModel: #{model}", fast_mode_menu(enabled))

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/fast " <> value, state) do
    state = ensure_binding(state)
    value = value |> String.trim() |> String.downcase()

    cond do
      not is_binary(state.agent_id) ->
        send_text(state, "No active agent.")

      value not in ["on", "off"] ->
        send_text(state, "Invalid fast mode. Use /fast on or /fast off.")

      true ->
        enabled = value == "on"

        case update_metadata(state.agents, state.agent_id, %{fast_mode: enabled}) do
          {:ok, _agent} -> send_text(state, "Fast mode set to #{value} for this model.")
          {:error, reason} -> send_text(state, "Could not change fast mode: #{reason}")
        end
    end

    state
  end

  defp dispatch_text("/orchestrator", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        enabled = field(snapshot, :orchestrator) == true
        status = if enabled, do: "on", else: "off"

        send_text(
          state,
          "Orchestrator mode: #{status}",
          orchestrator_menu(enabled, state.agent_id)
        )

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/orchestrator " <> value, state) do
    state = ensure_binding(state)
    value = value |> String.trim() |> String.downcase()

    cond do
      not is_binary(state.agent_id) ->
        send_text(state, "No active agent.")

      value not in ["on", "off"] ->
        send_text(state, "Invalid orchestrator mode. Use /orchestrator on or /orchestrator off.")

      true ->
        enabled = value == "on"

        case update_metadata(state.agents, state.agent_id, %{orchestrator: enabled}) do
          {:ok, _agent} -> send_text(state, "Orchestrator mode set to #{value}.")
          {:error, reason} -> send_text(state, "Could not change orchestrator mode: #{reason}")
        end
    end

    state
  end

  @effort_levels ["low", "medium", "high", "xhigh"]

  defp dispatch_text("/effort", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        current = field(snapshot, :effort) || "medium"

        send_text(
          state,
          "Current effort: #{current}
Use /effort <low|medium|high|xhigh> to change it.",
          effort_menu(current)
        )

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/effort " <> level, state) do
    state = ensure_binding(state)
    level = level |> String.trim() |> String.downcase()

    cond do
      not is_binary(state.agent_id) ->
        send_text(state, "No active agent.")

      level == "" ->
        dispatch_text("/effort", state)

      level not in @effort_levels ->
        send_text(state, "Invalid effort. Use low, medium, high, or xhigh.")

      true ->
        case update_metadata(state.agents, state.agent_id, %{effort: level}) do
          {:ok, _agent} -> send_text(state, "Effort set to #{level}.")
          {:error, reason} -> send_text(state, "Could not change effort: #{reason}")
        end
    end

    state
  end

  defp dispatch_text("/model", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        current = model_label(field(snapshot, :provider), field(snapshot, :model))

        send_menu(
          state,
          "Current model: #{current}\nChoose a provider, or use /model <provider/model>.",
          provider_menu(state, snapshot)
        )

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/model " <> selection, state) do
    state = ensure_binding(state)
    selection = String.trim(selection)

    cond do
      not is_binary(state.agent_id) ->
        send_text(state, "No active agent.")

      selection == "" ->
        dispatch_text("/model", state)

      true ->
        case model_selection(state, selection) do
          {:ok, provider, model} ->
            if claude_session_choice_needed?(state, provider, model) do
              send_menu(
                state,
                "No compatible Claude Code session exists for #{model}. How should Claude Code enter this conversation?",
                claude_session_menu(provider, model)
              )
            else
              apply_model_switch(state, provider, model)
            end

          {:error, message} ->
            send_text(state, message)
        end
    end

    state
  end

  defp dispatch_text("/limit", state) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        send_text(state, limit_status(field(snapshot, :provider), field(snapshot, :model)))

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp dispatch_text("/limit " <> args, state) do
    state = ensure_binding(state)

    case limit_args(args) do
      [] ->
        dispatch_text("/limit", state)

      [value] ->
        with true <- is_binary(state.agent_id) || :no_agent,
             {:ok, limit} <- parse_context_limit(value) do
          case update_metadata(state.agents, state.agent_id, %{context_limit: limit}) do
            {:ok, agent} ->
              label = model_label(field(agent, :provider), field(agent, :model))
              send_text(state, limit_receipt(limit, label))

            {:error, reason} ->
              send_text(state, limit_error(reason))
          end
        else
          :no_agent -> send_text(state, "No active agent.")
          {:error, message} -> send_text(state, message)
        end

      [selection, value] ->
        with [provider, model] when provider != "" and model != "" <-
               String.split(selection, "/", parts: 2),
             {:ok, limit} <- parse_context_limit(value) do
          case put_context_limit(state.agents, provider, model, limit) do
            {:ok, _result} -> send_text(state, limit_receipt(limit, selection))
            {:error, reason} -> send_text(state, limit_error(reason))
          end
        else
          {:error, message} -> send_text(state, message)
          _ -> send_text(state, "Specify the model as provider/model. " <> @limit_usage)
        end

      _ ->
        send_text(state, @limit_usage)
    end

    state
  end

  defp dispatch_text("/compact" <> focus, state) do
    state = ensure_binding(state)

    focus =
      case String.trim(focus) do
        "" -> nil
        text -> text
      end

    case state.agent_id && compact(state.agents, state.agent_id, focus) do
      {:ok, _} ->
        # compact/3 only starts the asynchronous summarizer. The ordered
        # conversation events below report its real start and terminal outcome.
        %{state | pending_compaction_agent_id: state.agent_id}

      {:error, reason} ->
        send_text(state, "Could not compact the conversation: #{reason}")
        state

      nil ->
        send_text(state, "No active agent.")
        state
    end
  end

  defp dispatch_text("/stop", state) do
    state = state |> ensure_binding() |> cancel_turn_draft_delivery()
    if state.agent_id, do: cancel(state.agents, state.agent_id)
    send_text_async(state, "Stopped the current response.")
    state
  end

  defp dispatch_text("/version", state) do
    send_text(state, "Brood Agent server " <> Brood.Server.Update.current_version())
    state
  end

  # /start is Telegram's canonical conversation opener (sent by the Start
  # button on first contact). Greet as Brood Agent without attaching the
  # control keyboard — that stays behind /menu.
  defp dispatch_text("/start", state) do
    send_text(
      state,
      "Brood Agent. Send a message to get started.\nUse /help for commands."
    )

    state
  end

  defp dispatch_text("/help", state) do
    send_text(
      state,
      "/new — start a new agent\n/attach — attach to a conversation\n/status — show active agent\n/tail — show the last assistant message\n/permission — show or set REPL permission mode\n/model — show or change the model\n/effort — show or set reasoning effort\n/fast — show or toggle fast mode\n/orchestrator — show or toggle orchestrator mode\n/daemon — daemon status and controls\n/limit [provider/model] [300k|default] — show or set the context limit\n/compact [focus] — compact conversation context\n/stop — stop the response\n/version — show the server version\n/help — show commands"
    )

    state
  end

  defp dispatch_text(text, state) do
    case normalize_command(text) do
      command when command != text ->
        dispatch_text(command, state)

      "/" <> _command ->
        send_text(state, "Unknown command. Use /help.")
        state

      _ ->
        state = ensure_binding(state)

        case state.agent_id && steer_message(state.agents, state.agent_id, text) do
          {:ok, _conversation} ->
            :ok

          {:error, reason} ->
            send_text(state, "Brood Agent could not accept that message: #{reason}")

          nil ->
            send_text(state, "Brood Agent could not create an agent.")
        end

        state
    end
  end

  defp normalize_command("/" <> command = text) do
    case String.split(command, ~r/\s+/, parts: 2) do
      [head | tail] ->
        case String.split(head, "@", parts: 2) do
          [base, username] when base != "" and username != "" ->
            if base in Enum.map(@commands, & &1.command) do
              case tail do
                [args] when args != "" -> "/" <> base <> " " <> args
                _ -> "/" <> base
              end
            else
              text
            end

          _ ->
            text
        end

      _ ->
        text
    end
  end

  defp normalize_command(text), do: text

  defp ensure_binding(%{agent_id: nil} = state) do
    case create_agent(state.agents) do
      {:ok, %{id: agent_id}} -> bind(state, agent_id)
      {:error, _reason} -> state
    end
  end

  defp ensure_binding(state), do: state

  defp bind(state, agent_id) do
    binding = %{
      "agent_id" => agent_id,
      "chat_id" => state.chat_id,
      "thread_id" => state.thread_id
    }

    case Store.save(state.binding_store, %{"binding" => binding}) do
      :ok ->
        state |> Map.put(:agent_id, agent_id) |> reconcile_typing()

      {:error, reason} ->
        log_telegram_error("binding save", reason)
        state
    end
  end

  defp restore_binding(state, %{"agent_id" => id} = binding) when is_binary(id) do
    case snapshot(state.agents, id) do
      {:ok, snapshot} ->
        running? = field(snapshot, :status) == "running"

        state
        |> Map.put(:agent_id, id)
        |> Map.put(:chat_id, binding["chat_id"])
        |> Map.put(:thread_id, binding["thread_id"])
        |> Map.put(:run_active, running?)
        |> Map.update!(:agent_summaries, &Map.put(&1, id, %{id: id, parent_id: nil}))
        |> Map.update!(:running_ids, fn ids ->
          if running?, do: MapSet.put(ids, id), else: MapSet.delete(ids, id)
        end)
        |> Map.put(:tree_active, false)

      _ ->
        state
    end
  end

  defp restore_binding(state, _binding), do: state

  defp reconcile_agent_snapshot(state, agents) do
    previous_ids = state.agent_summaries |> Map.keys() |> MapSet.new()

    summaries =
      Map.new(agents, fn agent ->
        {field(agent, :id), agent}
      end)
      |> Map.delete(nil)

    pending_ids = MapSet.difference(state.running_ids, previous_ids)

    snapshot_running_ids =
      agents
      |> Enum.filter(&(field(&1, :status) == "running"))
      |> Enum.map(&field(&1, :id))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    state
    |> Map.put(:agent_summaries, summaries)
    |> Map.put(:running_ids, MapSet.union(pending_ids, snapshot_running_ids))
    |> reconcile_typing()
  end

  defp observe_agent_activity(state, %{agent_id: id, event: "run.started"}) do
    state |> Map.update!(:running_ids, &MapSet.put(&1, id)) |> reconcile_typing()
  end

  defp observe_agent_activity(state, %{agent_id: id, event: event})
       when event in [
              "run.completed",
              "run.cancelled",
              "run.failed",
              "agent.crashed",
              "assistant.completed",
              "assistant.cancelled",
              "assistant.failed"
            ] do
    state |> Map.update!(:running_ids, &MapSet.delete(&1, id)) |> reconcile_typing()
  end

  defp observe_agent_activity(state, _event), do: state

  defp reconcile_typing(state) do
    active? = bound_tree_active?(state)

    cond do
      active? and not state.tree_active ->
        state = %{state | tree_active: true}
        send_typing(state)
        schedule_typing(state)

      active? ->
        state |> Map.put(:tree_active, true) |> schedule_typing()

      state.tree_active ->
        state |> Map.put(:tree_active, false) |> cancel_typing_timer()

      true ->
        %{state | tree_active: false}
    end
  end

  defp bound_tree_active?(%{agent_id: nil}), do: false

  defp bound_tree_active?(state) do
    Enum.any?(state.running_ids, fn id ->
      descendant_or_self?(id, state.agent_id, state.agent_summaries, MapSet.new())
    end)
  end

  defp descendant_or_self?(id, id, _summaries, _seen), do: true

  defp descendant_or_self?(id, bound_id, summaries, seen) do
    if MapSet.member?(seen, id) do
      false
    else
      case Map.get(summaries, id) do
        nil ->
          false

        summary ->
          case field(summary, :parent_id) do
            parent_id when is_binary(parent_id) ->
              descendant_or_self?(parent_id, bound_id, summaries, MapSet.put(seen, id))

            _ ->
              false
          end
      end
    end
  end

  defp render_event(
         %{event: "conversation.compacting", agent_id: agent_id},
         %{pending_compaction_agent_id: agent_id} = state
       ) do
    send_text(state, "Compacting the active conversation…")
    state
  end

  defp render_event(
         %{event: "conversation.replaced", agent_id: agent_id, conversation: conversation},
         %{pending_compaction_agent_id: agent_id} = state
       ) do
    case compaction_result_text(conversation) do
      nil ->
        state

      text ->
        send_text(state, text)
        %{state | pending_compaction_agent_id: nil}
    end
  end

  defp render_event(
         %{event: "conversation.compact_skipped", agent_id: agent_id} = event,
         %{pending_compaction_agent_id: agent_id} = state
       ) do
    reason = Map.get(event, :reason, "unknown reason")

    text =
      if String.starts_with?(reason, "summarizer failed:") do
        "Could not compact the conversation: #{reason}"
      else
        "Compaction skipped: #{reason}"
      end

    send_text(state, text)
    %{state | pending_compaction_agent_id: nil}
  end

  defp render_event(%{event: "run.started"}, state) do
    %{begin_turn(state) | run_active: true}
  end

  # A steer starts a new user-directed segment inside the same provider run.
  # Settle the message already visible in Telegram, then drop its identity so
  # subsequent deltas open and edit a fresh message.
  defp render_event(%{event: "inbox.steering"}, state) do
    state |> finalize_turn() |> begin_turn()
  end

  defp render_event(%{event: "tool.call.delta"} = event, state) do
    state
    |> stream_tool_call(event.call_id, Map.get(event, :code, ""))
    |> schedule_turn_draft()
  end

  # A tool call truncated by the output cap never executes; drop its forming
  # row so it cannot finalize as a phantom line or be upgraded by a later call.
  defp render_event(%{event: "tool.discarded"} = event, state) do
    state
    |> drop_streaming_tool(event.call_id)
    |> schedule_turn_draft()
  end

  defp render_event(%{event: "permission.approval.started"} = event, state) do
    call_id = resolve_tool_call_id(state.turn_blocks, event.call_id)

    state =
      case call_id do
        nil ->
          put_turn_tool(state, %{
            id: event.call_id,
            description: Map.get(event, :description, "Running Elixir code"),
            status: :reviewing
          })

        ^call_id when call_id == event.call_id ->
          put_turn_tool(state, %{
            id: event.call_id,
            description: Map.get(event, :description, "Running Elixir code"),
            status: :reviewing
          })

        real_id ->
          update_turn_tool(state, real_id, &Map.put(&1, :status, :reviewing))
      end

    schedule_turn_draft(state)
  end

  defp render_event(
         %{event: "permission.approval.completed", outcome: "approved"} = event,
         state
       ) do
    resolved = resolve_tool_call_id(state.turn_blocks, event.call_id) || event.call_id

    state
    |> update_turn_tool(resolved, &Map.put(&1, :status, :running))
    |> schedule_turn_draft()
  end

  defp render_event(%{event: "permission.approval.completed"} = event, state) do
    status = if event.outcome == "denied", do: :review_denied, else: :review_error
    resolved = resolve_tool_call_id(state.turn_blocks, event.call_id) || event.call_id

    state
    |> update_turn_tool(resolved, &Map.put(&1, :status, status))
    |> schedule_turn_draft()
  end

  defp render_event(%{event: "tool.started"} = event, state) do
    state
    |> put_turn_tool(%{
      id: event.call_id,
      description: Map.get(event, :description, "Running Elixir code"),
      status: :running
    })
    |> schedule_turn_draft()
  end

  defp render_event(%{event: "tool.completed"} = event, state) do
    status = if event.status == "failure", do: :error, else: :complete

    state
    |> update_turn_tool(event.call_id, fn
      %{status: review_status} = call when review_status in [:review_denied, :review_error] ->
        call

      call ->
        call
        |> Map.put(:status, status)
        |> Map.put(:description, Map.get(event, :description, call.description))
    end)
    |> schedule_turn_draft()
  end

  defp render_event(%{event: "assistant.delta", text: delta}, state) when is_binary(delta) do
    if String.trim(delta) == "" and not has_open_prose?(state) do
      state
    else
      state |> append_prose(delta) |> schedule_turn_draft()
    end
  end

  # A durable assistant message settles a segment of the turn. The whole turn is
  # persisted as one message when the run completes, so this only heals the
  # streamed block with the authoritative text and keeps the live draft flowing.
  defp render_event(%{event: "message.completed", text: text}, state) when is_binary(text) do
    state =
      if String.trim(text) == "" do
        state
      else
        state |> settle_prose(text) |> schedule_turn_draft()
      end

    send_typing(state)
    schedule_typing(state)
  end

  defp render_event(%{event: "assistant.completed", message: nil}, state) do
    %{cancel_draft_timer(state) | run_active: false} |> finalize_turn()
  end

  defp render_event(%{event: "assistant.completed", message: %{text: text}}, state) do
    %{cancel_draft_timer(state) | run_active: false}
    |> settle_prose(text)
    |> finalize_turn()
  end

  defp render_event(%{event: "secret.pending", secret: payload}, state) do
    text =
      SecretRequest.render(payload) <>
        "\n\nReply with the value in this private chat. Telegram receives it before Brood Agent can delete it; use the terminal for highly sensitive values.\nUse /cancel to decline."

    send_text(state, text)
    state
  end

  defp render_event(%{event: "secret.cleared"}, state) do
    send_text(state, "🔐 Secret request cleared.")
    state
  end

  defp render_event(%{event: "question.pending", question: payload}, state) do
    state = retire_question(state)

    show_question(%{
      state
      | question: %{
          payload: payload,
          index: 0,
          answers: [],
          selected: MapSet.new(),
          message_id: nil
        }
    })
  end

  # The pending question resolved elsewhere (typed reply, another surface).
  defp render_event(%{event: "question.cleared"}, state), do: retire_question(state)

  defp render_event(%{event: "assistant.cancelled"}, state) do
    %{state | run_active: false} |> finalize_turn()
  end

  defp render_event(%{event: "agent.crashed"} = event, state) do
    state = %{state | run_active: false} |> finalize_turn()
    summary = event |> Map.get(:reason, "unknown") |> crash_summary()
    send_text(state, "⚠️ The agent process crashed: #{summary}\nSend any message to restart it.")
    state
  end

  defp render_event(%{event: "assistant.failed"} = event, state) do
    state = %{state | run_active: false} |> finalize_turn()
    reason = event |> Map.get(:error, "unknown provider error") |> crash_summary()
    send_text(state, "⚠️ Brood Agent could not complete that request: #{reason}")
    state
  end

  defp render_event(_event, state), do: state

  defp compaction_result_text(conversation) do
    conversation
    |> field(:messages)
    |> List.wrap()
    |> Enum.reverse()
    |> Enum.find_value(fn message ->
      text = field(message, :text)

      if field(message, :role) == "system" and is_binary(text) and
           String.starts_with?(text, "✂ Context compacted") do
        text
      end
    end)
  end

  # ---- Per-turn rendering -------------------------------------------------
  # A turn accumulates in one ordered timeline and is paged below Telegram's
  # 4096 UTF-16-unit ceiling.
  @turn_page_units 4000

  defp begin_turn(state) do
    state
    |> cancel_draft_timer()
    |> Map.merge(%{
      turn_blocks: [],
      turn_draft_id: nil,
      turn_preview_id: nil,
      turn_draft_disabled: false,
      draft_timer: nil,
      turn_generation: state.turn_generation + 1
    })
  end

  defp append_prose(state, delta) do
    blocks =
      case List.last(state.turn_blocks) do
        %{kind: :prose, sealed: false} = block ->
          List.replace_at(
            state.turn_blocks,
            length(state.turn_blocks) - 1,
            %{block | text: block.text <> delta}
          )

        _ ->
          state.turn_blocks ++ [%{kind: :prose, text: delta, sealed: false}]
      end

    %{state | turn_blocks: blocks}
  end

  defp has_open_prose?(%{turn_blocks: blocks}) do
    case List.last(blocks) do
      %{kind: :prose, sealed: false, text: text} -> String.trim(text) != ""
      _ -> false
    end
  end

  # The authoritative text for the current segment heals lossy deltas. Seal the
  # open prose block so the next delta starts a fresh block after any tools;
  # dedupe when the final text was already committed by an earlier boundary.
  defp settle_prose(state, text) do
    blocks = state.turn_blocks

    open_idx =
      blocks
      |> Enum.with_index()
      |> Enum.filter(fn {b, _i} -> b.kind == :prose and b.sealed == false end)
      |> List.last()
      |> case do
        nil -> nil
        {_b, i} -> i
      end

    blocks =
      cond do
        open_idx != nil ->
          block = Enum.at(blocks, open_idx)
          List.replace_at(blocks, open_idx, %{block | text: text, sealed: true})

        match?(%{kind: :prose, text: ^text}, List.last(blocks)) ->
          blocks

        true ->
          blocks ++ [%{kind: :prose, text: text, sealed: true}]
      end

    %{state | turn_blocks: blocks}
  end

  defp put_turn_tool(state, call) do
    %{state | turn_blocks: put_tool_in_blocks(state.turn_blocks, call)}
  end

  defp put_tool_in_blocks(blocks, call) do
    case tool_block_index(blocks, call.id) do
      nil ->
        case List.last(blocks) do
          %{kind: :tools} = block ->
            List.replace_at(
              blocks,
              length(blocks) - 1,
              %{block | calls: upgrade_tool_call(block.calls, call)}
            )

          _ ->
            blocks ++ [%{kind: :tools, calls: [call]}]
        end

      idx ->
        block = Enum.at(blocks, idx)
        List.replace_at(blocks, idx, %{block | calls: upgrade_tool_call(block.calls, call)})
    end
  end

  defp update_turn_tool(state, call_id, fun) do
    case tool_block_index(state.turn_blocks, call_id) do
      nil ->
        state

      idx ->
        block = Enum.at(state.turn_blocks, idx)
        calls = Enum.map(block.calls, fn c -> if c.id == call_id, do: fun.(c), else: c end)
        %{state | turn_blocks: List.replace_at(state.turn_blocks, idx, %{block | calls: calls})}
    end
  end

  defp stream_tool_call(state, call_id, delta) do
    case tool_block_index(state.turn_blocks, call_id) do
      nil ->
        put_turn_tool(state, %{
          id: call_id,
          code: delta,
          description: ToolDescription.streaming(delta),
          status: :streaming
        })

      idx ->
        block = Enum.at(state.turn_blocks, idx)

        calls =
          Enum.map(block.calls, fn
            %{id: ^call_id} = c ->
              code = Map.get(c, :code, "") <> delta
              %{c | code: code, description: ToolDescription.streaming(code)}

            c ->
              c
          end)

        %{state | turn_blocks: List.replace_at(state.turn_blocks, idx, %{block | calls: calls})}
    end
  end

  defp drop_streaming_tool(state, call_id) do
    blocks =
      Enum.flat_map(state.turn_blocks, fn
        %{kind: :tools, calls: calls} = block ->
          case Enum.reject(calls, &(&1.id == call_id and &1.status == :streaming)) do
            [] -> []
            kept -> [%{block | calls: kept}]
          end

        block ->
          [block]
      end)

    %{state | turn_blocks: blocks}
  end

  defp tool_block_index(blocks, call_id) do
    Enum.find_index(blocks, fn
      %{kind: :tools, calls: calls} -> Enum.any?(calls, &(&1.id == call_id))
      _ -> false
    end)
  end

  # The Claude Code bridge generates its own "bridge-N" call_ids that differ
  # from the Anthropic tool_use id already registered by tool.started, so
  # classifier events arrive under an unknown id. Rather than creating a
  # phantom duplicate, resolve to the most recent active tool entry. For
  # providers whose classifier and tool lifecycle share the same call_id this
  # returns that id unchanged.
  defp resolve_tool_call_id(blocks, call_id) do
    if tool_block_index(blocks, call_id) != nil do
      call_id
    else
      blocks
      |> Enum.reverse()
      |> Enum.find_value(fn
        %{kind: :tools, calls: calls} ->
          calls
          |> Enum.reverse()
          |> Enum.find_value(fn
            %{id: id, status: status}
            when status in [:running, :streaming, :reviewing] ->
              id

            _ ->
              nil
          end)

        _ ->
          nil
      end)
    end
  end

  # Replace a forming (:streaming) row in place when a later lifecycle event
  # arrives under a different call id, so provider id churn between the argument
  # stream and execution cannot leave a stray forming row behind.
  defp upgrade_tool_call(calls, call) do
    cond do
      Enum.any?(calls, &(&1.id == call.id)) ->
        put_tool_call(calls, call)

      call.status != :streaming and Enum.any?(calls, &(&1.status == :streaming)) ->
        index =
          Enum.count(calls) - 1 - Enum.find_index(Enum.reverse(calls), &(&1.status == :streaming))

        List.replace_at(calls, index, call)

      true ->
        calls ++ [call]
    end
  end

  defp put_tool_call(calls, call) do
    case Enum.find_index(calls, &(&1.id == call.id)) do
      nil -> calls ++ [call]
      index -> List.replace_at(calls, index, call)
    end
  end

  defp render_turn(blocks) do
    blocks
    |> Enum.map(fn
      %{kind: :prose, text: text} -> String.trim_trailing(text)
      %{kind: :tools, calls: calls} -> Render.render_activity(calls)
    end)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  # The first content opens the draft immediately for responsiveness; later
  # updates are throttled, and a pending keep-alive is replaced by the shorter
  # delta interval so streaming stays live.
  defp schedule_turn_draft(state) do
    cond do
      # Both transports use the isolated delivery queue so Telegram HTTP cannot
      # delay polling or command handling. Rich drafts remain explicit opt-in;
      # the default opens one normal message and edits it in place.
      state.chat_id == nil or state.chat_id <= 0 ->
        state

      state.turn_draft_disabled ->
        state

      state.turn_draft_id == nil ->
        open_turn_draft(state)

      match?({_ref, _timer, :keepalive}, state.draft_timer) ->
        state |> cancel_draft_timer() |> schedule_turn_draft()

      state.draft_timer == nil ->
        reference = make_ref()

        timer =
          Process.send_after(self(), {:flush_rich_draft, reference}, state.draft_interval_ms)

        %{state | draft_timer: {reference, timer, :delta}}

      true ->
        state
    end
  end

  defp open_turn_draft(state) do
    markdown = render_turn(state.turn_blocks)

    if String.trim(markdown) == "" do
      state
    else
      draft_id = System.unique_integer([:positive, :monotonic])

      state
      |> Map.put(:turn_draft_id, draft_id)
      |> enqueue_delivery(%{
        kind: :draft,
        turn: state.turn_generation,
        draft_id: draft_id,
        markdown: markdown,
        message_id: state.turn_preview_id
      })
      |> schedule_rich_draft_keepalive()
    end
  end

  defp flush_rich_draft(%{turn_draft_id: nil} = state), do: state

  defp flush_rich_draft(state) do
    state
    |> enqueue_delivery(%{
      kind: :draft,
      turn: state.turn_generation,
      draft_id: state.turn_draft_id,
      markdown: render_turn(state.turn_blocks),
      message_id: state.turn_preview_id
    })
    |> schedule_rich_draft_keepalive()
  end

  # Rich Message drafts have no cancellation method; drop local ownership and
  # let the ephemeral preview expire once the durable message is sent.
  defp dismiss_turn_draft(state), do: %{cancel_draft_timer(state) | turn_draft_id: nil}

  # Persist the whole turn as one message, paging only when it exceeds
  # Telegram's 4096 UTF-16-unit ceiling; a rate-limited send is retained so the
  # error-recovery path redelivers it.
  defp finalize_turn(state) do
    markdown = render_turn(state.turn_blocks)
    draft_id = state.turn_draft_id
    preview_message_id = state.turn_preview_id
    rich_drafts_enabled = state.rich_drafts_enabled
    state = dismiss_turn_draft(state)

    if String.trim(markdown) == "" do
      reset_stream(state)
    else
      job = %{
        kind: :final,
        turn: state.turn_generation,
        draft_id: draft_id,
        preview_message_id: preview_message_id,
        rich_drafts_enabled: rich_drafts_enabled,
        markdown: markdown,
        pages: paginate_units(markdown, @turn_page_units)
      }

      state
      |> clear_turn_stream()
      |> enqueue_delivery(job)
    end
  end

  defp persist_turn_pages(state, pages) do
    Enum.reduce_while(pages, :ok, fn page, :ok ->
      case send_response(state, page) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp cancel_turn_draft_delivery(state) do
    turn = state.turn_generation
    draft_id = state.turn_draft_id
    preview_message_id = state.turn_preview_id
    markdown = render_turn(state.turn_blocks)
    rich_drafts_enabled = state.rich_drafts_enabled

    state =
      state
      |> drop_queued_draft(turn)
      |> dismiss_turn_draft()
      |> clear_turn_stream()
      |> Map.put(:turn_draft_disabled, true)
      |> Map.put(:turn_generation, turn + 1)

    state =
      case state.delivery_task do
        %{task: %Task{} = task, job: %{kind: :draft, turn: ^turn}} ->
          _ = Task.shutdown(task, :brutal_kill)
          %{state | delivery_task: nil}

        _ ->
          state
      end

    if not rich_drafts_enabled and is_integer(preview_message_id) and
         String.trim(markdown) != "" do
      enqueue_delivery(state, %{
        kind: :final,
        turn: turn,
        draft_id: draft_id,
        preview_message_id: preview_message_id,
        rich_drafts_enabled: false,
        markdown: markdown,
        pages: paginate_units(markdown, @turn_page_units)
      })
    else
      pump_delivery(state)
    end
  end

  # Delivery is deliberately single-flight. Durable jobs retain FIFO order while
  # draft pressure collapses to the newest snapshot, so a slow Telegram request
  # cannot grow an unbounded task set or block the Bot mailbox.
  defp enqueue_delivery(state, %{kind: :draft} = job) do
    job = with_delivery_context(state, job)

    state
    |> Map.put(:delivery_draft, job)
    |> pump_delivery()
  end

  defp enqueue_delivery(state, %{kind: :final} = job) do
    job = with_delivery_context(state, job)

    pending_draft =
      case state.delivery_draft do
        %{turn: turn} when turn <= job.turn -> nil
        draft -> draft
      end

    state
    |> Map.put(:delivery_draft, pending_draft)
    |> Map.update!(:delivery_finals, &:queue.in(job, &1))
    |> pump_delivery()
  end

  defp enqueue_delivery(state, %{kind: :recovery} = job) do
    job = with_delivery_context(state, job)

    state
    |> Map.update!(:delivery_finals, &:queue.in(job, &1))
    |> pump_delivery()
  end

  defp pump_delivery(%{delivery_task: %{}} = state), do: state

  defp pump_delivery(state) do
    case :queue.out(state.delivery_finals) do
      {{:value, job}, rest} ->
        state |> Map.put(:delivery_finals, rest) |> start_delivery(job)

      {:empty, _queue} ->
        case state.delivery_draft do
          nil -> state
          job -> state |> Map.put(:delivery_draft, nil) |> start_delivery(job)
        end
    end
  end

  defp with_delivery_context(state, job) do
    job
    |> Map.merge(Map.take(state, [:client, :chat_id, :thread_id]))
    |> Map.put_new(:rich_drafts_enabled, state.rich_drafts_enabled)
  end

  defp start_delivery(state, job) do
    task =
      Task.Supervisor.async_nolink(Brood.Server.TaskSupervisor, fn ->
        execute_delivery(job)
      end)

    %{state | delivery_task: %{task: task, job: job}}
  end

  defp execute_delivery(%{kind: :draft, rich_drafts_enabled: true} = job) do
    Client.send_rich_draft(job.client, job.chat_id, job.thread_id, job.draft_id, job.markdown)
  end

  defp execute_delivery(%{kind: :draft, message_id: nil} = job) do
    Client.send_draft(job.client, job.chat_id, job.thread_id, job.markdown)
  end

  defp execute_delivery(%{kind: :draft} = job) do
    Client.edit_message(job.client, job.chat_id, job.message_id, job.markdown)
  end

  defp execute_delivery(%{kind: :final, preview_message_id: message_id} = job)
       when is_integer(message_id) do
    Client.settle_message(job.client, job.chat_id, job.thread_id, message_id, job.markdown)
  end

  defp execute_delivery(%{kind: :final} = job) do
    persist_turn_pages(job, job.pages)
  end

  defp execute_delivery(%{kind: :recovery} = job) do
    Client.send_message(job.client, job.chat_id, job.thread_id, job.text)
  end

  defp finish_delivery(state, %{kind: :draft} = job, {:ok, message_id})
       when is_integer(message_id) do
    state
    |> propagate_preview_id(job, message_id)
    |> maybe_store_preview_id(job, message_id)
  end

  defp finish_delivery(state, %{kind: :draft}, :ok), do: state

  defp finish_delivery(state, %{kind: :draft} = job, {:error, _reason}) do
    if current_draft_job?(state, job) do
      state
      |> drop_queued_draft(job.turn)
      |> cancel_draft_timer()
      |> Map.put(:turn_draft_disabled, true)
    else
      state
    end
  end

  defp finish_delivery(state, %{kind: :final}, :ok), do: state

  defp finish_delivery(state, %{kind: :final} = job, {:error, reason}) do
    state
    |> Map.put(:pending_response, job.markdown)
    |> telegram_delivery_failed("final response", reason)
  end

  defp finish_delivery(state, %{kind: :recovery} = job, :ok) do
    if get_in(state, [:telegram_error_incident, :id]) == job.incident_id do
      log_telegram_recovery(state, job.incident, job.warn?, job.text)

      state =
        if job.warn?,
          do: Map.put(state, :last_telegram_warning_at, System.monotonic_time(:millisecond)),
          else: state

      state
      |> Map.put(:telegram_error, nil)
      |> Map.put(:telegram_error_incident, nil)
      |> Map.put(:pending_response, nil)
      |> Map.put(:recovery_queued, false)
    else
      state
    end
  end

  defp finish_delivery(state, %{kind: :recovery} = job, {:error, reason}) do
    if get_in(state, [:telegram_error_incident, :id]) == job.incident_id do
      state
      |> Map.put(:recovery_queued, false)
      |> telegram_delivery_failed("recovery notification", reason)
    else
      state
    end
  end

  defp maybe_store_preview_id(state, job, message_id) do
    if current_draft_job?(state, job),
      do: %{state | turn_preview_id: message_id},
      else: state
  end

  defp propagate_preview_id(state, job, message_id) do
    delivery_draft =
      case state.delivery_draft do
        %{turn: turn, draft_id: draft_id} = queued
        when turn == job.turn and draft_id == job.draft_id ->
          Map.put(queued, :message_id, message_id)

        queued ->
          queued
      end

    finals =
      state.delivery_finals
      |> :queue.to_list()
      |> Enum.map(fn
        %{kind: :final, turn: turn, draft_id: draft_id} = queued
        when turn == job.turn and draft_id == job.draft_id ->
          Map.put(queued, :preview_message_id, message_id)

        queued ->
          queued
      end)
      |> :queue.from_list()

    %{state | delivery_draft: delivery_draft, delivery_finals: finals}
  end

  defp current_draft_job?(state, job) do
    state.turn_generation == job.turn and state.turn_draft_id == job.draft_id
  end

  defp drop_queued_draft(%{delivery_draft: %{turn: turn}} = state, turn),
    do: %{state | delivery_draft: nil}

  defp drop_queued_draft(state, _turn), do: state

  defp paginate_units(text, limit) do
    if utf16_len(text) <= limit do
      [text]
    else
      graphemes = String.graphemes(text)
      idx = grapheme_split_index(graphemes, limit)
      {head_gs, tail_gs} = Enum.split(graphemes, idx)
      nl = last_newline_index(head_gs)

      {head_gs, tail_gs} =
        if nl && nl >= div(idx, 2) do
          {Enum.take(head_gs, nl), Enum.drop(head_gs, nl + 1) ++ tail_gs}
        else
          {head_gs, tail_gs}
        end

      [Enum.join(head_gs) | paginate_units(Enum.join(tail_gs), limit)]
    end
  end

  defp grapheme_split_index(graphemes, limit) do
    graphemes
    |> Enum.reduce_while({0, 0}, fn g, {count, units} ->
      gu = utf16_len(g)
      if units + gu > limit, do: {:halt, {count, units}}, else: {:cont, {count + 1, units + gu}}
    end)
    |> elem(0)
    |> max(1)
  end

  defp last_newline_index(graphemes) do
    graphemes
    |> Enum.with_index()
    |> Enum.reduce(nil, fn {g, i}, acc -> if g == "\n", do: i, else: acc end)
  end

  defp utf16_len(binary) do
    div(byte_size(:unicode.characters_to_binary(binary, :utf8, {:utf16, :little})), 2)
  end

  defp clear_turn_stream(state) do
    %{
      state
      | turn_blocks: [],
        turn_draft_id: nil,
        turn_preview_id: nil,
        turn_draft_disabled: false,
        draft_timer: nil,
        assistant_draft: "",
        boundary_settled_text: nil,
        rich_draft_id: nil,
        rich_draft_disabled: false,
        tool_calls: [],
        tool_message_id: nil,
        tool_message_text: nil,
        sealed_tool_batches: [],
        tool_publish_timer: nil
    }
  end

  defp clear_stream(state), do: %{clear_turn_stream(state) | pending_response: nil}

  defp reset_stream(state), do: state |> cancel_draft_timer() |> clear_stream()

  defp schedule_rich_draft_keepalive(%{draft_timer: nil, run_active: true} = state) do
    reference = make_ref()
    timer = Process.send_after(self(), {:flush_rich_draft, reference}, state.draft_keepalive_ms)
    %{state | draft_timer: {reference, timer, :keepalive}}
  end

  defp schedule_rich_draft_keepalive(state), do: state

  defp cancel_typing_timer(state) do
    cancel_timer(state.typing_timer)
    %{state | typing_timer: nil}
  end

  defp cancel_draft_timer(state) do
    cancel_timer(state.draft_timer)
    %{state | draft_timer: nil}
  end

  defp schedule_typing(%{typing_timer: nil, tree_active: true} = state) do
    reference = make_ref()
    timer = Process.send_after(self(), {:renew_typing, reference}, state.typing_interval_ms)
    %{state | typing_timer: {reference, timer}}
  end

  defp schedule_typing(state), do: state

  defp send_typing(%{chat_id: nil}), do: :ok
  defp send_typing(state), do: Client.send_typing(state.client, state.chat_id, state.thread_id)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer({_reference, timer}), do: Process.cancel_timer(timer)
  defp cancel_timer({_reference, timer, _kind}), do: Process.cancel_timer(timer)

  defp send_response(_state, ""), do: :ok
  defp send_response(%{chat_id: nil}, _text), do: :ok

  # A draft is only a preview; the final response must be persisted with
  # sendRichMessage (Rich Markdown), degrading to chunked Telegram HTML when
  # the rich send fails. The fallback result is checked so a fully failed
  # delivery is loud in the log instead of a silently missing reply.
  defp send_response(state, text) do
    case Client.send_rich_message(state.client, state.chat_id, state.thread_id, text) do
      {:ok, _message_id} ->
        :ok

      {:error, reason} ->
        if Client.retry_after(reason) do
          {:error, reason}
        else
          log_telegram_error("rich message", reason)

          case send_text(state, text) do
            :ok -> :ok
            {:error, fallback} -> {:error, fallback}
          end
        end
    end
  end

  defp telegram_delivery_failed(state, operation, reason) do
    incident = update_telegram_error_incident(state, operation, reason)
    retry_in_ms = max(Client.retry_after(reason) || 1, 1) * 1_000

    Logger.error(
      "Telegram chat delivery failed; pausing delivery " <>
        "diagnostic=#{incident.id} operation=#{inspect(operation)} " <>
        "attempt=#{incident.attempts} retry_in_ms=#{retry_in_ms} " <>
        "agent_id=#{inspect(state.agent_id)} pending_response=#{state.pending_response != nil} " <>
        "turn_draft=#{is_integer(state.turn_draft_id)} turn_blocks=#{length(state.turn_blocks)} " <>
        "reason=#{telegram_reason_summary(reason)}"
    )

    state
    |> Map.put(:telegram_error, state.telegram_error || reason)
    |> Map.put(:telegram_error_incident, incident)
    |> schedule_telegram_error(reason)
  end

  defp update_telegram_error_incident(state, operation, reason) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state, :telegram_error_incident) do
      nil ->
        %{
          id: telegram_diagnostic_id(),
          started_at_ms: now,
          first_operation: operation,
          last_operation: operation,
          attempts: 1,
          last_reason: telegram_reason_summary(reason)
        }

      incident ->
        %{
          incident
          | last_operation: operation,
            attempts: incident.attempts + 1,
            last_reason: telegram_reason_summary(reason)
        }
    end
  end

  defp telegram_error_incident(state) do
    Map.get(state, :telegram_error_incident) ||
      %{
        id: telegram_diagnostic_id(),
        started_at_ms: System.monotonic_time(:millisecond),
        first_operation: "unknown",
        last_operation: "unknown",
        attempts: 1,
        last_reason: telegram_reason_summary(state.telegram_error)
      }
  end

  defp log_telegram_recovery(state, incident, warn?, text) do
    elapsed_ms = max(System.monotonic_time(:millisecond) - incident.started_at_ms, 0)

    Logger.info(
      "Telegram chat delivery resumed " <>
        "diagnostic=#{incident.id} elapsed_ms=#{elapsed_ms} attempts=#{incident.attempts} " <>
        "first_operation=#{inspect(incident.first_operation)} " <>
        "last_operation=#{inspect(incident.last_operation)} " <>
        "warning_sent=#{warn? and is_binary(text)} " <>
        "pending_response_delivered=#{state.pending_response != nil} " <>
        "last_reason=#{incident.last_reason}"
    )
  end

  defp telegram_diagnostic_id do
    timestamp = System.system_time(:millisecond) |> Integer.to_string(36) |> String.downcase()
    unique = System.unique_integer([:positive]) |> Integer.to_string(36) |> String.downcase()
    "tg-#{timestamp}-#{unique}"
  end

  defp telegram_reason_summary(reason) do
    reason
    |> inspect(limit: 20, printable_limit: 500)
    |> String.replace(~r/\\s+/, " ")
    |> String.slice(0, 500)
  end

  defp schedule_telegram_error(%{recovery_queued: true} = state, _reason), do: state

  defp schedule_telegram_error(%{telegram_error_timer: timer} = state, _reason)
       when not is_nil(timer),
       do: state

  defp schedule_telegram_error(state, reason) do
    delay = max(Client.retry_after(reason) || 1, 1) * 1_000
    reference = make_ref()
    timer = Process.send_after(self(), {:report_telegram_error, reference}, delay)

    %{
      state
      | telegram_error: state.telegram_error || reason,
        telegram_error_timer: {reference, timer}
    }
  end

  # Control-plane failures (long-poll 409s, webhook cleanup, offset writes)
  # stay in the log. Only a failed send/edit may page the bound chat, and
  # even then at most once per cooldown window. Pending responses are always
  # delivered regardless. Map.get keeps this hot-load safe against live
  # state predating the key.
  defp telegram_warning_due?(state) do
    case Map.get(state, :last_telegram_warning_at) do
      nil -> true
      at -> System.monotonic_time(:millisecond) - at >= @telegram_error_warning_cooldown_ms
    end
  end

  defp telegram_error_text(reason, incident) do
    message =
      cond do
        Client.conflict?(reason) ->
          "⚠️ Another process is already polling this Telegram bot. " <>
            "Telegram allows only one getUpdates caller per bot token, so this Brood backed off. " <>
            "Stop the other Brood, Pilot, or test using the same token."

        Client.retry_after(reason) ->
          "⚠️ Telegram temporarily rate-limited Brood Agent, so this response was delayed."

        true ->
          "⚠️ Brood Agent hit a Telegram delivery error. Some live updates may have been delayed; delivery has resumed."
      end

    message <> " Diagnostic reference: `#{incident.id}`."
  end

  # Rising edge only: one chat notice when a 409 conflict starts, then silence
  # until a poll succeeds again. A persistent second poller must not page every retry.
  defp notify_getupdates_conflict(state, reason) do
    cond do
      not Client.conflict?(reason) ->
        state

      Map.get(state, :telegram_conflict) == true ->
        state

      not is_integer(state.chat_id) ->
        %{state | telegram_conflict: true}

      true ->
        text = telegram_error_text(reason, telegram_error_incident(state))

        _ = Client.send_message(state.client, state.chat_id, state.thread_id, text)
        %{state | telegram_conflict: true}
    end
  end

  defp default_tool_publish_interval do
    if Application.get_env(:brood_server, :environment) == :test,
      do: 0,
      else: @tool_publish_interval_ms
  end

  # A draft is a throttled live preview; tests assert exact draft traffic, so
  # they flush immediately unless a test pins an interval to exercise coalescing.
  defp default_rich_drafts_enabled do
    Application.get_env(:brood_server, :telegram_rich_drafts_enabled, false)
  end

  defp default_draft_interval do
    if Application.get_env(:brood_server, :environment) == :test,
      do: 0,
      else: @draft_interval_ms
  end

  defp crash_summary(reason) when is_binary(reason) do
    reason |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 200)
  end

  defp crash_summary(reason), do: reason |> inspect() |> String.slice(0, 200)

  defp send_text(state, text, markup \\ nil)
  defp send_text(%{chat_id: nil}, _text, _markup), do: :ok

  defp send_text(state, text, markup),
    do:
      Client.send_message(state.client, state.chat_id, state.thread_id, text,
        reply_markup: markup
      )

  defp send_text_async(%{chat_id: nil}, _text), do: :ok

  defp send_text_async(state, text) do
    _ =
      Task.Supervisor.start_child(Brood.Server.TaskSupervisor, fn ->
        send_text(state, text)
      end)

    :ok
  end

  defp permission_menu do
    %{
      inline_keyboard: [
        [
          button("Allow all", "brood:permission:allow_all"),
          button("Approve for me", "brood:permission:approve"),
          button("Manual", "brood:permission:manual")
        ]
      ]
    }
  end

  # A bare model name keeps the agent's current provider; provider/model is
  # explicit. The switch itself is validated by Agents.update_metadata (context
  # fit, live-conversation reload), so the bot only resolves the target here.
  defp model_selection(state, selection) do
    case String.split(selection, "/", parts: 2) do
      [provider, model] when provider != "" and model != "" ->
        {:ok, provider, model}

      _ ->
        case snapshot(state.agents, state.agent_id) do
          {:ok, snapshot} ->
            case field(snapshot, :provider) do
              provider when is_binary(provider) and provider != "" ->
                {:ok, provider, selection}

              _ ->
                {:error, "Specify the model as provider/model."}
            end

          _ ->
            {:error, "Specify the model as provider/model."}
        end
    end
  end

  defp model_label(provider, model) do
    cond do
      is_binary(provider) and provider != "" and is_binary(model) -> "#{provider}/#{model}"
      is_binary(model) and model != "" -> model
      true -> "unknown"
    end
  end

  # Live context accounting for the bound agent: used/limit tokens plus the
  # usage percentage, rendered only when the agent process can report it. A
  # never-run or vanished agent produces no line rather than a misleading zero.
  defp context_line(%{agent_id: agent_id, agents: agents}) when is_binary(agent_id) do
    case context(agents, agent_id) do
      %{used: used, limit: limit, used_pct: used_pct}
      when is_integer(used) and is_integer(limit) and is_number(used_pct) ->
        "Context: #{used_pct}% (#{format_tokens(used)}/#{format_tokens(limit)} tokens)"

      _ ->
        nil
    end
  end

  defp context_line(_state), do: nil

  defp context(module, id) do
    module.context(id)
  catch
    :exit, _reason -> nil
  end

  defp format_tokens(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.codepoints()
    |> Enum.chunk_every(3)
    |> Enum.map(&Enum.join/1)
    |> Enum.join(",")
    |> String.reverse()
  end

  defp invoke_daemon_restart(fun) when is_function(fun, 0), do: fun.()
  defp invoke_daemon_restart(nil), do: request_daemon_restart()

  defp request_daemon_restart do
    Application.get_env(:brood_server, :daemon_restart, fn -> System.stop(75) end).()
  end

  defp daemon_status_text(state) do
    {wall_clock_ms, _} = :erlang.statistics(:wall_clock)
    uptime_min = div(wall_clock_ms, 60_000)
    version = Application.spec(:brood_server, :vsn) |> to_string()
    memory_mb = Float.round(:erlang.memory(:total) / 1_048_576, 1)

    agents_line =
      try do
        "Agents: " <> agent_runtime_summary(state.agents.list())
      rescue
        _ -> "Agents: " <> agent_runtime_summary([])
      catch
        :exit, _ -> "Agents: " <> agent_runtime_summary([])
      end

    Enum.join(
      [
        "Daemon v#{version}",
        "Uptime: #{div(uptime_min, 60)}h #{rem(uptime_min, 60)}m",
        "Memory: #{memory_mb} MB",
        agents_line,
        "Bound agent: #{state.agent_id || "none"}"
      ],
      "\n"
    )
  end

  # Shared fleet vocabulary with the TUI (`formatAgentRuntime`): non-archived
  # agents as "N working · M idle". "working" is status "running"; archived /
  # inactive agents are omitted. Never "active" (that word meant the whole
  # non-archived total and read as "102 idle" to operators).
  defp agent_runtime_summary(agents) when is_list(agents) do
    visible = Enum.reject(agents, &(field(&1, :archived) == true))
    working = Enum.count(visible, &(field(&1, :status) == "running"))
    idle = length(visible) - working
    "#{working} working · #{idle} idle"
  end

  defp daemon_menu do
    %{
      inline_keyboard: [
        [button("♻️ Restart entire daemon", "brood:daemon:restart")],
        [button("Restart Telegram bridge only", "brood:daemon:restart_telegram")]
      ]
    }
  end

  defp fast_mode_menu(enabled) do
    on_label = if enabled, do: "✓ On", else: "On"
    off_label = if enabled, do: "Off", else: "✓ Off"
    %{inline_keyboard: [[button(on_label, "brood:fast:on"), button(off_label, "brood:fast:off")]]}
  end

  defp orchestrator_menu(enabled, agent_id) do
    on_label = if enabled, do: "✓ On", else: "On"
    off_label = if enabled, do: "Off", else: "✓ Off"
    on_data = orchestrator_callback_data("on", agent_id)
    off_data = orchestrator_callback_data("off", agent_id)

    %{
      inline_keyboard: [
        [button(on_label, on_data), button(off_label, off_data)]
      ]
    }
  end

  defp orchestrator_callback_data(value, agent_id)
       when is_binary(agent_id) and agent_id != "" do
    scoped = "brood:orchestrator:" <> value <> ":" <> agent_id
    if byte_size(scoped) <= 64, do: scoped, else: "brood:orchestrator:" <> value
  end

  defp orchestrator_callback_data(value, _agent_id), do: "brood:orchestrator:" <> value

  defp effort_menu(current) do
    rows =
      Enum.map(@effort_levels, fn level ->
        label = if level == current, do: "✓ " <> level, else: level
        [button(label, "brood:effort:" <> level)]
      end)

    %{inline_keyboard: rows}
  end

  @models_per_page 8
  @attach_per_page 8

  # The model picker is a two-step workflow rendered into a single message:
  # providers first (with model counts), then that provider's models,
  # paginated. Telegram keyboards cannot filter, so a flat catalog list
  # becomes unusable as soon as more than a handful of models exist, and
  # sending a fresh message per navigation step clutters the chat.
  defp provider_menu(state, snapshot) do
    current_provider = field(snapshot, :provider)
    choices = available_model_choices(state)
    providers = choices |> Enum.map(&field(&1, :provider)) |> Enum.uniq() |> Enum.take(20)
    counts = Enum.frequencies_by(choices, &field(&1, :provider))

    buttons =
      Enum.map(providers, fn provider ->
        mark = if provider == current_provider, do: "✓ ", else: ""
        label = "#{mark}#{provider} (#{counts[provider]})"
        button(label, "brood:model-provider:" <> provider)
      end)

    if buttons == [] do
      nil
    else
      rows = Enum.chunk_every(buttons, 2)
      %{inline_keyboard: rows ++ [[button("Cancel", "brood:model-cancel")]]}
    end
  end

  defp show_model_page(state, provider, page) do
    state = ensure_binding(state)

    case state.agent_id && snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        current = model_label(field(snapshot, :provider), field(snapshot, :model))

        case provider_model_menu(state, snapshot, provider, page) do
          nil ->
            send_menu(
              state,
              "No available models for #{provider}.",
              provider_menu(state, snapshot)
            )

          menu ->
            send_menu(state, "Current model: #{current}\nChoose a #{provider} model:", menu)
        end

      _ ->
        send_text(state, "No active agent.")
    end

    state
  end

  defp provider_model_menu(state, snapshot, provider, page) do
    current = {field(snapshot, :provider), field(snapshot, :model)}

    models =
      state
      |> available_model_choices()
      |> Enum.filter(&(field(&1, :provider) == provider))

    pages = max(div(length(models) + @models_per_page - 1, @models_per_page), 1)
    page = page |> max(0) |> min(pages - 1)

    rows =
      models
      |> Enum.slice(page * @models_per_page, @models_per_page)
      |> Enum.map(fn choice ->
        model = field(choice, :model)
        key = "#{provider}/#{model}"
        label = if {provider, model} == current, do: "✓ " <> model, else: model
        [button(label, "brood:model:" <> key)]
      end)

    if rows == [] do
      nil
    else
      nav =
        if pages > 1 do
          [
            [
              button("‹ Prev", "brood:model-page:#{provider}:#{max(page - 1, 0)}"),
              button("#{page + 1}/#{pages}", "brood:model-page:#{provider}:#{page}"),
              button("Next ›", "brood:model-page:#{provider}:#{min(page + 1, pages - 1)}")
            ]
          ]
        else
          []
        end

      back = [button("← Providers", "brood:model"), button("Cancel", "brood:model-cancel")]
      %{inline_keyboard: rows ++ nav ++ [back]}
    end
  end

  # --- Clarifying questions (Brood.ask) ---
  #
  # One Telegram message walks every question in the ask: options are inline
  # buttons (toggles + Done for multiselect), each step edits the message in
  # place, and the collected answers submit as one ordinary user message —
  # the server treats any user message as the answer.

  defp current_question(%{payload: %{questions: questions}, index: index}),
    do: Enum.at(questions, index)

  defp option_at(nil, _index), do: nil

  defp option_at(question, index) do
    case Integer.parse(index) do
      {value, ""} -> Enum.at(question.options, value)
      _ -> nil
    end
  end

  defp toggle(selected, label) do
    if MapSet.member?(selected, label),
      do: MapSet.delete(selected, label),
      else: MapSet.put(selected, label)
  end

  defp show_question(%{question: %{} = question} = state) do
    current = current_question(question)
    total = length(question.payload.questions)

    progress = if total > 1, do: " (#{question.index + 1}/#{total})", else: ""

    options =
      current.options
      |> Enum.with_index(1)
      |> Enum.map(fn {option, number} ->
        case option.description do
          nil -> "#{number}. #{option.label}"
          description -> "#{number}. #{option.label} — #{description}"
        end
      end)

    hint =
      if current.multi_select,
        do: "Toggle options, then press Done — or just type a reply.",
        else: "Tap an option — or just type a reply."

    # Same contract as the terminal panel and the transcript prose: the header
    # is a title line above the question.
    title = if current.header in [nil, ""], do: [], else: [current.header]

    text = Enum.join(title ++ ["❓ #{current.question}#{progress}"] ++ options ++ [hint], "\n")
    markup = question_markup(current, question.selected)

    case question.message_id do
      nil ->
        case Client.send_menu(state.client, state.chat_id, state.thread_id, text, markup) do
          {:ok, message_id} ->
            %{state | question: %{question | message_id: message_id}}

          {:error, reason} ->
            report_telegram_error("question send", reason)
            %{state | question: nil}
        end

      message_id when is_integer(message_id) ->
        _ = Client.edit_menu(state.client, state.chat_id, message_id, text, markup)
        state
    end
  end

  defp question_markup(current, selected) do
    option_rows =
      current.options
      |> Enum.with_index()
      |> Enum.map(fn {option, index} ->
        if current.multi_select do
          mark = if MapSet.member?(selected, option.label), do: "☑ ", else: "☐ "
          [button(mark <> option.label, "brood:qa:toggle:#{index}")]
        else
          [button(option.label, "brood:qa:pick:#{index}")]
        end
      end)

    done_row = if current.multi_select, do: [[button("Done", "brood:qa:done")]], else: []
    footer = [[button("✍️ Other", "brood:qa:other"), button("Dismiss", "brood:qa:dismiss")]]
    %{inline_keyboard: option_rows ++ done_row ++ footer}
  end

  defp advance_question(%{question: %{} = question} = state, labels) do
    current = current_question(question)
    answers = question.answers ++ [{current, labels}]

    if question.index + 1 < length(question.payload.questions) do
      show_question(%{
        state
        | question: %{
            question
            | index: question.index + 1,
              answers: answers,
              selected: MapSet.new()
          }
      })
    else
      submit_answers(state, answers)
    end
  end

  defp submit_answers(state, answers) do
    text =
      answers
      |> Enum.map(fn {question, labels} ->
        value = if labels == [], do: "(no selection)", else: Enum.join(labels, ", ")
        "#{question.header || question.question}: #{value}"
      end)
      |> Enum.join("; ")

    case state.agent_id && steer_message(state.agents, state.agent_id, text) do
      {:ok, _} -> edit_question(state, "✅ #{text}", nil)
      {:error, reason} -> edit_question(state, "Could not send the answer: #{reason}", nil)
      nil -> edit_question(state, "No active agent to answer.", nil)
    end

    %{state | question: nil}
  end

  defp edit_question(%{question: %{message_id: message_id}} = state, text, markup)
       when is_integer(message_id) do
    _ = Client.edit_menu(state.client, state.chat_id, message_id, text, markup)
    state
  end

  defp edit_question(state, text, markup), do: send_text(state, text, markup) && state

  # A resolved or superseded question retires its keyboard so stale buttons
  # cannot submit a second answer.
  defp retire_question(%{question: %{message_id: message_id}} = state)
       when is_integer(message_id) do
    _ = Client.edit_menu(state.client, state.chat_id, message_id, "✅ Question answered.", nil)
    %{state | question: nil}
  end

  defp retire_question(state), do: %{state | question: nil}

  # Menu text goes through the in-place edit when a menu message is being
  # navigated; a failed edit (deleted or aged-out message) degrades to a
  # fresh message rather than losing the workflow.
  defp send_menu(state, text, markup) do
    with id when is_integer(id) <- state.menu_message_id,
         :ok <- Client.edit_menu(state.client, state.chat_id, id, text, markup) do
      :ok
    else
      _ -> send_text(state, text, markup)
    end
  end

  defp apply_model_switch(state, provider, model) do
    case update_metadata(state.agents, state.agent_id, %{provider: provider, model: model}) do
      {:ok, _agent} ->
        send_menu(state, "Model changed to #{model_label(provider, model)}.", nil)

      {:error, reason} ->
        send_menu(state, "Could not change the model: #{reason}", nil)
    end
  end

  # Switching a non-empty conversation onto a Claude Code model it was not
  # created with must be an explicit choice: seed a fresh Claude session from
  # the current history, or back out.
  defp claude_session_choice_needed?(state, "claude_code", model) do
    case snapshot(state.agents, state.agent_id) do
      {:ok, snapshot} ->
        current = {field(snapshot, :provider), field(snapshot, :model)}
        messages = field(snapshot, :messages) || []

        compatible? =
          field(snapshot, :claude_session_compatible) == true and
            field(snapshot, :claude_session_model) == model

        # Claude Code to Claude Code keeps the native session: no entry choice.
        elem(current, 0) != "claude_code" and messages != [] and not compatible?

      _ ->
        false
    end
  end

  defp claude_session_choice_needed?(_state, _provider, _model), do: false

  defp claude_session_menu(provider, model) do
    key = "#{provider}/#{model}"

    %{
      inline_keyboard: [
        [button("Continue", "brood:model-continue:" <> key)],
        [button("Cancel", "brood:model-cancel")]
      ]
    }
  end

  # Catalog fetches cross the network; a failure must degrade to a text-only
  # reply instead of crashing the bot's dispatch loop.
  defp available_model_choices(state) do
    fetch_models(state.models)
    |> Enum.filter(&(field(&1, :available) == true))
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp fetch_models(fun) when is_function(fun, 0), do: fun.()
  defp fetch_models(nil), do: Brood.Server.Provider.Router.available_models(timeout: 5_000)

  defp show_attach_page(state, page) do
    agents = attach_candidates(state)

    if agents == [] do
      send_attach_menu(state, "No conversations to attach to.", nil)
    else
      pages = max(div(length(agents) + @attach_per_page - 1, @attach_per_page), 1)
      page = page |> max(0) |> min(pages - 1)

      page_agents = Enum.slice(agents, page * @attach_per_page, @attach_per_page)

      send_attach_menu(
        state,
        attach_page_text(page, pages, page_agents),
        attach_page_markup(page, pages, page_agents)
      )
    end

    state
  end

  defp pick_attach(state, page, offset) do
    agents = attach_candidates(state)
    pages = max(div(length(agents) + @attach_per_page - 1, @attach_per_page), 1)
    page = page |> max(0) |> min(pages - 1)
    page_agents = Enum.slice(agents, page * @attach_per_page, @attach_per_page)

    case Enum.at(page_agents, offset) do
      nil ->
        show_attach_page(state, page)

      agent ->
        id = agent_id(agent)
        state = bind(state, id)

        send_attach_menu(
          state,
          "Attached to **#{agent_label(agent)}** (`#{field(agent, :status) || "unknown"}`).",
          nil
        )

        state
    end
  end

  # The Agents roster is delivered oldest-first (the TUI bottom-anchors it and
  # re-sorts); a top-down menu reads better newest-first, so flip it here.
  defp attach_candidates(state) do
    list_agents(state.agents)
    |> Enum.reject(&(field(&1, :archived) == true))
    |> Enum.reverse()
  end

  defp attach_page_text(page, pages, page_agents) do
    header =
      if pages > 1,
        do: "**Attach to a conversation** — page #{page + 1}/#{pages}",
        else: "**Attach to a conversation**"

    rows =
      page_agents
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {agent, index} ->
        name = md_escape(agent_label(agent))
        status = field(agent, :status) || "?"
        origin = md_escape(attach_origin(agent))
        preview = md_escape(field(agent, :preview) || "")

        line = "**#{index}.** **#{name}** · `#{status}` · #{origin}"
        if preview == "", do: line, else: line <> "\n_" <> preview <> "_"
      end)

    Enum.join([header, "", rows], "\n")
  end

  defp attach_page_markup(page, pages, page_agents) do
    number_rows =
      page_agents
      |> Enum.with_index()
      |> Enum.chunk_every(4)
      |> Enum.map(fn chunk ->
        Enum.map(chunk, fn {_agent, offset} ->
          button(Integer.to_string(offset + 1), "brood:attach:pick:#{page}:#{offset}")
        end)
      end)

    nav =
      if pages > 1,
        do: [
          [
            button("‹ Prev", "brood:attach:page:#{max(page - 1, 0)}"),
            button("#{page + 1}/#{pages}", "brood:attach:page:#{page}"),
            button("Next ›", "brood:attach:page:#{min(page + 1, pages - 1)}")
          ]
        ],
        else: []

    %{inline_keyboard: number_rows ++ nav ++ [[button("Cancel", "brood:attach:cancel")]]}
  end

  defp send_attach_menu(state, markdown, markup) do
    with id when is_integer(id) <- state.menu_message_id,
         :ok <- Client.edit_rich_menu(state.client, state.chat_id, id, markdown, markup) do
      :ok
    else
      _ ->
        Client.send_rich_menu(state.client, state.chat_id, state.thread_id, markdown, markup)
    end
  end

  defp int_or_zero(str) do
    case Integer.parse(str) do
      {n, _} when n > 0 -> n
      _ -> 0
    end
  end

  defp md_escape(text) when is_binary(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("_", "\\_")
    |> String.replace("*", "\\*")
    |> String.replace("`", "\\`")
  end

  defp md_escape(nil), do: ""

  defp ambiguous_matches(matches) do
    Enum.map_join(matches, "\n", fn agent ->
      "- #{agent_label(agent)} (#{agent_id(agent)})"
    end)
  end

  defp attach_origin(agent) do
    cond do
      field(agent, :subagent) == true ->
        "subagent"

      field(agent, :channel_owner) == "telegram" ->
        "telegram"

      is_binary(field(agent, :project_root)) and field(agent, :project_root) != "" ->
        Path.basename(field(agent, :project_root))

      true ->
        "terminal"
    end
  end

  defp resolve_attach(agents, query), do: resolve_attach_by_identity(agents, query)

  defp resolve_attach_by_identity(agents, query) do
    down = String.downcase(query)

    cond do
      match?({:ok, _}, find_by_id(agents, query)) ->
        find_by_id(agents, query)

      match?({:ok, _}, find_by_name(agents, down)) ->
        find_by_name(agents, down)

      true ->
        case Enum.filter(agents, &String.contains?(String.downcase(agent_label(&1)), down)) do
          [] -> :none
          [agent] -> {:ok, agent}
          many -> {:ambiguous, many}
        end
    end
  end

  defp find_by_id(agents, id), do: find_single(Enum.filter(agents, &(agent_id(&1) == id)))

  defp find_by_name(agents, down),
    do: find_single(Enum.filter(agents, &(String.downcase(agent_label(&1)) == down)))

  defp find_single([agent]), do: {:ok, agent}
  defp find_single(_), do: :none

  defp button(text, data), do: %{text: text, callback_data: data}
  defp agent_id(agent), do: field(agent, :id)

  defp agent_label(agent) do
    name = field(agent, :name)
    id = agent_id(agent) || "unknown"
    label = if is_binary(name) and name != "", do: name, else: id
    label |> String.graphemes() |> Enum.take(48) |> Enum.join()
  end

  defp field(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp field(_value, _key), do: nil

  # The last message the assistant actually sent, skipping reasoning/tool
  # rows and any trailing user turn, so /tail recovers a reply even when
  # Telegram delivery of the original dropped or was delayed.
  defp last_assistant_text(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn message ->
      if field(message, :role) == "assistant" do
        case field(message, :text) do
          text when is_binary(text) ->
            case String.trim(text) do
              "" -> nil
              trimmed -> trimmed
            end

          _ ->
            nil
        end
      end
    end)
  end

  defp warn_on_error(:ok, _operation), do: :ok

  defp warn_on_error({:error, reason}, operation),
    do: log_telegram_error(operation, reason)

  defp chat_delivery_operation?(operation) when is_binary(operation),
    do: operation not in @control_plane_operations

  defp chat_delivery_operation?(_operation), do: false

  defp log_telegram_error(operation, reason) do
    Logger.warning("Telegram #{operation} failed: #{inspect(reason)}")
    :ok
  end

  defp report_telegram_error(operation, reason) do
    send(self(), {:telegram_delivery_error, operation, reason})
    :ok
  end

  defp subscribe_agents(state) do
    case subscribe(state.agents) do
      :ok -> {:ok, monitor_agents_service(state)}
      {:error, _reason} = error -> error
    end
  end

  defp monitor_agents_service(%{agents: Agents} = state) do
    case Process.whereis(Agents) do
      pid when is_pid(pid) -> %{state | agents_monitor: Process.monitor(pid)}
      nil -> state
    end
  end

  defp monitor_agents_service(state), do: state

  defp schedule_agents_resubscribe(%{agents_retry_timer: nil} = state) do
    timer = Process.send_after(self(), :resubscribe_agents, state.retry_ms)
    %{state | agents_retry_timer: timer}
  end

  defp schedule_agents_resubscribe(state), do: state

  defp subscribe(module) do
    module.subscribe(self())
  catch
    :exit, reason -> {:error, reason}
  end

  defp create_agent(module), do: module.create(channel_owner: "telegram")
  defp list_agents(module), do: module.list()

  defp snapshot(module, id) do
    module.snapshot(id)
  catch
    :exit, _reason ->
      Logger.warning("Telegram agent snapshot unavailable; continuing without the saved binding")
      {:error, :snapshot_unavailable}
  end

  defp store_secret(module, id, value), do: module.store_secret(id, value)
  defp cancel_secret(module, id), do: module.cancel_secret(id)
  defp steer_message(module, id, text), do: module.steer(id, text)
  defp steer_attachments(module, id, text, attachments), do: module.steer(id, text, attachments)
  defp cancel(module, id), do: module.cancel(id)
  defp compact(module, id, nil), do: module.compact(id)
  defp compact(module, id, focus), do: module.compact(id, focus)
  defp update_metadata(module, id, changes), do: module.update_metadata(id, changes)

  defp put_context_limit(module, provider, model, limit),
    do: module.put_context_limit(provider, model, limit)

  defp limit_status(provider, model) do
    override = AgentMetadata.context_limit_override(provider, model)
    catalog = Brood.Server.Provider.Router.context_limit(provider, model)

    [
      "Context limit: #{format_token_limit(override || catalog)}",
      "Catalog: #{format_token_limit(catalog)}",
      "Override: " <> if(override, do: "active", else: "none"),
      "Model: #{model_label(provider, model)}",
      @limit_usage
    ]
    |> Enum.join("\n")
  end

  defp limit_receipt(nil, label), do: "Context limit restored to catalog for #{label}."

  defp limit_receipt(limit, label),
    do: "Context limit set to #{format_token_limit(limit)} for #{label}."

  # "300k tokens" reads naturally; drop one trailing "tokens" word.
  defp limit_args(args) do
    words = String.split(args, ~r/\s+/, trim: true)

    case Enum.split(words, -1) do
      {[_ | _] = rest, [last]} -> if String.downcase(last) == "tokens", do: rest, else: words
      _ -> words
    end
  end

  defp limit_error(reason),
    do: "Could not change the context limit: " <> AgentMetadata.format_error(reason)

  # Mirrors the terminal's parseContextLimit: plain or decimal numbers with at
  # most one k/M suffix, reset words clear the override, and the range matches
  # AgentMetadata.
  defp parse_context_limit(raw) do
    value =
      raw
      |> String.downcase()
      |> String.replace([",", "_"], "")
      |> String.trim()
      |> strip_suffix("tokens")
      |> String.trim()

    {number, multiplier} =
      cond do
        String.ends_with?(value, "m") -> {strip_suffix(value, "m"), 1_000_000}
        String.ends_with?(value, "k") -> {strip_suffix(value, "k"), 1_000}
        true -> {value, 1}
      end

    number = if String.starts_with?(number, "."), do: "0" <> number, else: number

    cond do
      value in ["reset", "default", "clear", "auto", "catalog"] ->
        {:ok, nil}

      match?({_, ""}, Float.parse(number)) ->
        {parsed, ""} = Float.parse(number)
        limit = round(parsed * multiplier)

        if AgentMetadata.valid_context_limit?(limit),
          do: {:ok, limit},
          else: {:error, "Context limit must be between 8k and 10M tokens."}

      true ->
        {:error, "Invalid context limit. " <> @limit_usage}
    end
  end

  defp strip_suffix(value, suffix) do
    if String.ends_with?(value, suffix),
      do: binary_part(value, 0, byte_size(value) - byte_size(suffix)),
      else: value
  end

  defp format_token_limit(nil), do: "unknown"
  defp format_token_limit(n) when rem(n, 1_000_000) == 0, do: "#{div(n, 1_000_000)}M"
  defp format_token_limit(n) when rem(n, 1_000) == 0, do: "#{div(n, 1_000)}k"
  defp format_token_limit(n), do: "#{n} tokens"
end
