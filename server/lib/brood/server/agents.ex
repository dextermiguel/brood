defmodule Brood.Server.Agents do
  @moduledoc false
  use GenServer

  require Logger

  alias Brood.Server.{
    AgentMetadata,
    AgentWorker,
    BackgroundJobs,
    Conversation,
    ConversationRead,
    ConversationStore,
    Curator,
    GitWorktree,
    Soul,
    Template
  }

  alias Brood.Server.Paths
  alias Brood.Server.Provider.Router

  @name __MODULE__
  @default_max_agents 100
  @handoff_countdown_seconds 5
  @handoff_fallback_grace_ms 1_000

  # The hop budget a message carries when nothing upstream set one. A job
  # notification is not a delegation, so it neither spends nor withholds hops:
  # the woken agent gets the same budget a fresh task would.
  @default_hops 8
  @restart_resume_file "restart-resume.json"
  @restart_resume_ttl_seconds 120
  @restart_resume_message "The server was deliberately restarted while you were running. Check your current progress and continue."

  def start_link(_options), do: GenServer.start_link(__MODULE__, %{}, name: @name)

  @doc """
  Records IDs of agents whose live conversation status is currently `"running"`
  to a consume-once file so a deliberate restart can resume them on boot.
  """
  def prepare_restart do
    live_agents =
      inventory()
      |> Enum.filter(fn {_id, pid} -> is_pid(pid) and Process.alive?(pid) end)

    running_ids =
      live_agents
      |> Task.async_stream(
        fn {id, pid} -> if live_running?(pid), do: id, else: nil end,
        max_concurrency: max(length(live_agents), 1),
        timeout: 2_000,
        on_timeout: :kill_task,
        ordered: false
      )
      |> Enum.flat_map(fn
        {:ok, id} when is_binary(id) -> [id]
        _ -> []
      end)
      |> Enum.sort()

    path = restart_resume_path()

    write_result =
      if running_ids == [] do
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end
      else
        payload = %{
          ids: running_ids,
          written_at: DateTime.utc_now() |> DateTime.to_iso8601()
        }

        atomic_write_resume_file(path, Jason.encode!(payload))
      end

    case write_result do
      :ok ->
        Logger.info("restart-resume: recorded #{length(running_ids)} running agent(s)")
        {:ok, running_ids}

      {:error, reason} ->
        Logger.warning("restart-resume: failed to write #{path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp atomic_write_resume_file(path, contents) do
    tmp = path <> ".tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, contents),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, reason}
    end
  end

  defp live_running?(pid) do
    match?(%{status: "running"}, GenServer.call(pid, :snapshot, 1_500))
  catch
    :exit, _ -> false
  end

  def list(scope \\ nil)

  def list(scope) when is_nil(scope) or is_binary(scope) do
    list_with_names(scope) |> elem(0)
  end

  @doc """
  Returns `{summaries, agent_names}` for `scope` while keeping `agent_names`
  daemon-wide (`%{id => name}`) so project-scoped terminals can still resolve
  names of cross-project peers in message envelopes.
  """
  def list_with_names(scope \\ nil)

  def list_with_names(scope) when is_nil(scope) or is_binary(scope) do
    # Copy the inventory under the registry lock; disk and conversation reads
    # belong to the caller, not the process that also handles create and REPL calls.
    {agents, deleted_names} = inventory_with_deleted_names()
    summaries_and_names(agents, scope, deleted_names)
  end

  def inventory, do: GenServer.call(@name, :inventory)

  defp inventory_with_deleted_names, do: GenServer.call(@name, :inventory_with_deleted_names)

  @doc """
  The agents one terminal scope may see: only agents whose project scope equals
  the terminal's. A nil scope - the human terminal client, which never reports
  one - sees the whole roster.
  """
  def in_scope(agents, nil) when is_list(agents), do: agents

  def in_scope(agents, root) when is_list(agents) and is_binary(root) do
    Enum.filter(agents, &same_project?(&1[:project_root], root))
  end

  @doc """
  The single authority for project-scope isolation. An agent sees and messages
  only agents in the same project. Scope is a project root resolved like the
  established harnesses (git repo root of the launch dir); every agent persists a
  concrete root at creation, and a missing/legacy nil self-heals on load, so this
  is a plain equality on canonical roots.
  """
  def same_project?(a, b), do: resolve_scope(a) == resolve_scope(b)
  defp resolve_scope(nil), do: Paths.project_root()
  defp resolve_scope(root) when is_binary(root), do: root

  def create, do: create([])
  def create(channel_owner: "telegram"), do: GenServer.call(@name, {:create_channel, "telegram"})
  def create(template) when is_binary(template), do: GenServer.call(@name, {:create, template})

  # A terminal-created agent belongs to the directory its connection reported;
  # with no scope on record it stays unscoped, exactly like a legacy agent.
  def create(opts) when is_list(opts),
    do:
      GenServer.call(
        @name,
        {:create_new, Keyword.get(opts, :project_root), Keyword.get(opts, :work_root), opts}
      )

  def fork(from_id, through) when is_binary(from_id) and is_integer(through),
    do: GenServer.call(@name, {:fork, from_id, through})

  # Adopt `agent_id` under `parent_id` (or detach it when parent_id is nil).
  # `from` is the caller, used for cross-project scope checks.
  def reparent(from, agent_id, parent_id, opts \\ []),
    do: GenServer.call(@name, {:reparent, from, agent_id, parent_id, opts})

  def capacity, do: GenServer.call(@name, :capacity)

  def delete(id), do: GenServer.call(@name, {:delete, id})

  # Put a live agent to sleep: stop its conversation process but keep the
  # durable transcript and inventory entry. A later ensure_agent/snapshot
  # wakes it. Running agents must settle first so a close cannot tear down
  # an in-flight handoff the way a hard delete would.
  def close(id), do: GenServer.call(@name, {:close, id})

  # Halt an agent's live process - even mid-run - without archiving or
  # deleting it. Files stay on disk; the next message wakes it normally.
  def stop(id), do: GenServer.call(@name, {:stop, id}, 30_000)

  # Kept as a compatibility alias for callers of the original reaper API.
  def reap_empty, do: reap_idle()
  def reap_idle, do: GenServer.call(@name, :reap_idle, 30_000)

  # Deferred self-removal: deleting an agent mid-run would kill its
  # conversation before the final handoff message reaches the user, so
  # retirement waits for the current run to settle first.
  def retire(id) do
    Kernel.spawn(fn -> retire_when_idle(id, 240) end)
    :ok
  end

  defp retire_when_idle(id, attempts) do
    case snapshot(id) do
      {:ok, %{status: "running"}} when attempts > 0 ->
        Process.sleep(500)
        retire_when_idle(id, attempts - 1)

      _ ->
        delete(id)
    end
  end

  def update_metadata(id, changes) do
    if is_map(changes), do: AgentMetadata.warm_codex_for_agent(id, changes)
    result = GenServer.call(@name, {:update_metadata, id, changes}, :infinity)

    # /limit and /auto-compact remember install-wide preferences. Reload every
    # live conversation so the bar and the next run see the new window.
    if match?({:ok, _}, result) and
         (Map.has_key?(changes, :context_limit) or Map.has_key?(changes, :compact_ratio) or
            Map.has_key?(changes, :handoff_ratio)) do
      refresh_live_settings()
    end

    result
  end

  # Named-model /limit write: same preference store, no conversation switch.
  def put_context_limit(provider, model, limit) do
    case AgentMetadata.put_context_limit(provider, model, limit) do
      {:ok, _result} = ok ->
        if Process.whereis(@name), do: refresh_live_settings()
        ok

      error ->
        error
    end
  end

  def set_curator(enabled, onboarding) when is_boolean(enabled) and is_boolean(onboarding),
    do: GenServer.call(@name, {:set_curator, enabled, onboarding}, :infinity)

  # Re-read install-wide context/handoff preferences into every live
  # conversation so a settings-page change updates the open transcript bar.
  def refresh_live_settings, do: GenServer.call(@name, :refresh_live_settings)

  # Reading is durable state: the terminal only sees an agent's replies when it
  # opens that conversation, so the marker lives in metadata and survives
  # restarts instead of being re-derived from a client session.
  def mark_read(id), do: GenServer.call(@name, {:mark_read, id})
  def broadcast_agent_updated(id), do: GenServer.cast(@name, {:broadcast_agent_updated, id})
  def snapshot_and_mark_read(id), do: GenServer.call(@name, {:snapshot_and_mark_read, id}, 30_000)

  # A snapshot never starts execution. Live agents answer from memory; dormant
  # agents answer from the durable journal. Keep the call off GenServer's short
  # default timeout so a large history produces a delayed snapshot, not a
  # dropped terminal response.
  def snapshot(id), do: with_agent(id, :snapshot, 30_000)
  def submit(id, text), do: submit(id, text, [])

  def submit(id, text, attachments) do
    submitted_at = System.monotonic_time()
    with_agent(id, {:submit, text, attachments, submitted_at})
  end

  def post_question(id, payload), do: with_agent(id, {:ask, payload})

  def post_secret(id, payload), do: with_agent(id, {:ask_secret, payload})
  def store_secret(id, value), do: with_agent(id, {:store_secret, value})
  def cancel_secret(id), do: with_agent(id, :cancel_secret)

  def resolve_manual_approval(id, call_id, decision),
    do: with_agent(id, {:resolve_manual_approval, call_id, decision})

  def steer(id), do: with_agent(id, :steer)
  def steer(id, text), do: with_agent(id, {:steer, text, []})
  def steer(id, text, attachments), do: with_agent(id, {:steer, text, attachments})

  # An agent pulling an image into its own vision context is not the user
  # typing: same steering lane, different sender, so the transcript can tell
  # them apart.
  def see(id, caption, attachments), do: with_agent(id, {:see, caption, attachments})
  def unqueue(id), do: with_agent(id, :unqueue)
  def reorder_queue(id, order), do: with_agent(id, {:reorder_queue, order})
  def remove_from_queue(id, inbox_id), do: with_agent(id, {:remove_from_queue, inbox_id})
  def send_queued_now(id, inbox_id), do: with_agent(id, {:send_queued_now, inbox_id})
  def unsteer(id), do: with_agent(id, :unsteer)
  def cancel(id), do: with_agent(id, :cancel)

  @doc """
  Stop everything in flight across the whole swarm: every live conversation
  is cancelled and every supervised background job is stopped, whichever
  agent owns it.

  Dormant (unloaded) agents are left alone. Returns the counts actually
  stopped along with fresh summaries, so a caller renders the new statuses
  without a follow-up list.
  """
  def stop_all_runs do
    {:ok, %{agents: agents} = result} = GenServer.call(@name, :stop_all_runs, 60_000)
    {:ok, %{result | agents: summaries_for_agents(agents, nil)}}
  end

  def compact(id, focus \\ nil),
    do: GenServer.call(@name, {:compact, id, focus}, 60_000)

  @doc """
  Peer dispatches waiting for an agent, with the user's own queued messages
  withheld.

  Queuing is the user's control over when the agent reads something: a message
  typed during a run is held until the run settles, or until the user steers it
  in early, and the terminal shows it sitting in the queue meanwhile. Handing it
  to the agent through this accessor defeats that control - the agent answers
  text the user has not released, and the transcript replays it a second time
  when it is finally delivered. Peer reports keep flowing, which is what this
  accessor exists for.
  """
  def inbox(id) do
    case with_agent(id, :inbox) do
      {:ok, messages} -> {:ok, Enum.reject(messages, &hidden_from_agent_inbox?/1)}
      other -> other
    end
  end

  defp hidden_from_agent_inbox?(%{sender: "user"}), do: true
  defp hidden_from_agent_inbox?(%{sender: "background"}), do: true
  defp hidden_from_agent_inbox?(_message), do: false

  # Delivered as a cast on purpose: BackgroundJobs is the caller, and Agents
  # calls back into BackgroundJobs (list/count) while holding its own lock, so a
  # synchronous notification would deadlock the two registries against each
  # other the first time a job finished during a roster refresh.
  def notify_background(agent_id, {:background_completions, jobs} = text)
      when is_binary(agent_id) and is_list(jobs),
      do: GenServer.cast(@name, {:notify_background, agent_id, text})

  def notify_background(agent_id, text)
      when is_binary(agent_id) and is_binary(text),
      do: GenServer.cast(@name, {:notify_background, agent_id, text})

  def context(id), do: with_agent(id, :context)
  def prune_tool_calls(id, call_ids), do: with_agent(id, {:prune_tool_calls, call_ids})
  def prune_keep_last(id, keep_last), do: with_agent(id, {:prune_keep_last, keep_last})
  def restore_tool_calls(id, call_ids), do: with_agent(id, {:restore_tool_calls, call_ids})

  def request_agent_compact(id, focus \\ nil),
    do: GenServer.call(@name, {:request_agent_compact, id, focus}, 60_000)

  def set_goal(id, text), do: with_agent(id, {:set_goal, text})
  def clear_goal(id), do: with_agent(id, :clear_goal)
  def resume_goal(id), do: with_agent(id, :resume_goal)

  def send(from, id, text, hops \\ 8, redirect? \\ false),
    do: GenServer.call(@name, {:send, from, id, text, hops, redirect?})

  def commit_handoff(source, token), do: GenServer.call(@name, {:commit_handoff, source, token})
  def cancel_handoff(source, token), do: GenServer.call(@name, {:cancel_handoff, source, token})

  def spawn(from, text, hops \\ 8),
    do: GenServer.call(@name, {:spawn, from, "default", text, hops, []})

  def spawn(from, template, text, hops, opts \\ []) do
    maybe_warm_codex_for_spawn(template, opts)
    GenServer.call(@name, {:spawn, from, template, text, hops, opts})
  end

  def broadcast_event(event) when is_map(event),
    do: GenServer.cast(@name, {:broadcast_event, event})

  def subscribe(subscriber), do: subscribe(subscriber, :session)

  def subscribe(subscriber, kind) when kind in [:session, :observer],
    do: GenServer.call(@name, {:subscribe, subscriber, kind})

  @doc "Deliver an out-of-band event to every subscribed session."
  def broadcast(event) when is_map(event), do: GenServer.cast(@name, {:broadcast, event})

  @doc "Deliver an out-of-band event to every subscribed session before returning."
  def broadcast_sync(event) when is_map(event),
    do: GenServer.call(@name, {:broadcast, event})

  defp with_agent(id, operation, timeout \\ 5_000),
    do: GenServer.call(@name, {:agent, id, operation}, timeout)

  @impl true
  def init(_) do
    inventoried =
      case ConversationStore.migrate_legacy() do
        [] -> [next_id(%{})]
        ids -> ids
      end

    {ids, subagents, deleted_names} =
      Enum.reduce(inventoried, {[], MapSet.new(), %{}}, fn id, {kept, subs, del_names} ->
        metadata = AgentMetadata.load(id)

        cond do
          metadata[:deleted] == true ->
            del_names =
              case metadata[:name] do
                name when is_binary(name) and name != "" and name != id ->
                  Map.put(del_names, id, name)

                _ ->
                  del_names
              end

            {kept, subs, del_names}

          metadata[:subagent] == true ->
            {[id | kept], MapSet.put(subs, id), del_names}

          true ->
            {[id | kept], subs, del_names}
        end
      end)

    ids = Enum.reverse(ids)
    # Deleted transcripts remain on disk for audit/history, but an empty live
    # inventory should always boot into one genuinely new agent.
    ids = if ids == [], do: [next_id(%{})], else: ids

    :ok = Template.ensure_builtins()
    :ok = Brood.Server.Skill.ensure_builtins()

    # Agents may restart independently while their dynamically supervised
    # conversations survive. Reattach those registered processes rather than
    # marking them asleep; otherwise later terminal subscriptions never receive
    # their live events even though durable snapshots continue to update.
    live_agents =
      Map.new(ids, fn id ->
        pid =
          case Registry.lookup(Brood.Server.AgentRegistry, id) do
            [{pid, _}] -> pid
            [] -> nil
          end

        {id, pid}
      end)

    state =
      %{
        agents: live_agents,
        subagents: subagents,
        deleted_names: deleted_names,
        subscribers: MapSet.new(),
        subscriber_kinds: %{},
        monitors: %{},
        handoffs: %{},
        # Coalesce BackgroundJobs.notify storms (dozens of start/finish casts)
        # into one roster broadcast so create/list are not stuck behind N full
        # summary walks.
        bg_broadcast_timer: nil
      }

    # Stop: a daemon start is not a request to work. Do not wake agents,
    # do not backfill settle-relays, do not resume recovered inboxes.
    # Those paths used to deliver leftover peer reports and drain queued
    # messages the moment Agents came up, which is how a restart spent a
    # swarm's worth of provider calls on "Received a message" traffic.
    # :backfill_settle_relays remains a demand-only cast for tests / a
    # one-shot catch-up — nothing schedules it from boot.
    # Child settle notices queued in a crashed predecessor are gone; parents
    # that survived it re-check their parked goal waits against LiveStatus.
    Enum.each(live_agents, fn
      {_id, pid} when is_pid(pid) -> GenServer.cast(pid, :reconcile_goal_wait)
      _ -> :ok
    end)

    state = halt_boot_work(state)
    maybe_schedule_restart_resume()
    {:ok, state}
  end

  # Inventory is loaded. Conversations stay on disk until a live inbound
  # message demand-revives them. This is the launch stop-guard: there is
  # no work to cancel on a cold start, and we must not create any.
  defp halt_boot_work(state) do
    Logger.info(
      "agents boot is quiet: #{map_size(state.agents)} inventoried, none started from leftover work"
    )

    state
  end

  defp restart_resume_path, do: Path.join(Paths.state_dir(), @restart_resume_file)

  defp maybe_schedule_restart_resume do
    path = restart_resume_path()

    case File.read(path) do
      {:ok, raw} ->
        _ = File.rm(path)
        parse_and_schedule_restart_resume(raw)

      {:error, _} ->
        :ok
    end
  end

  defp parse_and_schedule_restart_resume(raw) when is_binary(raw) do
    with {:ok, %{"ids" => ids, "written_at" => written_at}} <- Jason.decode(raw),
         true <- is_list(ids) and is_binary(written_at),
         {:ok, dt, _offset} <- DateTime.from_iso8601(written_at),
         true <- DateTime.diff(DateTime.utc_now(), dt, :second) <= @restart_resume_ttl_seconds do
      ids =
        ids
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      if ids != [] do
        send(self(), {:resume_after_restart, ids})
      end

      :ok
    else
      _ -> :ok
    end
  end

  @impl true
  def handle_call(:inventory, _from, state),
    do: {:reply, state.agents, state}

  def handle_call(:inventory_with_deleted_names, _from, state),
    do: {:reply, {state.agents, state.deleted_names}, state}

  def handle_call(:capacity, _from, state) do
    {:reply, %{limit: agent_limit(), live: live_agent_count(state)}, state}
  end

  def handle_call({:delete, id}, _from, state) do
    case delete_agent(state, id) do
      {:ok, state} ->
        deleted_extra =
          case Map.fetch(state.deleted_names, id) do
            {:ok, name} -> %{id => name}
            :error -> %{}
          end

        broadcast_agents(state, deleted_extra)
        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:close, id}, _from, state) do
    case close_agent(state, id) do
      {:ok, state, summary} ->
        broadcast_agents(state)
        {:reply, {:ok, summary}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:stop, id}, _from, state) do
    case stop_agent(state, id) do
      {:ok, state, summary} ->
        broadcast_agents(state)
        {:reply, {:ok, summary}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:reap_idle, from, state) do
    candidates = for {id, pid} <- state.agents, is_pid(pid), do: {id, pid}

    Task.Supervisor.start_child(Brood.Server.TaskSupervisor, fn ->
      now = DateTime.utc_now()

      reaped =
        candidates
        |> Enum.reduce([], fn {id, pid}, acc ->
          if idle_for?(id, pid, now) and companion_jobs_idle?(id) do
            try do
              case close(id) do
                {:ok, _} -> [id | acc]
                _ -> acc
              end
            catch
              :exit, _ -> acc
            end
          else
            acc
          end
        end)
        |> Enum.sort()

      GenServer.reply(from, {:ok, reaped})
    end)

    {:noreply, state}
  end

  def handle_call({:set_curator, enabled, onboarding}, _from, state) do
    result = Brood.Server.Onboarding.decide(:curator, enabled, onboarding)

    if result == :ok do
      Enum.each(state.agents, fn
        {id, conversation} when is_pid(conversation) ->
          case Registry.lookup(Brood.Server.AgentRegistry, {:curator, id}) do
            [{pid, _}] -> send(pid, {:preference, Curator.enabled?()})
            [] -> start_curator(id, conversation)
          end

        _ ->
          :ok
      end)
    end

    {:reply, result, state}
  end

  def handle_call(:refresh_live_settings, _from, state) do
    Enum.each(state.agents, fn
      {_id, pid} when is_pid(pid) ->
        try do
          Conversation.reload_settings(pid)
        catch
          :exit, _ -> :ok
        end

      _ ->
        :ok
    end)

    {:reply, :ok, state}
  end

  def handle_call({:update_metadata, id, changes}, _from, state) do
    allowed =
      changes
      |> Map.take([
        :name,
        :description,
        :pinned,
        :archived,
        :provider,
        :model,
        :effort,
        :service_tier,
        :fast_mode,
        :orchestrator,
        :permission_mode,
        :allow_outside_workdir,
        :context_limit,
        :compact_ratio,
        :handoff_ratio,
        :work_root
      ])
      |> normalize_name_change()

    model_switch? = Map.has_key?(allowed, :provider) or Map.has_key?(allowed, :model)

    cond do
      valid_id(id) != :ok ->
        {:error, reason} = valid_id(id)
        {:reply, {:error, reason}, state}

      not Map.has_key?(state.agents, id) ->
        {:reply, {:error, "invalid agent metadata"}, state}

      not is_binary(Map.get(allowed, :name, "")) or
        not is_binary(Map.get(allowed, :description, "")) or
          not valid_settings?(allowed) ->
        {:reply, {:error, "invalid agent metadata"}, state}

      Map.has_key?(allowed, :name) and not name_available?(state, allowed.name, id) ->
        {:reply, {:error, "agent name already exists"}, state}

      model_switch? ->
        {pid, state} = resolve_live(state, id)
        current = AgentMetadata.load(id)
        proposed = Map.merge(current, allowed)
        previous = {current.provider, current.model}
        applied = {proposed.provider, proposed.model}

        case AgentMetadata.update(id, allowed, discover?: false) do
          :ok ->
            case pid do
              nil ->
                if applied != previous do
                  case ConversationStore.append_message(
                         model_change_note(previous, applied),
                         id
                       ) do
                    :ok ->
                      :ok

                    {:error, reason} ->
                      Logger.warning(
                        "update_metadata could not append model change note for #{id}: #{AgentMetadata.format_error(reason)}"
                      )
                  end
                end

              pid ->
                :ok = Conversation.reload_settings(pid)

                if applied != previous do
                  :ok = Conversation.note_model_change(previous, applied, pid)
                end
            end

            agent = summary(id, pid)
            broadcast_agents(state)
            {:reply, {:ok, agent}, state}

          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end

      true ->
        case AgentMetadata.update(id, allowed, discover?: false) do
          :ok ->
            if allowed[:archived] == true, do: :ok = BackgroundJobs.cancel_all(id)

            case Map.get(state.agents, id) do
              pid when is_pid(pid) -> :ok = Conversation.reload_settings(pid)
              _ -> :ok
            end

            agent = summary(id, Map.get(state.agents, id))
            broadcast_agents(state)
            {:reply, {:ok, agent}, state}

          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
    end
  end

  def handle_call({:snapshot_and_mark_read, id}, _from, state) do
    with :ok <- valid_id(id), true <- Map.has_key?(state.agents, id) do
      started_at = System.monotonic_time()
      {pid, state} = resolve_live(state, id)

      {conversation, agent} =
        case pid do
          nil ->
            conversation = ConversationRead.dormant(id)
            {conversation, summary(id, nil)}

          pid ->
            conversation = Conversation.snapshot(pid)

            {conversation,
             live_summary(
               id,
               pid,
               Brood.Server.Credentials.status(),
               AgentMetadata.load(id),
               conversation
             )}
        end

      case AgentMetadata.mark_read(id) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "snapshot_and_mark_read could not mark #{id} read: #{AgentMetadata.format_error(reason)}"
          )
      end

      Enum.each(
        state.subscribers,
        &send(&1, {:conversation_event, %{event: "agent.updated", agent_id: id, agent: agent}})
      )

      :telemetry.execute(
        [:brood, :conversation, :open],
        %{duration: System.monotonic_time() - started_at},
        %{agent_id: id, woke?: false}
      )

      {:reply, {:ok, conversation}, state}
    else
      false -> {:reply, {:error, "unknown agent"}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:mark_read, id}, _from, state) do
    with :ok <- valid_id(id),
         true <- Map.has_key?(state.agents, id),
         {:ok, agent, state} <- mark_read(state, id) do
      {:reply, {:ok, agent}, state}
    else
      false -> {:reply, {:error, "unknown agent"}, state}
      {:error, reason} -> {:reply, {:error, AgentMetadata.format_error(reason)}, state}
    end
  end

  def handle_call({:create_new, project_root}, from, state),
    do: handle_call({:create_new, project_root, nil, []}, from, state)

  def handle_call({:create_new, project_root, work_root}, from, state),
    do: handle_call({:create_new, project_root, work_root, []}, from, state)

  def handle_call({:create_new, project_root, work_root, opts}, _from, state) do
    if live_agent_count(state) >= agent_limit() do
      {:reply, {:error, "agent limit reached"}, state}
    else
      id = next_id(state.agents)
      :ok = Soul.ensure(id)

      metadata = %{project_root: Paths.normalize_root(project_root) || Paths.project_root()}

      metadata =
        if Keyword.get(opts, :orchestrator) == true,
          do: Map.put(metadata, :orchestrator, true),
          else: metadata

      metadata =
        case work_root do
          root when is_binary(root) and root != "" ->
            Map.put(metadata, :work_root, Paths.normalize_root(root))

          _ ->
            metadata
        end

      case AgentMetadata.create(id, metadata) do
        :ok ->
          state = %{state | agents: Map.put(state.agents, id, nil)}
          agent = Map.put(summary(id, nil), :status, "idle")
          broadcast_agents(state)
          {:reply, {:ok, agent}, state}

        {:error, reason} ->
          {:reply, {:error, AgentMetadata.format_error(reason)}, state}
      end
    end
  end

  def handle_call({:fork, from_id, through}, _from, state) do
    cond do
      live_agent_count(state) >= agent_limit() ->
        {:reply, {:error, "agent limit reached"}, state}

      not is_map_key(state.agents, from_id) ->
        {:reply, {:error, "unknown agent"}, state}

      not is_integer(through) or through < 0 ->
        {:reply, {:error, "invalid fork point"}, state}

      true ->
        {source, _pid, state} = conversation_of(state, from_id)
        prefix = Enum.take(ConversationRead.for_display(source).messages, through + 1)
        project_root = AgentMetadata.load(from_id)[:project_root]
        id = next_id(state.agents)

        with :ok <- AgentMetadata.create(id, fork_metadata(from_id, project_root)),
             {:ok, state} <- start_agent(state, id),
             :ok <- Conversation.seed_transcript(prefix, state.agents[id]) do
          agent = summary(id, state.agents[id])
          broadcast_agents(state)
          conversation = Conversation.snapshot(state.agents[id])
          {:reply, {:ok, %{agent: agent, conversation: conversation}}, state}
        else
          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
    end
  end

  def handle_call({:create_channel, "telegram"}, _from, state) do
    if live_agent_count(state) >= agent_limit() do
      {:reply, {:error, "agent limit reached"}, state}
    else
      id = next_id(state.agents)
      name = next_available_name(state, "telegram")

      with :ok <-
             AgentMetadata.create(id, %{
               channel_owner: "telegram",
               name: name,
               description: "Telegram channel conversation",
               project_root: Paths.project_root()
             }),
           {:ok, state} <- start_agent(state, id) do
        agent = summary(id, state.agents[id])
        broadcast_agents(state)
        {:reply, {:ok, agent}, state}
      else
        {:error, reason} ->
          {:reply, {:error, AgentMetadata.format_error(reason)}, state}
      end
    end
  end

  def handle_call({:create, template}, _from, state) do
    if live_agent_count(state) >= agent_limit() do
      {:reply, {:error, "agent limit reached"}, state}
    else
      id = next_id(state.agents)

      with {:ok, %{prompt: prompt}} <- Template.materialize(template, id, discover?: false),
           :ok <- AgentMetadata.update(id, %{project_root: Paths.project_root()}),
           :ok <- if(String.trim(prompt) != "", do: Soul.write(id, prompt), else: :ok),
           {:ok, state} <- start_agent(state, id) do
        agent = summary(id, state.agents[id])
        broadcast_agents(state)
        {:reply, {:ok, agent}, state}
      else
        {:error, reason} ->
          {:reply, {:error, AgentMetadata.format_error(reason)}, state}
      end
    end
  end

  def handle_call({:send, from, recipient, text, hops, true}, _from, state) do
    with {:ok, source} <- resolve_id(state, from),
         {:ok, target} <- resolve_id(state, recipient),
         true <- source != target || {:error, "cannot hand off to self"},
         :ok <- reject_archived(target),
         {:ok, source_pid, state} <- ensure_agent(state, source) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

      timer =
        Process.send_after(
          self(),
          {:handoff_timeout, token},
          @handoff_countdown_seconds * 1_000 + @handoff_fallback_grace_ms
        )

      state =
        put_in(state.handoffs[token], %{
          source: source,
          target: target,
          text: text,
          hops: hops,
          timer: timer
        })

      :ok =
        Conversation.request_handoff(token, target, @handoff_countdown_seconds, source_pid)

      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_agent_error(reason)}, state}
    end
  end

  def handle_call({:send, from, recipient, text, hops, false}, _from, state) do
    with {:ok, source} <- resolve_source(state, from),
         {:ok, id} <- resolve_id(state, recipient),
         :ok <- reject_archived(id),
         {:ok, pid, state} <- ensure_agent(state, id) do
      deliver_from_source(state, source, id, text, hops, pid)
    else
      {:error, reason} -> {:reply, {:error, format_agent_error(reason)}, state}
    end
  end

  def handle_call({:cancel_handoff, source, token}, _from, state) do
    case Map.get(state.handoffs, token) do
      %{source: ^source, timer: timer} ->
        Process.cancel_timer(timer)
        {:reply, {:ok, %{cancelled: true}}, update_in(state.handoffs, &Map.delete(&1, token))}

      _ ->
        {:reply, {:error, "unknown handoff"}, state}
    end
  end

  def handle_call({:commit_handoff, source, token}, _from, state) do
    case complete_handoff(state, source, token) do
      {:ok, target, state} -> {:reply, {:ok, %{target_agent_id: target}}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:spawn, from, template, text, hops, opts}, _from, state) do
    peer? = Keyword.get(opts, :peer, false) == true

    settings =
      case model_settings(opts, template) do
        {:ok, settings} -> settings
        {:error, reason} -> throw({:spawn_error, reason})
      end

    identity =
      case spawn_identity(opts, peer?) do
        {:ok, identity} -> identity
        {:error, reason} -> throw({:spawn_error, reason})
      end

    orchestrator_override =
      case Keyword.fetch(opts, :orchestrator) do
        {:ok, value} when is_boolean(value) -> %{orchestrator: value}
        {:ok, nil} -> %{}
        {:ok, _} -> throw({:spawn_error, "invalid orchestrator option"})
        :error -> %{}
      end

    cond do
      live_agent_count(state) >= agent_limit() ->
        {:reply, {:error, "agent limit reached"}, state}

      Map.has_key?(identity, :name) and not name_available?(state, identity.name) ->
        {:reply, {:error, "agent name already exists"}, state}

      true ->
        id = next_id(state.agents)

        work_root =
          case resolve_spawn_work_root(from, id, opts) do
            {:ok, work_root} -> work_root
            {:error, reason} -> throw({:spawn_error, reason})
          end

        case template do
          "default" ->
            case AgentMetadata.create(id) do
              :ok -> :ok
              {:error, reason} -> throw({:spawn_error, AgentMetadata.format_error(reason)})
            end

          _ ->
            case Template.materialize(template, id, discover?: false) do
              {:ok, %{prompt: prompt}} -> :ok = Soul.write(id, prompt)
              {:error, reason} -> throw({:template_error, reason})
            end
        end

        lineage =
          if peer? do
            Map.merge(identity, %{subagent: false, parent_id: nil})
          else
            Map.merge(identity, %{subagent: true, parent_id: from})
          end

        state =
          with :ok <-
                 AgentMetadata.update(
                   id,
                   lineage
                   |> Map.merge(%{
                     project_root: inherited_project_root(from),
                     work_root: work_root
                   })
                   |> Map.merge(orchestrator_override)
                 ),
               :ok <-
                 if(settings != %{}, do: AgentMetadata.pin_model(id, settings), else: :ok),
               {:ok, started_state} <- start_agent(state, id) do
            started_state
          else
            {:error, reason} ->
              throw({:spawn_error, AgentMetadata.format_error(reason)})
          end

        state =
          if peer? do
            state
          else
            state = %{state | subagents: MapSet.put(state.subagents, id)}
            arm_monitor(state, id, from)
          end

        {:ok, _} = Conversation.enqueue(from, text, hops, state.agents[id])
        broadcast_agents(state)
        {:reply, {:ok, id}, state}
    end
  catch
    {:template_error, reason} -> {:reply, {:error, reason}, state}
    {:spawn_error, reason} -> {:reply, {:error, reason}, state}
  end

  def handle_call({:reparent, from, agent_id, parent_id, opts}, _from, state) do
    cross_project? = Keyword.get(opts, :cross_project, false) == true

    with {:ok, from} <- resolve_id(state, from),
         {:ok, agent_id} <- resolve_id(state, agent_id),
         :ok <- reject_archived(agent_id),
         :ok <- reject_channel_owned(agent_id, "cannot reparent a channel-owned agent"),
         {:ok, parent_id} <- resolve_parent(state, parent_id),
         :ok <- reject_self_parent(agent_id, parent_id),
         :ok <- reject_reparent_cycle(agent_id, parent_id),
         :ok <- reject_cross_project(from, agent_id, parent_id, cross_project?) do
      current = AgentMetadata.load(agent_id)
      same_parent? = current[:parent_id] == parent_id

      case AgentMetadata.update(agent_id, %{
             parent_id: parent_id,
             subagent: is_binary(parent_id)
           }) do
        :ok ->
          case Map.get(state.agents, agent_id) do
            pid when is_pid(pid) -> :ok = Conversation.reload_settings(pid)
            _ -> :ok
          end

          # The former parent may be parked on this child; it will never hear
          # this child settle now, so let it drop the child and re-decide.
          with false <- same_parent?,
               old when is_binary(old) <- current[:parent_id],
               old_pid when is_pid(old_pid) <- Map.get(state.agents, old) do
            GenServer.cast(old_pid, {:child_settled, agent_id})
          end

          state =
            cond do
              same_parent? ->
                state

              is_binary(parent_id) ->
                state
                |> Map.update!(:subagents, &MapSet.put(&1, agent_id))
                |> disarm_monitor(agent_id)
                |> arm_monitor(agent_id, parent_id)

              true ->
                state
                |> Map.update!(:subagents, &MapSet.delete(&1, agent_id))
                |> disarm_monitor(agent_id)
            end

          broadcast_agents(state)
          {:reply, {:ok, summary(agent_id, Map.get(state.agents, agent_id))}, state}

        {:error, reason} ->
          {:reply, {:error, AgentMetadata.format_error(reason)}, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:subscribe, subscriber, kind}, _from, state) do
    Process.monitor(subscriber)
    state = rehydrate_live_agents(state)
    state = %{state | subscriber_kinds: Map.put(subscriber_kinds(state), subscriber, kind)}

    Enum.each(state.agents, fn {_id, pid} ->
      if is_pid(pid), do: attach_conversation_subscriber(subscriber, pid, state)
    end)

    state = %{state | subscribers: MapSet.put(state.subscribers, subscriber)}

    Task.Supervisor.start_child(Brood.Server.TaskSupervisor, fn ->
      send(subscriber, {:conversation_event, agents_event(state)})
    end)

    {:reply, :ok, state}
  end

  def handle_call({:broadcast, event}, _from, state) do
    Enum.each(state.subscribers, &send(&1, {:conversation_event, event}))
    {:reply, :ok, state}
  end

  def handle_call(:stop_all_runs, from, state) do
    live_pids = for {_id, pid} <- state.agents, is_pid(pid), do: pid
    ids = Map.keys(state.agents)
    agents = state.agents

    Task.Supervisor.start_child(Brood.Server.TaskSupervisor, fn ->
      runs = Enum.count(live_pids, &cancel_run/1)

      jobs =
        Enum.reduce(ids, 0, fn id, acc ->
          count = BackgroundJobs.count(id)
          if count > 0, do: :ok = BackgroundJobs.cancel_all(id)
          acc + count
        end)

      # Cancellation changes both status and job counts; push the new roster so
      # every attached terminal sees the stop land without polling.
      broadcast_agents(state)
      GenServer.reply(from, {:ok, %{stopped_runs: runs, stopped_jobs: jobs, agents: agents}})
    end)

    {:noreply, state}
  end

  def handle_call({:request_agent_compact, id, focus}, _from, state) do
    cond do
      valid_id(id) != :ok ->
        {:error, reason} = valid_id(id)
        {:reply, {:error, reason}, state}

      not Map.has_key?(state.agents, id) ->
        {:reply, {:error, "unknown agent"}, state}

      true ->
        case ensure_agent(state, id) do
          {:ok, pid, state} ->
            {:reply, Conversation.request_agent_compact(focus, pid), state}

          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
    end
  end

  def handle_call({:compact, id, focus}, _from, state) do
    cond do
      valid_id(id) != :ok ->
        {:error, reason} = valid_id(id)
        {:reply, {:error, reason}, state}

      not Map.has_key?(state.agents, id) ->
        {:reply, {:error, "unknown agent"}, state}

      not (is_nil(focus) or is_binary(focus)) ->
        {:reply, {:error, "focus must be a string"}, state}

      true ->
        case ensure_agent(state, id) do
          {:ok, pid, state} ->
            {:reply, Conversation.compact(focus, pid), state}

          {:error, reason} ->
            {:reply, {:error, AgentMetadata.format_error(reason)}, state}
        end
    end
  end

  def handle_call({:agent, id, {:submit, text, attachments, submitted_at}}, _from, state) do
    with :ok <- valid_id(id),
         true <- Map.has_key?(state.agents, id),
         {:ok, pid, state} <- ensure_agent(state, id),
         :ok <- reactivate(id) do
      result =
        Conversation.submit(text, pid,
          attachments: attachments,
          submitted_at: submitted_at
        )

      {:reply, result, state}
    else
      false -> {:reply, {:error, "unknown agent"}, state}
      {:error, reason} -> {:reply, {:error, AgentMetadata.format_error(reason)}, state}
    end
  end

  def handle_call({:agent, id, :snapshot}, _from, state) do
    with :ok <- valid_id(id), true <- Map.has_key?(state.agents, id) do
      {pid, state} = resolve_live(state, id)

      conversation =
        case pid do
          nil -> ConversationRead.dormant(id)
          pid -> Conversation.snapshot(pid)
        end

      {:reply, {:ok, conversation}, state}
    else
      false -> {:reply, {:error, "unknown agent"}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:agent, id, operation}, _from, state) do
    with :ok <- valid_id(id),
         true <- Map.has_key?(state.agents, id),
         {:ok, pid, state} <- ensure_agent(state, id) do
      result =
        case operation do
          :steer ->
            Conversation.steer(pid)

          {:steer, text, attachments} ->
            Conversation.steer("user", text, 8, pid, attachments: attachments)

          {:see, caption, attachments} ->
            Conversation.steer("vision", caption, 8, pid, attachments: attachments)

          :unqueue ->
            Conversation.unqueue(pid)

          {:reorder_queue, order} ->
            Conversation.reorder_queue(order, pid)

          {:remove_from_queue, inbox_id} ->
            Conversation.remove_from_queue(inbox_id, pid)

          {:send_queued_now, inbox_id} ->
            Conversation.send_queued_now(inbox_id, pid)

          :unsteer ->
            Conversation.unsteer(pid)

          :cancel ->
            Conversation.cancel(pid)

          {:ask, payload} ->
            Conversation.ask(payload, pid)

          {:ask_secret, payload} ->
            Conversation.ask_secret(payload, pid)

          {:store_secret, value} ->
            Conversation.store_secret(value, pid)

          :cancel_secret ->
            Conversation.cancel_secret(pid)

          :inbox ->
            {:ok, Conversation.inbox(pid)}

          :context ->
            Conversation.context(pid)

          {:prune_tool_calls, call_ids} ->
            Conversation.prune_tool_calls(call_ids, pid)

          {:prune_keep_last, keep_last} ->
            Conversation.prune_keep_last(keep_last, pid)

          {:restore_tool_calls, call_ids} ->
            Conversation.restore_tool_calls(call_ids, pid)

          {:set_goal, text} ->
            Conversation.set_goal(text, pid)

          :clear_goal ->
            Conversation.clear_goal(pid)

          :resume_goal ->
            Conversation.resume_goal(pid)

          {:resolve_manual_approval, call_id, decision} ->
            Conversation.resolve_manual_approval(call_id, decision, pid)
        end

      {:reply, result, state}
    else
      false -> {:reply, {:error, "unknown agent"}, state}
      {:error, reason} -> {:reply, {:error, AgentMetadata.format_error(reason)}, state}
    end
  end

  defp complete_handoff(state, source, token) do
    case Map.get(state.handoffs, token) do
      %{source: ^source, target: target, text: text, hops: hops, timer: timer} ->
        with :ok <- reject_archived(target),
             {:ok, pid, state} <- ensure_agent(state, target),
             {:ok, source_pid, state} <- ensure_agent(state, source),
             {:ok, _conversation} <- deliver_message(state, target, source, text, hops, pid),
             :ok <- Conversation.record_sent(target, text, source_pid),
             :ok <- AgentMetadata.update(source, %{archived: true}) do
          Process.cancel_timer(timer)
          :ok = Conversation.handoff_committed(token, target, source_pid)

          state =
            state
            |> settle_monitor(source, target)
            |> update_in([:handoffs], &Map.delete(&1, token))

          broadcast_agents(state)
          {:ok, target, state}
        else
          {:error, reason} -> {:error, format_agent_error(reason), state}
        end

      _ ->
        {:error, "unknown handoff", state}
    end
  end

  # A conversation announces itself on every boot, including a supervisor
  # restart after a crash. The replacement starts with an empty subscriber set,
  # so re-attach every terminal subscriber here —
  # otherwise its stream events go to nobody until a request-path heal.
  @impl true
  def handle_cast({:broadcast, event}, state) do
    Enum.each(state.subscribers, &send(&1, {:conversation_event, event}))
    {:noreply, state}
  end

  def handle_cast({:broadcast_agent_updated, id}, state) do
    with :ok <- valid_id(id), true <- Map.has_key?(state.agents, id) do
      {_agent, state} = broadcast_agent_updated(state, id)
      {:noreply, state}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:conversation_started, id, pid}, state) do
    if Map.has_key?(state.agents, id) do
      Enum.each(state.subscribers, &attach_conversation_subscriber(&1, pid, state))
      # Conversation (re)start under AgentWorker leaves a temporary curator
      # that exited on the previous DOWN; re-attach if missing.
      start_curator(id, pid)
      state = %{state | agents: Map.put(state.agents, id, pid)}
      broadcast_agents(state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  # A job finishing is the only thing that can wake an idle agent without a
  # human or a peer asking for it, so it refuses the two cases where waking is
  # wrong: an unknown agent, and one the user archived.
  def handle_cast({:notify_background, agent_id, text}, state) do
    with {:ok, id} <- resolve_id(state, agent_id),
         true <- File.exists?(AgentMetadata.path(id)),
         :ok <- reject_archived(id),
         {:ok, pid, state} <- ensure_agent(state, id) do
      # Delivery is wrapped because this registry is a single process every
      # agent depends on, and the notice arrives from a job that may outlive
      # the agent that started it: a completion for an agent whose metadata is
      # gone raised out of enqueue and took the whole registry down with it.
      # An undeliverable notice loses one message; a dead Agents loses the swarm.
      try do
        _ = deliver_message(state, id, "background", text, @default_hops, pid)
      rescue
        error ->
          Logger.warning(
            "background job notice for #{id} could not be delivered: #{Exception.message(error)}"
          )
      catch
        kind, reason ->
          Logger.warning(
            "background job notice for #{id} could not be delivered: #{inspect({kind, reason})}"
          )
      end

      {:noreply, state}
    else
      _ -> {:noreply, state}
    end
  end

  # A subagent's settled turn relays its own last assistant message to its
  # parent's inbox automatically - the child never has to remember to
  # Brood.send a report, so a missed report is impossible. Cast from the
  # child's own Conversation process the moment a run settles with new text
  # (see Conversation.Handlers). Wrapped like notify_background: a relay
  # target that is unknown, archived, or gone must lose one message, not take
  # the whole registry down with it.
  # The token identifies the settlement that produced this report; the
  # child's own settle notice for that same settlement carries it too.
  def handle_cast({:relay_last_message, child_id, text, token}, state) when is_reference(token),
    do: relay_last_message(state, child_id, text, token)

  # Backfill (and untokened) relays: no paired settle notice follows, so
  # nothing is marked for suppression.
  def handle_cast({:relay_last_message, child_id, text, :backfill}, state),
    do: relay_last_message(state, child_id, {:backfill, text}, nil)

  def handle_cast({:relay_last_message, child_id, text}, state),
    do: relay_last_message(state, child_id, text, nil)

  # A subagent left running/compacting. Forward to its live parent so a
  # standing goal parked on active children can resume even when the child
  # stopped without a report (failure, cancel, empty reply, crash restart).
  # Routed through this process so it lands after any relay_last_message the
  # child cast first. When that relay was deferred (parent mailbox overloaded)
  # the deferred delivery carries the notice itself, after the report, so the
  # child's own notice is dropped here instead of overtaking the report.
  # Never revives a parent: one that is not live cannot be waiting.
  #
  # Suppression is correlated with one settlement via its token: a notice from
  # a later settlement (e.g. the child kept running queued work after the
  # deferred report, then failed silently) never matches a stale mark, which
  # is dropped instead of swallowing that notice.
  def handle_cast({:child_settled, child_id}, state),
    do: handle_cast({:child_settled, child_id, nil}, state)

  def handle_cast({:child_settled, child_id, _token}, state) do
    deferred = Map.get(state, :deferred_relays, %{})

    case Map.get(deferred, child_id) do
      # Some report from this child is still being retried: hold the notice
      # (whichever settlement it belongs to) until every retry resolves, so
      # a later silent settlement can never overtake an undelivered report.
      %{pending: pending} = mark when map_size(pending) > 0 ->
        mark = %{mark | held?: true}
        {:noreply, Map.put(state, :deferred_relays, Map.put(deferred, child_id, mark))}

      # Nothing outstanding: forward now.
      _ ->
        state = Map.put(state, :deferred_relays, Map.delete(deferred, child_id))
        forward_child_settled(state, child_id)
        {:noreply, state}
    end
  end

  # A parent saw an awaited child die. Any report relay the child cast before
  # dying was processed ahead of this (same-node mailbox order), so either it
  # was delivered, or its retry is registered under the child's mark. Answer
  # with :child_settled now, or once those retries resolve.
  def handle_cast({:child_down, child_id, parent_pid}, state) when is_pid(parent_pid) do
    deferred = Map.get(state, :deferred_relays, %{})

    case Map.get(deferred, child_id) do
      %{pending: pending} = mark when map_size(pending) > 0 ->
        waiters = Enum.uniq([parent_pid | Map.get(mark, :waiters, [])])
        mark = Map.put(mark, :waiters, waiters)
        {:noreply, Map.put(state, :deferred_relays, Map.put(deferred, child_id, mark))}

      _ ->
        GenServer.cast(parent_pid, {:child_settled, child_id})
        {:noreply, state}
    end
  end

  # A deferred report landed (or its retries gave up). Once no retry for the
  # child is outstanding, release a held notice and drop the mark; a later
  # notice then forwards directly.
  def handle_cast({:relay_delivered, child_id, token}, state) do
    state = demonitor_relay_retry(state, token)
    deferred = Map.get(state, :deferred_relays, %{})

    case Map.get(deferred, child_id) do
      %{pending: pending, held?: held?} = mark ->
        pending = Map.delete(pending, token)

        if map_size(pending) == 0 do
          state = Map.put(state, :deferred_relays, Map.delete(deferred, child_id))
          if held?, do: forward_child_settled(state, child_id)

          mark
          |> Map.get(:waiters, [])
          |> Enum.each(&GenServer.cast(&1, {:child_settled, child_id}))

          {:noreply, state}
        else
          mark = %{mark | pending: pending}
          {:noreply, Map.put(state, :deferred_relays, Map.put(deferred, child_id, mark))}
        end

      _ ->
        {:noreply, state}
    end
  end

  # Demand-only catch-up. Boot used to cast this from init/1, which woke
  # every parent that still owed a leftover child report and started
  # inference. Nothing schedules it now; tests and an explicit operator
  # cast can still run it. A child already relayed is skipped by
  # already_relayed?/3, not resent.
  def handle_cast(:backfill_settle_relays, state) do
    # A fresh disk scan, not state.subagents: the latter is a snapshot from
    # when this process itself booted, but a subagent's role or its parent's
    # transcript can change on disk after that (including from this same
    # backfill run for a sibling child sharing the parent). Cheap either way
    # - this runs once, not on a tick.
    ConversationStore.agent_ids()
    |> Enum.filter(&(AgentMetadata.role(&1) == "subagent"))
    |> Enum.each(&backfill_settle_relay/1)

    {:noreply, state}
  end

  def handle_cast(:background_jobs_changed, state) do
    {:noreply, schedule_bg_broadcast(state)}
  end

  def handle_cast({:broadcast_event, event}, state) do
    Enum.each(state.subscribers, &send(&1, {:conversation_event, event}))
    {:noreply, state}
  end

  # Relayed by a conversation's crash reporter after the process died; the
  # dead conversation cannot notify its own subscribers.
  def handle_cast({:conversation_crashed, agent_id, reason}, state) do
    event = %{event: "agent.crashed", agent_id: agent_id, reason: reason}
    Enum.each(state.subscribers, &send(&1, {:conversation_event, event}))
    {:noreply, state}
  end

  @impl true
  def handle_info({:handoff_timeout, token}, state) do
    case Map.get(state.handoffs, token) do
      %{source: source} ->
        case complete_handoff(state, source, token) do
          {:ok, _target, state} ->
            {:noreply, state}

          {:error, reason, state} ->
            Logger.warning("automatic handoff commit failed: " <> inspect(reason))
            {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:flush_background_jobs_broadcast, state) do
    state = %{state | bg_broadcast_timer: nil}
    broadcast_agents(state)
    {:noreply, state}
  end

  # A deferred relay's retry task exited. Normal completion casts
  # :relay_delivered first (which demonitors), so reaching here means it
  # died before reporting: release its token as if the retry gave up.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state, :relay_retry_monitors) and
             is_map_key(state.relay_retry_monitors, ref) do
    {child_id, token} = Map.fetch!(state.relay_retry_monitors, ref)
    state = Map.update!(state, :relay_retry_monitors, &Map.delete(&1, ref))
    handle_cast({:relay_delivered, child_id, token}, state)
  end

  def handle_info({:DOWN, _ref, :process, subscriber, _reason}, state),
    do:
      {:noreply,
       %{
         state
         | subscribers: MapSet.delete(state.subscribers, subscriber),
           subscriber_kinds: Map.delete(subscriber_kinds(state), subscriber)
       }}

  def handle_info({:resume_after_restart, ids}, state) when is_list(ids) do
    Logger.info("restart-resume: resuming #{length(ids)} agent(s) after restart")

    state =
      Enum.reduce(ids, state, fn id, acc ->
        if Map.has_key?(acc.agents, id) and AgentMetadata.load(id)[:archived] != true do
          case ensure_agent(acc, id) do
            {:ok, pid, acc} ->
              case reactivate(id) do
                :ok ->
                  _ = Conversation.submit(@restart_resume_message, pid)
                  acc

                {:error, reason} ->
                  Logger.warning(
                    "restart-resume skipped #{id}: #{AgentMetadata.format_error(reason)}"
                  )

                  acc
              end

            {:error, reason} ->
              Logger.warning(
                "restart-resume skipped #{id}: #{AgentMetadata.format_error(reason)}"
              )

              acc
          end
        else
          acc
        end
      end)

    {:noreply, state}
  end

  defp monitor_relay_retry(state, child_id, token, pid) do
    ref = Process.monitor(pid)
    monitors = Map.get(state, :relay_retry_monitors, %{})
    {:monitored, Map.put(state, :relay_retry_monitors, Map.put(monitors, ref, {child_id, token}))}
  end

  defp demonitor_relay_retry(state, token) do
    monitors = Map.get(state, :relay_retry_monitors, %{})

    case Enum.find(monitors, fn {_ref, {_child, t}} -> t == token end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        Map.put(state, :relay_retry_monitors, Map.delete(monitors, ref))

      nil ->
        state
    end
  end

  defp forward_child_settled(state, child_id) do
    with parent_id when is_binary(parent_id) <- AgentMetadata.load(child_id)[:parent_id],
         pid when is_pid(pid) <- Map.get(state.agents, parent_id) do
      GenServer.cast(pid, {:child_settled, child_id})
    end

    :ok
  end

  defp relay_last_message(state, child_id, text, token) do
    parent_id = AgentMetadata.load(child_id)[:parent_id]

    with true <- is_binary(parent_id),
         {:ok, id} <- resolve_id(state, parent_id),
         true <- File.exists?(AgentMetadata.path(id)),
         :ok <- reject_archived(id),
         {:ok, _pid, state} <- ensure_agent(state, id) do
      state =
        try do
          # An accepted report is already in the parent's mailbox, ahead of
          # anything this process forwards later. A deferred one marks its
          # settlement token: the child's matching settle notice is held here
          # until the retry reports the report landed (see :relay_delivered).
          agents = self()

          case Conversation.deliver(
                 child_id,
                 text,
                 @default_hops,
                 AgentWorker.conversation_name(id),
                 delivery_ref: token || make_ref(),
                 return_retry_pid: true,
                 after_retry: fn ->
                   if token, do: GenServer.cast(agents, {:relay_delivered, child_id, token})
                 end
               ) do
            {:ok, :retrying, retry} when is_reference(token) and is_pid(retry) ->
              # A retry killed before after_retry runs never casts
              # :relay_delivered; its DOWN releases the token instead (an
              # already-finished retry yields an immediate :noproc DOWN).
              case monitor_relay_retry(state, child_id, token, retry) do
                {:monitored, state} ->
                  deferred = Map.get(state, :deferred_relays, %{})

                  mark =
                    case Map.get(deferred, child_id) do
                      %{pending: pending} = mark ->
                        %{mark | pending: Map.put(pending, token, true)}

                      _ ->
                        %{pending: %{token => true}, held?: false}
                    end

                  Map.put(state, :deferred_relays, Map.put(deferred, child_id, mark))
              end

            _ ->
              state
          end
        rescue
          error ->
            Logger.warning(
              "settle relay from #{child_id} to #{id} could not be delivered: " <>
                Exception.message(error)
            )

            state
        catch
          kind, reason ->
            Logger.warning(
              "settle relay from #{child_id} to #{id} could not be delivered: " <>
                inspect({kind, reason})
            )

            state
        end

      {:noreply, disarm_monitor(state, child_id)}
    else
      _ -> {:noreply, state}
    end
  end

  # The subagent report monitor: tracks parent lineage for a spawned worker,
  # not a comms path. The child's own settle handler (Handlers.handle_info for
  # a completed run) delivers its last message to the parent inbox
  # automatically via {:relay_last_message, ...}; monitors here exist only so
  # settle_monitor/disarm_monitor can keep that bookkeeping tidy across
  # reparents and explicit Brood.send reports.
  defp arm_monitor(state, child, parent) when is_binary(parent) do
    %{state | monitors: Map.put(state.monitors, child, %{parent: parent, nudged: false})}
  end

  defp arm_monitor(state, _child, _parent), do: state

  defp disarm_monitor(state, child), do: %{state | monitors: Map.delete(state.monitors, child)}

  # A subagent's report to its parent settles the monitor.
  defp settle_monitor(state, from, recipient) do
    case Map.get(state.monitors, from) do
      %{parent: ^recipient} -> %{state | monitors: Map.delete(state.monitors, from)}
      _ -> state
    end
  end

  # A conversation that dies or times out mid-cancel is already not running;
  # never let one wedged agent abort a swarm-wide stop.
  defp cancel_run(pid) do
    match?({:ok, _}, Conversation.cancel(pid))
  catch
    :exit, _ -> false
  end

  # Only the user restores relevance: a user message to an archived agent
  # brings it back, while peers cannot reach it at all.
  defp reactivate(id) do
    if AgentMetadata.load(id).archived do
      AgentMetadata.update(id, %{archived: false})
    else
      :ok
    end
  end

  defp reject_archived(id) do
    if AgentMetadata.load(id).archived,
      do: {:error, "agent is archived"},
      else: :ok
  end

  defp reject_channel_owned(id, reason) do
    case AgentMetadata.load(id)[:channel_owner] do
      owner when is_binary(owner) and owner != "" -> {:error, reason}
      _ -> :ok
    end
  end

  defp resolve_parent(_state, nil), do: {:ok, nil}

  defp resolve_parent(state, parent_id) do
    with {:ok, parent_id} <- resolve_id(state, parent_id),
         :ok <- reject_archived(parent_id),
         :ok <-
           reject_channel_owned(parent_id, "cannot parent under a channel-owned agent") do
      {:ok, parent_id}
    end
  end

  defp reject_self_parent(agent_id, agent_id), do: {:error, "cannot reparent an agent to itself"}
  defp reject_self_parent(_agent_id, _parent_id), do: :ok

  defp reject_reparent_cycle(_agent_id, nil), do: :ok

  defp reject_reparent_cycle(agent_id, parent_id) do
    if reparent_cycle?(agent_id, parent_id, MapSet.new()),
      do: {:error, "reparent would create a cycle"},
      else: :ok
  end

  defp reparent_cycle?(agent_id, agent_id, _seen), do: true
  defp reparent_cycle?(_agent_id, nil, _seen), do: false

  defp reparent_cycle?(agent_id, current, seen) do
    cond do
      MapSet.member?(seen, current) ->
        true

      true ->
        next = AgentMetadata.load(current)[:parent_id]
        reparent_cycle?(agent_id, next, MapSet.put(seen, current))
    end
  end

  defp reject_cross_project(_from, _agent_id, _parent_id, true), do: :ok

  defp reject_cross_project(from, agent_id, parent_id, _cross_project?) do
    from_root = AgentMetadata.load(from)[:project_root]
    agent_root = AgentMetadata.load(agent_id)[:project_root]

    cond do
      not same_project?(agent_root, from_root) ->
        {:error, {:out_of_scope, agent_root}}

      is_binary(parent_id) and
          not same_project?(AgentMetadata.load(parent_id)[:project_root], from_root) ->
        {:error, {:out_of_scope, AgentMetadata.load(parent_id)[:project_root]}}

      true ->
        :ok
    end
  end

  defp resolve_id(state, id) when is_binary(id) do
    cond do
      Map.has_key?(state.agents, id) -> {:ok, id}
      valid_id(id) != :ok -> {:error, "invalid agent id"}
      true -> {:error, "unknown agent"}
    end
  end

  defp resolve_id(_state, _id), do: {:error, "invalid agent id"}

  # The sender of a dispatch: a local agent id, or a cross-machine
  # `"<node>/<agent-id>"` address arriving over the mesh. Resolved here rather
  # than at the mesh boundary so a remote dispatch takes the same archive
  # check, delivery lane, and hop accounting a local one does.
  defp resolve_source(state, from) when is_binary(from) do
    case resolve_id(state, from) do
      {:ok, id} ->
        {:ok, {:local, id}}

      {:error, _reason} = error ->
        case Brood.Server.Mesh.split_address(from) do
          {:ok, _node, _agent} -> {:ok, {:remote, from}}
          _ -> error
        end
    end
  end

  defp resolve_source(_state, _from), do: {:error, "invalid agent id"}

  defp schedule_bg_broadcast(%{bg_broadcast_timer: ref} = state) when is_reference(ref),
    do: state

  defp schedule_bg_broadcast(state) do
    # 50ms is enough to collapse a burst of job start/finish notifications into
    # one broadcast without making the footer count feel laggy.
    ref = Process.send_after(self(), :flush_background_jobs_broadcast, 50)
    %{state | bg_broadcast_timer: ref}
  end

  defp broadcast_agents(state, extra_names \\ %{}) do
    if MapSet.size(state.subscribers) > 0 do
      subscribers = state.subscribers
      agents = state.agents
      limit = agent_limit()
      live = live_agent_count(state)

      Task.Supervisor.start_child(Brood.Server.TaskSupervisor, fn ->
        {summaries, agent_names} = summaries_and_names(agents, nil, extra_names)

        event = %{
          event: "agents.updated",
          agents: summaries,
          agent_names: agent_names,
          agent_limit: limit,
          live_agent_count: live
        }

        Enum.each(subscribers, &send(&1, {:conversation_event, event}))
      end)
    end

    :ok
  end

  defp agents_event(state) do
    {summaries, agent_names} = summaries_and_names(state.agents, nil, state.deleted_names)

    %{
      event: "agents.updated",
      agents: summaries,
      agent_names: agent_names,
      agent_limit: agent_limit(),
      live_agent_count: live_agent_count(state)
    }
  end

  # A live agent is eligible only after fifteen minutes without an inbound
  # terminal or inter-agent message. `status == "idle"` and an empty queue mean
  # its inference task has settled; companion checks keep curator jobs
  # from being killed while they are still working.
  @idle_timeout_ms :timer.minutes(15)

  defp idle_for?(id, pid, now) do
    case Conversation.snapshot(pid) do
      # A standing goal parked on running subagents is waiting, not idle:
      # reaping it would drop the monitors that wake it when a child stops.
      %{goal_waiting_children: true} ->
        false

      %{status: "idle", queue_count: 0} ->
        metadata = AgentMetadata.load(id)

        elapsed_at_least?(
          metadata[:last_received_at] || metadata[:created_at],
          now,
          @idle_timeout_ms
        )

      _ ->
        false
    end
  catch
    :exit, _ -> false
  end

  defp elapsed_at_least?(timestamp, now, timeout_ms) when is_binary(timestamp) do
    with {:ok, then, _offset} <- DateTime.from_iso8601(timestamp) do
      DateTime.diff(now, then, :millisecond) >= timeout_ms
    else
      _ -> false
    end
  end

  defp elapsed_at_least?(_, _now, _timeout_ms), do: false

  defp companion_jobs_idle?(id) do
    BackgroundJobs.count(id) == 0 and
      case Registry.lookup(Brood.Server.AgentRegistry, {:curator, id}) do
        [{pid, _}] -> Curator.idle?(pid)
        [] -> true
      end
  catch
    :exit, _ -> false
  end

  # Unconditional halt: terminates the live conversation even mid-run, leaving
  # metadata, transcript, and background jobs untouched. Status becomes
  # "inactive" until something wakes it.
  defp stop_agent(state, id) do
    with :ok <- valid_id(id),
         true <- Map.has_key?(state.agents, id) do
      case Map.get(state.agents, id) do
        nil ->
          {:ok, state, summary(id, nil)}

        pid when is_pid(pid) ->
          _ = terminate_agent_process(id, pid)
          state = %{state | agents: Map.put(state.agents, id, nil)}
          {:ok, state, summary(id, nil)}
      end
    else
      false -> {:error, "unknown agent"}
      {:error, reason} -> {:error, reason}
    end
  end

  # Stop the live conversation without retiring the agent from the inventory.
  # Files stay on disk; status becomes "inactive" until something wakes it.
  defp close_agent(state, id) do
    with :ok <- valid_id(id),
         true <- Map.has_key?(state.agents, id) do
      if BackgroundJobs.count(id) > 0 do
        {:error, "agent has active background jobs"}
      else
        case Map.get(state.agents, id) do
          nil ->
            {:ok, state, summary(id, nil)}

          pid when is_pid(pid) ->
            case Process.alive?(pid) && Conversation.snapshot(pid) do
              %{status: "running"} ->
                {:error, "agent is running"}

              _ ->
                _ = terminate_agent_process(id, pid)

                state = %{state | agents: Map.put(state.agents, id, nil)}
                {:ok, state, summary(id, nil)}
            end
        end
      end
    else
      false -> {:error, "unknown, deleted, or protected agent"}
      {:error, reason} -> {:error, reason}
    end
  end

  # Shared deletion core used by both explicit delete/retire and the reap
  # sweep, so every path applies the same subagent-promotion cleanup.
  defp delete_agent(state, id) do
    with :ok <- valid_id(id),
         true <- Map.has_key?(state.agents, id),
         :ok <- check_deletable_metadata(id) do
      :ok = BackgroundJobs.cancel_all(id)

      case Map.get(state.agents, id) do
        pid when is_pid(pid) ->
          _ = terminate_agent_process(id, pid)

        nil ->
          # Agent may be live under a worker even if our map lost the pid.
          _ = terminate_agent_process(id, nil)
      end

      deleted_name =
        case AgentMetadata.load(id)[:name] do
          name when is_binary(name) and name != "" and name != id -> name
          _ -> nil
        end

      case AgentMetadata.update(id, %{deleted: true}) do
        :ok ->
          # Deleting a parent must not leave durable but unreachable children.
          # Promote direct children to primary agents; deeper descendants retain
          # their live parent relationship.
          promoted_children =
            state.agents
            |> Map.keys()
            |> Enum.filter(&(AgentMetadata.load(&1)[:parent_id] == id))

          Enum.each(promoted_children, fn child_id ->
            case AgentMetadata.update(child_id, %{subagent: false, parent_id: nil}) do
              :ok ->
                :ok

              {:error, reason} ->
                Logger.warning(
                  "delete_agent failed to promote child #{child_id}: #{AgentMetadata.format_error(reason)}"
                )
            end
          end)

          deleted_names =
            if is_binary(deleted_name),
              do: Map.put(state.deleted_names, id, deleted_name),
              else: state.deleted_names

          state = %{
            state
            | agents: Map.delete(state.agents, id),
              deleted_names: deleted_names,
              subagents:
                state.subagents
                |> MapSet.delete(id)
                |> MapSet.difference(MapSet.new(promoted_children))
          }

          {:ok, state}

        {:error, reason} ->
          {:error, AgentMetadata.format_error(reason)}
      end
    else
      false -> {:error, "unknown, deleted, or protected agent"}
      {:error, reason} -> {:error, AgentMetadata.format_error(reason)}
    end
  end

  defp check_deletable_metadata(id) do
    case AgentMetadata.load_strict(id) do
      {:ok, _} -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Delivery uses the recipient's stable registry name so overload retries can
  # follow a restarted Conversation. The recipient still journals on arrival and
  # chooses the lane (steer vs inbox vs daemon) from its own state.
  defp deliver_message(_state, recipient, from, text, hops, _pid) do
    Conversation.deliver(from, text, hops, AgentWorker.conversation_name(recipient))
  end

  # A local sender's own conversation must exist (it journals the dispatch and
  # may be waiting on a settle relay). A mesh sender has no process here at
  # all: its conversation lives on another machine, so there is nothing to
  # ensure, nothing to journal locally, and no settle monitor to clear - only
  # a sender label for the recipient's `[from: ...]` line.
  defp deliver_from_source(state, {:local, source}, id, text, hops, pid) do
    with {:ok, source_pid, state} <- ensure_agent(state, source),
         {:ok, _conversation} <- deliver_message(state, id, source, text, hops, pid),
         :ok <- Conversation.record_sent(id, text, source_pid) do
      {:reply, :ok, settle_monitor(state, source, id)}
    else
      {:error, reason} -> {:reply, {:error, format_agent_error(reason)}, state}
    end
  end

  defp deliver_from_source(state, {:remote, label}, id, text, hops, pid) do
    case deliver_message(state, id, label, text, hops, pid) do
      {:ok, _conversation} -> {:reply, :ok, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # backfill_settle_relays/1's per-child check. A child qualifies when it is
  # a subagent whose parent is a real, non-archived agent, the child itself
  # is done (not mid-run), its transcript's last committed assistant reply
  # (see last_committed_assistant_text/1) is the one that should have been
  # relayed, and the parent's own transcript does not already carry that
  # relay. Any missing piece is a silent skip - this is demand-only, and
  # one unreachable parent or malformed child must not raise into the
  # supervisor.
  defp backfill_settle_relay(child_id) do
    metadata = AgentMetadata.load(child_id)

    with parent_id when is_binary(parent_id) <- metadata[:parent_id],
         true <- File.exists?(AgentMetadata.path(parent_id)),
         true <- AgentMetadata.load(parent_id)[:archived] != true,
         true <- idle_or_inactive?(child_id),
         {:ok, text} <- last_committed_assistant_text(child_id),
         {:ok, parent_messages} <- ConversationStore.load(parent_id),
         false <- already_relayed?(parent_messages, child_id, text) do
      GenServer.cast(self(), {:relay_last_message, child_id, text, :backfill})
    else
      _ -> :ok
    end
  end

  defp idle_or_inactive?(id) do
    case Registry.lookup(Brood.Server.AgentRegistry, id) do
      [{pid, _}] ->
        Conversation.snapshot(pid).status != "running"

      [] ->
        true
    end
  catch
    :exit, _ -> true
  end

  # The relay a settled child owes its parent is its transcript's last
  # *committed* assistant reply - scanning backward past trailing rows that
  # are not "new work": a legacy projection marker or other system note, and a
  # background-job echo (role "user", kind "background"). Only a genuine
  # later user turn (a real new task, answered or not) stops the scan short
  # of the assistant reply, since that means the child has since received
  # and possibly answered more work - not "already-settled" in the sense
  # this backfill covers. When it has answered, its own next settle (now on
  # the live path) relays that newer reply instead; already_relayed?/3
  # still dedups either way.
  defp last_committed_assistant_text(child_id) do
    case ConversationStore.load(child_id) do
      {:ok, messages} when messages != [] ->
        messages
        |> Enum.reverse()
        |> Enum.drop_while(&backfill_trailing_noise?/1)
        |> case do
          [%{role: "assistant", text: text} | _] when is_binary(text) ->
            case String.trim(text) do
              "" -> :error
              _ -> {:ok, text}
            end

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

  defp backfill_trailing_noise?(%{role: "system"}), do: true
  defp backfill_trailing_noise?(%{role: "user", kind: "background"}), do: true
  defp backfill_trailing_noise?(_), do: false

  # Mirrors the shape deliver_message actually commits (see inbox.ex
  # to_message/1: "[from: #{sender}]\n\n#{text}"), so a message already
  # delivered - live or by an earlier backfill run - is recognized and
  # skipped rather than resent.
  defp already_relayed?(parent_messages, child_id, text) do
    marker = "[from: #{child_id}]"

    Enum.any?(parent_messages, fn message ->
      is_binary(message[:text]) and String.contains?(message[:text], marker) and
        String.contains?(message[:text], text)
    end)
  end

  defp live_agent_count(state), do: Enum.count(state.agents, fn {_id, pid} -> is_pid(pid) end)

  defp agent_limit do
    case Integer.parse(System.get_env("BROOD_MAX_AGENTS", "#{@default_max_agents}")) do
      {limit, ""} when limit > 0 -> limit
      _ -> @default_max_agents
    end
  end

  defp next_id(agents) do
    Stream.repeatedly(fn ->
      # URL-safe nanoid-sized opaque identifier; also the on-disk directory name.
      # valid_id/1 requires an alphanumeric first character; reject draws that
      # start with -/_ so create/close/delete agree on the same id space.
      :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
    end)
    |> Enum.find(fn id ->
      valid_id(id) == :ok and not Map.has_key?(agents, id) and
        not File.dir?(Path.dirname(AgentMetadata.path(id)))
    end)
  end

  defp fork_metadata(from_id, project_root) do
    source = AgentMetadata.load(from_id)

    %{
      project_root: Paths.normalize_root(project_root) || source[:project_root],
      work_root: source[:work_root],
      provider: source[:provider],
      model: source[:model],
      effort: source[:effort],
      service_tier: source[:service_tier],
      permission_mode: source[:permission_mode],
      fast_mode: source[:fast_mode],
      orchestrator: source[:orchestrator]
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new()
  end

  defp start_agent(state, id) do
    started_at = System.monotonic_time()
    lifecycle = if Map.has_key?(state.agents, id), do: :wake, else: :create

    with :ok <- prepare_agent_metadata(id),
         :ok <- Soul.ensure(id),
         {:ok, _worker} <- start_agent_worker(id) do
      # Conversation still registers under the bare agent id; API callers keep
      # talking to that pid. The DS child is the AgentWorker supervisor.
      pid =
        case Registry.lookup(Brood.Server.AgentRegistry, id) do
          [{conversation, _}] -> conversation
          [] -> raise "AgentWorker started without registering Conversation for " <> id
        end

      Enum.each(state.subscribers, &attach_conversation_subscriber(&1, pid, state))
      start_curator(id, pid)

      :telemetry.execute(
        [:brood, :agent, :start],
        %{duration: System.monotonic_time() - started_at},
        %{agent_id: id, lifecycle: lifecycle}
      )

      {:ok, %{state | agents: Map.put(state.agents, id, pid)}}
    end
  end

  defp start_agent_worker(id) do
    case DynamicSupervisor.start_child(
           Brood.Server.AgentSupervisor,
           {AgentWorker, [agent_id: id]}
         ) do
      {:ok, _worker} = ok -> ok
      :ignore -> {:error, {:metadata_error, id, :unavailable}}
      {:error, {:shutdown, reason}} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp prepare_agent_metadata(id) do
    with :ok <- AgentMetadata.create_if_missing(id),
         {:ok, _metadata} <- AgentMetadata.load_strict(id),
         :ok <- AgentMetadata.ensure_read_marker(id),
         :ok <- AgentMetadata.ensure_project_root_marker(id) do
      :ok
    else
      {:error, {:corrupt, _} = reason} ->
        Logger.warning(
          "refusing to start/wake agent #{id}: #{AgentMetadata.format_error(reason)}"
        )

        {:error, {:corrupt_metadata, id, reason}}

      {:error, reason} ->
        Logger.warning(
          "refusing to start/wake agent #{id}: #{AgentMetadata.format_error(reason)}"
        )

        {:error, {:metadata_error, id, reason}}
    end
  end

  defp format_agent_error(reason) when is_binary(reason) or is_atom(reason), do: reason
  defp format_agent_error(reason), do: AgentMetadata.format_error(reason)

  defp subscriber_kinds(state), do: Map.get(state, :subscriber_kinds, %{})

  defp attach_conversation_subscriber(subscriber, pid, state) do
    case Map.get(subscriber_kinds(state), subscriber, :session) do
      :observer -> Conversation.subscribe_observer_async(subscriber, pid)
      :session -> Conversation.subscribe_async(subscriber, pid)
    end
  end

  defp curator_name(id), do: {:via, Registry, {Brood.Server.AgentRegistry, {:curator, id}}}

  # The curator is a companion of the conversation, not part of it: it is
  # supervised separately (a crashing curator must never take an agent down),
  # is never restarted, and retires by itself when the conversation it watches
  # goes away.
  defp start_curator(id, conversation) do
    if Curator.enabled?() do
      case Registry.lookup(Brood.Server.AgentRegistry, {:curator, id}) do
        [{pid, _}] when is_pid(pid) ->
          if Process.alive?(pid), do: :ok, else: do_start_curator(id, conversation)

        [] ->
          do_start_curator(id, conversation)
      end
    end

    :ok
  end

  defp do_start_curator(id, conversation) do
    DynamicSupervisor.start_child(
      Brood.Server.AgentSupervisor,
      {Curator, [agent_id: id, conversation: conversation, name: curator_name(id)]}
    )
  end

  # Terminate the AgentWorker (DS child). Falls back to the bare Conversation
  # pid for any legacy/test path that still put Conversation under the DS.
  defp terminate_agent_process(id, conversation_pid) do
    result =
      case Registry.lookup(Brood.Server.AgentRegistry, {:worker, id}) do
        [{worker, _}] ->
          DynamicSupervisor.terminate_child(Brood.Server.AgentSupervisor, worker)

        [] when is_pid(conversation_pid) ->
          DynamicSupervisor.terminate_child(Brood.Server.AgentSupervisor, conversation_pid)

        [] ->
          :ok
      end

    # A supervisor shutdown skips Conversation.terminate/2 (no trap_exit), so
    # drop the stopped conversation's run-status row here.
    Brood.Server.LiveStatus.forget(id)
    result
  end

  # Every metadata write (set_model, set_limit, archive, rename, spawn, ...)
  # and a bare `Brood.agents()` rebuilds this roster, and one Agents GenServer
  # serves every project and every running agent daemon-wide. `summary/3`'s
  # `Conversation.snapshot/1` is a synchronous round-trip per live agent, so a
  # serial `Enum.map` here turned every mutation into
  # sum(snapshot latency) - O(N) work on the single hottest shared path in the
  # daemon. Snapshot handling only ever reads the target conversation's own
  # local state (no call back into this GenServer), so fanning the round-trips
  # out concurrently is safe and turns that sum into ~max(snapshot latency).
  # `ordered: true` keeps summaries paired with their `{id, pid}` input so the
  # later `Enum.sort/2` output is unaffected by fan-out order.
  defp summaries_for_agents(agents, scope), do: summaries_and_names(agents, scope, %{}) |> elem(0)

  defp summaries_and_names(agents, scope, deleted_names) do
    all_entries = Enum.map(agents, fn {id, pid} -> {id, pid, AgentMetadata.load(id)} end)
    agent_names = Map.merge(deleted_names, agent_names_from_entries(all_entries))

    entries =
      Enum.reject(all_entries, fn {_id, _pid, metadata} ->
        is_binary(scope) and not same_project?(metadata[:project_root], scope)
      end)

    credential_statuses = Brood.Server.Credentials.status()

    branches =
      entries
      |> Enum.map(fn {_id, _pid, metadata} -> attached_work_root(metadata) end)
      |> Enum.uniq()
      |> Map.new(fn root -> {root, GitWorktree.current_branch(root)} end)

    entries =
      Enum.map(entries, fn {id, pid, metadata} ->
        {id, pid,
         Map.put(metadata, :roster_git_branch, Map.get(branches, attached_work_root(metadata)))}
      end)

    summaries =
      Brood.Server.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(
        entries,
        fn {id, pid, metadata} -> summary(id, pid, credential_statuses, metadata) end,
        max_concurrency: 8,
        ordered: true,
        timeout: 15_000,
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.map(fn
        {:ok, summary} ->
          summary

        {:exit, {{id, _pid, _metadata}, :timeout}} ->
          fallback_summary(id, credential_statuses)

        {:exit, {{id, _pid, metadata}, _reason}} ->
          summary(id, nil, credential_statuses, metadata)
      end)
      |> in_scope(scope)
      |> Enum.sort(&older_summary?/2)

    {summaries, agent_names}
  end

  defp agent_names_from_entries(entries) do
    Enum.reduce(entries, %{}, fn {id, _pid, metadata}, acc ->
      case metadata[:name] do
        name when is_binary(name) and name != "" and name != id -> Map.put(acc, id, name)
        _ -> acc
      end
    end)
  end

  # List oldest conversations first so recency increases from top to bottom.
  # `last_active_at` is ISO-8601 but may carry historical offsets, so compare
  # parsed instants instead of relying on lexical timestamp order.
  defp older_summary?(left, right) do
    case {summary_time(left.last_active_at), summary_time(right.last_active_at)} do
      {nil, nil} ->
        left.id < right.id

      {nil, _} ->
        true

      {_, nil} ->
        false

      {left_at, right_at} ->
        case DateTime.compare(left_at, right_at) do
          :lt -> true
          :gt -> false
          :eq -> left.id < right.id
        end
    end
  end

  defp summary_time(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, value, _offset} -> value
      _ -> nil
    end
  end

  defp summary_time(_), do: nil

  # The Registry is authoritative for children that outlive an Agents restart.
  # Reconcile the inventory before subscribing/listing so their stream remains
  # connected and their status is not falsely reported as inactive.
  defp rehydrate_live_agents(state) do
    agents =
      Map.new(state.agents, fn {id, _pid} ->
        pid =
          case Registry.lookup(Brood.Server.AgentRegistry, id) do
            [{pid, _}] -> pid
            [] -> nil
          end

        {id, pid}
      end)

    %{state | agents: agents}
  end

  defp ensure_agent(state, id) do
    case Registry.lookup(Brood.Server.AgentRegistry, id) do
      [{pid, _}] ->
        # This path also heals an older Agents process state that lost track of
        # a surviving conversation. Attach every current terminal subscriber so
        # message.created and streaming events render without reopening the
        # agent from the list.
        Enum.each(state.subscribers, &attach_conversation_subscriber(&1, pid, state))
        {:ok, pid, %{state | agents: Map.put(state.agents, id, pid)}}

      [] ->
        case start_agent(state, id) do
          {:ok, state} -> {:ok, state.agents[id], state}
          {:error, _} = error -> error
        end
    end
  end

  # Registry is authoritative for a surviving Conversation. Never start one.
  defp resolve_live(state, id) do
    case Registry.lookup(Brood.Server.AgentRegistry, id) do
      [{pid, _}] ->
        {pid, %{state | agents: Map.put(state.agents, id, pid)}}

      [] ->
        {nil, %{state | agents: Map.put(state.agents, id, nil)}}
    end
  end

  defp mark_read(state, id) do
    case AgentMetadata.mark_read(id) do
      :ok ->
        {agent, state} = broadcast_agent_updated(state, id)
        {:ok, agent, state}

      {:error, _} = error ->
        error
    end
  end

  defp broadcast_agent_updated(state, id) do
    {pid, state} = resolve_live(state, id)
    agent = summary(id, pid)

    Enum.each(
      state.subscribers,
      &send(&1, {:conversation_event, %{event: "agent.updated", agent_id: id, agent: agent}})
    )

    {agent, state}
  end

  defp model_change_note({from_provider, from_model}, {to_provider, to_model}) do
    %{
      role: "system",
      text: "Model changed: #{from_provider}/#{from_model} -> #{to_provider}/#{to_model}."
    }
  end

  defp conversation_of(state, id) do
    {pid, state} = resolve_live(state, id)

    conversation =
      case pid do
        nil -> ConversationRead.dormant(id)
        pid -> Conversation.snapshot(pid)
      end

    {conversation, pid, state}
  end

  # Peers and subagents work on their creator's project: a spawned worker that
  # inherited the daemon-global root would edit a different checkout than the
  # agent that briefed it.
  defp inherited_project_root(from) when is_binary(from),
    do: AgentMetadata.load(from)[:project_root] || Paths.project_root()

  defp inherited_project_root(_from), do: Paths.project_root()

  defp inherited_work_root(from) when is_binary(from) do
    case AgentMetadata.load(from)[:work_root] do
      root when is_binary(root) and root != "" -> root
      _ -> nil
    end
  end

  defp inherited_work_root(_from), do: nil

  defp attached_git_branch(%{roster_git_branch: branch}), do: branch
  defp attached_git_branch(metadata), do: GitWorktree.current_branch(attached_work_root(metadata))

  defp attached_work_root(metadata) do
    case metadata[:work_root] do
      work when is_binary(work) and work != "" ->
        work

      _ ->
        case metadata[:project_root] do
          project when is_binary(project) and project != "" -> project
          _ -> nil
        end
    end
  end

  # Resolve spawn/create `worktree:` before the child exists so a failed
  # `git worktree add` does not leave an orphan agent. `true` mints a
  # brood/<id> branch from the parent's current HEAD.
  defp resolve_spawn_work_root(from, id, opts) do
    parent_root =
      case from do
        parent when is_binary(parent) -> Paths.agent_project_root(parent)
        _ -> Paths.project_root()
      end

    case Keyword.get(opts, :worktree, :inherit) do
      :inherit ->
        {:ok, inherited_work_root(from)}

      false ->
        {:ok, nil}

      true ->
        add_spawn_worktree(parent_root, "brood/" <> short_agent_id(id), [])

      branch when is_binary(branch) ->
        add_spawn_worktree(parent_root, branch, [])

      spec when is_list(spec) ->
        case Keyword.get(spec, :branch) do
          branch when is_binary(branch) and branch != "" ->
            add_spawn_worktree(parent_root, branch, Keyword.take(spec, [:base, :path]))

          _ ->
            {:error, "worktree: [branch: ...] is required"}
        end

      _ ->
        {:error, "invalid worktree option"}
    end
  end

  defp add_spawn_worktree(root, branch, opts) do
    case Brood.Server.GitWorktree.add(root, branch, opts) do
      {:ok, tree} -> {:ok, tree.path}
      {:error, :not_a_git_repository} -> {:error, "not a git repository"}
      {:error, :invalid_branch} -> {:error, "worktree branch is required"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "git worktree add failed: #{inspect(reason)}"}
    end
  end

  defp short_agent_id(id) when is_binary(id) do
    id
    |> String.replace(~r/[^A-Za-z0-9]+/, "")
    |> String.slice(0, 12)
    |> case do
      "" -> Integer.to_string(System.unique_integer([:positive]))
      slug -> slug
    end
  end

  defp summary(id, pid), do: summary(id, pid, Brood.Server.Credentials.status())

  defp summary(id, pid, credential_statuses),
    do: summary(id, pid, credential_statuses, AgentMetadata.load(id))

  defp summary(id, nil, _credential_statuses, metadata) do
    %{
      id: id,
      name: metadata.name,
      description: metadata.description,
      template: metadata[:template],
      description_from_template: description_from_template?(metadata),
      role: AgentMetadata.role(metadata),
      pinned: metadata.pinned,
      archived: metadata.archived,
      provider: metadata.provider,
      model: metadata.model,
      effort: metadata.effort,
      service_tier: metadata.service_tier,
      fast_mode: metadata.fast_mode,
      orchestrator: metadata.orchestrator,
      permission_mode: metadata.permission_mode,
      allow_outside_workdir: metadata.allow_outside_workdir,
      context_limit: AgentMetadata.context_limit(metadata.provider, metadata.model),
      goal: metadata[:goal] || "",
      goal_status: metadata[:goal_status] || "none",
      goal_turns: metadata[:goal_turns] || 0,
      subagent: metadata[:subagent] == true,
      parent_id: metadata[:parent_id],
      channel_owner: metadata[:channel_owner],
      project_root: metadata[:project_root],
      work_root: metadata[:work_root],
      git_branch: attached_git_branch(metadata),
      pid: nil,
      status: semantic_status("inactive", metadata),
      message_count: metadata.message_count,
      queue_count: 0,
      background_job_count: BackgroundJobs.count(id),
      unread: terminal_unread(metadata),
      preview: clean_preview(metadata.preview),
      last_active_at: last_active_at(id, metadata)
    }
  end

  defp summary(id, pid, credential_statuses, metadata) do
    live_summary(id, pid, credential_statuses, metadata)
  catch
    :exit, _reason -> summary(id, nil, credential_statuses, metadata)
  end

  defp live_summary(id, pid, credential_statuses, metadata) do
    live_summary(id, pid, credential_statuses, metadata, Conversation.snapshot(pid))
  end

  defp fallback_summary(id, _credential_statuses) do
    metadata = AgentMetadata.load(id)

    %{
      id: id,
      name: metadata.name,
      description: metadata.description,
      template: metadata[:template],
      description_from_template: description_from_template?(metadata),
      role: AgentMetadata.role(metadata),
      pinned: metadata.pinned,
      archived: metadata.archived,
      provider: metadata.provider,
      model: metadata.model,
      effort: metadata.effort,
      service_tier: metadata.service_tier,
      fast_mode: metadata.fast_mode,
      orchestrator: metadata.orchestrator,
      permission_mode: metadata.permission_mode,
      allow_outside_workdir: metadata.allow_outside_workdir,
      context_limit: AgentMetadata.context_limit(metadata.provider, metadata.model),
      goal: metadata[:goal] || "",
      goal_status: metadata[:goal_status] || "none",
      goal_turns: metadata[:goal_turns] || 0,
      subagent: metadata[:subagent] == true,
      parent_id: metadata[:parent_id],
      channel_owner: metadata[:channel_owner],
      project_root: metadata[:project_root],
      work_root: metadata[:work_root],
      git_branch: attached_git_branch(metadata),
      pid: nil,
      status: semantic_status("inactive", metadata),
      message_count: 0,
      queue_count: 0,
      background_job_count: BackgroundJobs.count(id),
      unread: terminal_unread(metadata),
      preview: "Unavailable",
      last_active_at: last_active_at(id, metadata)
    }
  rescue
    _ ->
      %{
        id: id,
        name: id,
        description: "",
        template: nil,
        description_from_template: false,
        role: "assistant",
        pinned: false,
        archived: false,
        provider: nil,
        model: nil,
        effort: nil,
        service_tier: nil,
        fast_mode: false,
        orchestrator: false,
        permission_mode: Brood.Server.Permission.default_mode(),
        allow_outside_workdir: false,
        context_limit: nil,
        goal: "",
        goal_status: "none",
        goal_turns: 0,
        subagent: false,
        parent_id: nil,
        channel_owner: nil,
        project_root: nil,
        work_root: nil,
        git_branch: nil,
        pid: nil,
        status: "inactive",
        message_count: 0,
        queue_count: 0,
        background_job_count: 0,
        unread: 0,
        preview: "Unavailable",
        last_active_at: nil
      }
  end

  defp live_summary(id, pid, _credential_statuses, metadata, conversation) do
    %{
      id: id,
      name: metadata.name,
      description: metadata.description,
      template: metadata[:template],
      description_from_template: description_from_template?(metadata),
      role: AgentMetadata.role(metadata),
      pinned: metadata.pinned,
      archived: metadata.archived,
      provider: metadata.provider,
      model: metadata.model,
      effort: metadata.effort,
      service_tier: metadata.service_tier,
      fast_mode: metadata.fast_mode,
      orchestrator: metadata.orchestrator,
      permission_mode: metadata.permission_mode,
      allow_outside_workdir: metadata.allow_outside_workdir,
      context_limit: AgentMetadata.context_limit(metadata.provider, metadata.model),
      goal: metadata[:goal] || "",
      goal_status: metadata[:goal_status] || "none",
      goal_turns: metadata[:goal_turns] || 0,
      subagent: metadata[:subagent] == true,
      parent_id: metadata[:parent_id],
      channel_owner: metadata[:channel_owner],
      project_root: metadata[:project_root],
      work_root: metadata[:work_root],
      git_branch: attached_git_branch(metadata),
      pid: inspect(pid),
      status: semantic_status(conversation.status, metadata),
      message_count: length(conversation.messages),
      queue_count: conversation.queue_count,
      background_job_count: BackgroundJobs.count(id),
      unread: terminal_unread(metadata),
      preview: preview(conversation.messages),
      last_active_at: last_active_at(id, metadata)
    }
  end

  defp terminal_unread(%{channel_owner: "telegram"}), do: 0
  defp terminal_unread(%{archived: true}), do: 0
  defp terminal_unread(metadata), do: AgentMetadata.unread(metadata)

  # Status distinguishes active work, a live idle conversation, and an inactive
  # conversation whose process has been reaped. Archived remains separate
  # metadata so the terminal can give it its own lifecycle group.
  defp semantic_status("running", _metadata), do: "running"
  defp semantic_status(_status, %{archived: true}), do: "inactive"
  defp semantic_status("inactive", _metadata), do: "inactive"
  defp semantic_status(_status, _metadata), do: "idle"

  defp description_from_template?(metadata) do
    cond do
      metadata[:description_from_template] == true ->
        true

      is_nil(metadata[:template]) and metadata[:subagent] == true and
        is_binary(metadata[:description]) and metadata[:description] != "" ->
        # Legacy pre-upgrade subagents whose metadata predates `description_from_template`.
        metadata.description in Template.builtin_descriptions()

      true ->
        false
    end
  end

  defp preview([]), do: "New agent"

  defp preview(messages) do
    messages
    |> Enum.reject(&(&1[:role] == "reasoning"))
    |> Enum.reverse()
    |> Enum.find_value("Working…", &Map.get(&1, :text))
    |> clean_preview()
    |> case do
      "" -> "Working…"
      cleaned -> cleaned
    end
  end

  defp clean_preview(""), do: ""

  defp clean_preview(text) when is_binary(text) do
    stripped =
      text
      |> String.replace(~r/\A\s*\[(?:from|to):\s+[^\]]+\]\s*/u, "")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    case stripped do
      "" -> ""
      cleaned -> String.slice(cleaned, 0, 72)
    end
  end

  defp clean_preview(_), do: "New agent"

  defp last_active_at(_id, metadata) do
    [metadata[:last_active_at], metadata[:last_received_at], metadata[:created_at]]
    |> Enum.find_value(fn
      ts when is_binary(ts) and ts != "" ->
        case DateTime.from_iso8601(ts) do
          {:ok, _, _} -> ts
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  # Names are routing keys, so normalize at the server boundary and check the
  # durable metadata while the Agents GenServer serializes the mutation. That
  # prevents concurrent create/rename calls from racing each other.
  defp normalize_name_change(changes) do
    if Map.has_key?(changes, :name),
      do: Map.update!(changes, :name, &normalize_name/1),
      else: changes
  end

  defp normalize_name(name) when is_binary(name), do: String.trim(name)
  defp normalize_name(name), do: name

  defp name_available?(state, name, except_id \\ nil)
  defp name_available?(_state, "", _except_id), do: true

  defp name_available?(state, name, except_id) when is_binary(name) do
    wanted = String.downcase(name)

    Enum.all?(state.agents, fn {id, _pid} ->
      metadata = AgentMetadata.load(id)

      id == except_id or metadata[:deleted] == true or metadata.archived == true or
        String.downcase(normalize_name(metadata.name)) != wanted
    end)
  end

  defp name_available?(_state, _name, _except_id), do: false

  # Channel agents still need a roster label, but forced identical names made
  # every telegram conversation look interchangeable and blocked identify from
  # reclaiming the bare channel word. First agent keeps the base label;
  # later ones get -2, -3, ...
  defp next_available_name(state, base) when is_binary(base) do
    base = normalize_name(base)

    if name_available?(state, base) do
      base
    else
      Stream.iterate(2, &(&1 + 1))
      |> Enum.find_value(fn n ->
        candidate = base <> "-" <> Integer.to_string(n)
        if name_available?(state, candidate), do: candidate
      end)
    end
  end

  # Peers require a routing identity. Children may take optional name:
  # (and description:) without becoming peers; omitted identity stays
  # template/default. A description cannot hang on an unnamed child.
  defp spawn_identity(opts, true), do: peer_identity(opts)
  defp spawn_identity(opts, false), do: child_identity(opts)

  defp child_identity(opts) when is_list(opts) do
    raw_name = Keyword.get(opts, :name, :absent)
    raw_description = Keyword.get(opts, :description, :absent)
    name = if raw_name == :absent, do: :absent, else: normalize_name(raw_name)

    description =
      cond do
        raw_description == :absent -> :absent
        is_binary(raw_description) -> String.trim(raw_description)
        true -> raw_description
      end

    cond do
      name == :absent and description == :absent ->
        {:ok, %{}}

      name == :absent ->
        {:error, "name is required when description is set"}

      not is_binary(name) or name == "" ->
        {:error, "invalid agent name"}

      description == :absent ->
        {:ok, %{name: name}}

      not is_binary(description) or description == "" or String.length(description) > 200 ->
        {:error, "invalid agent metadata"}

      true ->
        {:ok, %{name: name, description: description}}
    end
  end

  # Durable peers need a routing identity up front — same fail-closed rules
  # as Brood.identify/2 — so a nameless peer cannot occupy the registry.
  defp peer_identity(opts) when is_list(opts) do
    name = opts |> Keyword.get(:name) |> normalize_name()
    description = Keyword.get(opts, :description)
    description = if is_binary(description), do: String.trim(description), else: description

    cond do
      not is_binary(name) or name == "" or not is_binary(description) or description == "" ->
        {:error, "name and description are required"}

      String.length(description) > 200 ->
        {:error, "invalid agent metadata"}

      true ->
        {:ok, %{name: name, description: description}}
    end
  end

  # Per-spawn provider/model options: both must be given together and pass
  # the same validity rules as the update_metadata path. Never persisted as
  # global defaults.
  defp maybe_warm_codex_for_spawn(template, opts) do
    explicit_effort = Keyword.get(opts, :effort)

    template_meta =
      if is_binary(template) and template != "default" do
        case Template.load(template) do
          {:ok, meta} -> meta
          _ -> %{}
        end
      else
        %{}
      end

    effective_effort = explicit_effort || template_meta[:effort]

    if effective_effort == "persistent" do
      effective_provider =
        Keyword.get(opts, :provider) || template_meta[:provider] ||
          AgentMetadata.defaults().provider

      if effective_provider == "codex" do
        _ = Brood.Server.Codex.ensure_discovered_models()
      end
    end

    :ok
  end

  defp model_settings(opts, template) when is_list(opts) do
    provider = Keyword.get(opts, :provider)
    model = Keyword.get(opts, :model)
    effort = Keyword.get(opts, :effort)

    base =
      cond do
        is_nil(provider) and is_nil(model) ->
          {:ok, %{}}

        not is_nil(provider) and is_nil(model) ->
          {:error, "provider and model must be set together"}

        is_nil(provider) and not is_nil(model) ->
          resolve_known_model(model)

        is_binary(provider) and is_binary(model) ->
          {:ok, %{provider: provider, model: model}}

        true ->
          {:error, "invalid provider or model"}
      end

    with {:ok, settings} <- base do
      settings = if is_nil(effort), do: settings, else: Map.put(settings, :effort, effort)

      if valid_settings?(settings) do
        validate_spawn_effort(settings, template)
      else
        if not is_nil(effort) and not valid_settings?(%{effort: effort}),
          do: {:error, "invalid effort"},
          else: {:error, "invalid provider or model"}
      end
    end
  end

  defp validate_spawn_effort(%{effort: "persistent"} = settings, template) do
    {eff_provider, eff_model} = effective_spawn_model(settings, template)

    case AgentMetadata.validate_effort_cached(eff_provider, eff_model, "persistent") do
      :ok -> {:ok, settings}
      {:error, _} = err -> err
    end
  end

  defp validate_spawn_effort(settings, _template), do: {:ok, settings}

  defp effective_spawn_model(%{provider: p, model: m}, _template)
       when is_binary(p) and is_binary(m),
       do: {p, m}

  defp effective_spawn_model(_settings, template) do
    defaults = AgentMetadata.defaults()

    case if(is_binary(template) and template != "default",
           do: Template.load(template),
           else: :none
         ) do
      {:ok, t} ->
        {t[:provider] || defaults.provider, t[:model] || defaults.model}

      _ ->
        {defaults.provider, defaults.model}
    end
  end

  defp resolve_known_model(model) when is_binary(model) do
    trimmed = String.trim(model)

    if trimmed == "" do
      {:error, "invalid provider or model"}
    else
      matches =
        Router.known_models()
        |> Enum.filter(&(&1.model == trimmed))
        |> Enum.uniq_by(& &1.provider)

      case matches do
        [%{provider: provider, model: matched}] ->
          {:ok, %{provider: provider, model: matched}}

        [] ->
          {:error,
           "unknown model #{inspect(trimmed)}; pass provider: and model: together or inspect Brood.models/0"}

        many ->
          providers = many |> Enum.map(& &1.provider) |> Enum.sort() |> Enum.join(", ")

          {:error,
           "ambiguous model #{inspect(trimmed)} across providers (#{providers}); pass provider: explicitly"}
      end
    end
  end

  defp resolve_known_model(_), do: {:error, "invalid provider or model"}

  defp valid_settings?(changes) do
    provider = changes[:provider]
    effort = changes[:effort]
    model = changes[:model]

    (is_nil(provider) or Router.supported?(provider)) and
      (is_nil(effort) or AgentMetadata.valid_effort?(effort)) and
      (is_nil(model) or (is_binary(model) and model != "")) and
      (is_nil(changes[:fast_mode]) or is_boolean(changes[:fast_mode])) and
      (not Map.has_key?(changes, :orchestrator) or is_boolean(changes[:orchestrator])) and
      (not Map.has_key?(changes, :allow_outside_workdir) or
         is_boolean(changes[:allow_outside_workdir])) and
      (is_nil(changes[:permission_mode]) or
         Brood.Server.Permission.valid_mode?(changes[:permission_mode])) and
      (is_nil(changes[:pinned]) or is_boolean(changes[:pinned])) and
      (is_nil(changes[:archived]) or is_boolean(changes[:archived])) and
      (not Map.has_key?(changes, :context_limit) or
         AgentMetadata.valid_context_limit?(changes[:context_limit])) and
      (not Map.has_key?(changes, :compact_ratio) or
         AgentMetadata.valid_compact_ratio?(changes[:compact_ratio])) and
      (not Map.has_key?(changes, :handoff_ratio) or
         AgentMetadata.valid_compact_ratio?(changes[:handoff_ratio])) and
      (not Map.has_key?(changes, :work_root) or
         is_nil(changes[:work_root]) or
         (is_binary(changes[:work_root]) and changes[:work_root] != ""))
  end

  defp valid_id(id) when is_binary(id) do
    if String.match?(id, ~r/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/),
      do: :ok,
      else: {:error, "invalid agent id"}
  end

  defp valid_id(_), do: {:error, "invalid agent id"}
end
