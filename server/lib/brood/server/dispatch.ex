defmodule Brood.Server.Dispatch do
  @moduledoc false

  require Logger

  alias Brood.Server.AgentMetadata
  alias Brood.Server.Agents
  alias Brood.Server.Attachments
  alias Brood.Server.BackgroundJobs
  alias Brood.Server.ConversationRead
  alias Brood.Server.ConversationStore
  alias Brood.Server.Channels
  alias Brood.Server.Credentials
  alias Brood.Server.Extensions
  alias Brood.Server.Local
  alias Brood.Server.MCP
  alias Brood.Server.Mutations
  alias Brood.Server.Onboarding
  alias Brood.Server.Provider.PinnedModels
  alias Brood.Server.Provider.Router

  @doc """
  Handles one decoded protocol request without transport I/O.

  `scope` is the connection's normalized project root, reported at handshake.
  It is per-connection state on purpose: two terminals opened in different
  worktrees share one daemon and must see different rosters.
  `connection_id` is the stable id assigned for the life of that connection.
  """
  def handle(request, scope \\ nil)

  def handle(%{"id" => id} = request, scope) do
    request = Map.put(request, "scope", scope)
    dispatch(request, self())

    receive do
      # Action replies (send, cancel, model change, etc.) are snapshots too.
      # Never replace an open client timeline with only the inference segment.
      {:response, ^id, %{conversation: %{messages: [_ | _]} = conversation} = result}
      when not is_map_key(conversation, :history_total) ->
        %{
          result
          | conversation:
              conversation |> ConversationRead.for_display() |> ConversationRead.transport()
        }

      {:response, ^id, %{error: reason} = result}
      when not is_binary(reason) and not is_atom(reason) ->
        %{result | error: AgentMetadata.format_error(reason)}

      {:response, ^id, result} ->
        result
    end
  end

  def handle(_request, _scope), do: %{error: "unknown_request"}

  def handle(request, scope, connection_id) when is_binary(connection_id) do
    handle(Map.put(request, "connection_id", connection_id), scope)
  end

  @doc "The per-connection greeting shared by stdio and socket transports."
  def ready_payload do
    %{
      auth: Credentials.report(),
      server_version: Brood.Server.Update.current_version(),
      onboarded: Onboarding.completed?(),
      update_available: Brood.Server.UpdateCheck.available(),
      # What a previous self-update actually installed, so a session that
      # reconnects after the daemon's update restart can tell whether its own
      # binary on disk has moved past the process it is running.
      terminal_installed: Brood.Server.Update.installed_record()
    }
  end

  defp dispatch(%{"id" => id, "method" => "agents.list"} = request, server) do
    %{limit: limit, live: live} = Agents.capacity()
    show_all? = get_in(request, ["params", "show_all"]) == true

    {agents, agent_names} =
      if show_all?,
        do: Agents.list_with_names(),
        else: Agents.list_with_names(request["scope"])

    send(
      server,
      {:response, id,
       %{
         agents: agents,
         agent_names: agent_names,
         agent_limit: limit,
         live_agent_count: live,
         project_root: request["scope"],
         show_all: show_all?
       }}
    )
  end

  defp dispatch(%{"id" => id, "method" => "processes.list"}, server) do
    send(server, {:response, id, %{jobs: BackgroundJobs.list_all()}})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "processes.stop",
           "params" => %{"agent_id" => agent_id, "job_id" => job_id}
         },
         server
       )
       when is_binary(agent_id) and is_binary(job_id) do
    case BackgroundJobs.cancel(agent_id, job_id) do
      :ok -> send(server, {:response, id, :ok})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "server.version"}, server) do
    send(server, {:response, id, %{version: Brood.Server.Update.current_version()}})
  end

  # Brood Agent runs no HTTP server and ships no metrics backend, so the operator
  # surface for telemetry is this same authenticated socket: one method that
  # returns the daemon's aggregated counters and latency histograms.
  defp dispatch(%{"id" => id, "method" => "server.metrics"}, server) do
    send(server, {:response, id, Brood.Server.Metrics.report()})
  end

  defp dispatch(%{"id" => id, "method" => "auth.status"}, server) do
    send(server, {:response, id, auth_status()})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "auth.set",
           "params" => %{"provider" => provider, "key" => key}
         },
         server
       )
       when is_binary(provider) and is_binary(key) do
    case store_credential(provider, key) do
      :ok ->
        result =
          auth_status()
          |> Map.put(:provider, provider)
          |> put_login_default_model(provider)

        send(server, {:response, id, result})

      {:ok, %{default_model: model}} when is_binary(model) ->
        result =
          auth_status()
          |> Map.put(:provider, provider)
          |> Map.put(:default_model, %{provider: provider, model: model})

        send(server, {:response, id, result})

      {:error, reason} ->
        send(server, {:response, id, %{error: reason}})
    end
  end

  # Retained for protocol compatibility with older clients; Brood Agent never
  # copies or imports vendor CLI credential files across hosts.
  defp dispatch(
         %{
           "id" => id,
           "method" => "auth.import",
           "params" => %{"provider" => provider, "contents" => contents}
         },
         server
       )
       when is_binary(provider) and is_binary(contents) do
    {:error, reason} = Credentials.import_foreign(provider, contents)
    send(server, {:response, id, %{error: reason}})
  end

  defp dispatch(
         %{"id" => id, "method" => "auth.delete", "params" => %{"provider" => provider}},
         server
       )
       when is_binary(provider) do
    # `brood logout` clears whichever credential the user actually set (a
    # stored API key in auth.json or a CLI-boundary provider logout).
    stored = Credentials.delete(provider)
    cli_logout = Credentials.logout_cli(provider)

    case {stored, cli_logout} do
      {_, {:error, cli_reason}} ->
        send(server, {:response, id, %{error: cli_reason}})

      {:ok, _} ->
        send(server, {:response, id, Map.put(auth_status(), :provider, provider)})

      {_, :ok} ->
        send(server, {:response, id, Map.put(auth_status(), :provider, provider)})

      {{:error, reason}, :unsupported} ->
        send(server, {:response, id, %{error: cli_logout_guidance(provider, reason)}})
    end
  end

  # The value is accepted only while that agent has a pending secret request.
  # The response never echoes the value; only the name is confirmed.
  defp dispatch(
         %{
           "id" => id,
           "method" => "secret.submit",
           "params" => params
         } = request,
         server
       )
       when is_map(params) do
    agent = agent_id(request)
    value = params["value"] || params[:value]
    name = params["name"] || params[:name]

    cond do
      not is_binary(value) ->
        send(server, {:response, id, %{error: "secret value is required"}})

      true ->
        case Agents.snapshot(agent) do
          {:ok, conversation} ->
            pending = conversation[:pending_secret] || conversation["pending_secret"]
            pending_name = pending && (pending[:name] || pending["name"])

            cond do
              not is_map(pending) ->
                send(server, {:response, id, %{error: "no secret request pending"}})

              is_binary(name) and name != pending_name ->
                send(server, {:response, id, %{error: "secret request is no longer pending"}})

              true ->
                case Agents.store_secret(agent, value) do
                  {:ok, _} ->
                    send(server, {:response, id, %{stored: true, name: pending_name}})

                  :ok ->
                    send(server, {:response, id, %{stored: true, name: pending_name}})

                  {:error, reason} ->
                    send(server, {:response, id, %{error: reason}})
                end
            end

          {:error, reason} ->
            send(server, {:response, id, %{error: reason}})
        end
    end
  end

  defp dispatch(%{"id" => id, "method" => "secret.cancel"} = request, server) do
    agent = agent_id(request)

    case Agents.cancel_secret(agent) do
      {:ok, _} -> send(server, {:response, id, %{cancelled: true}})
      :ok -> send(server, {:response, id, %{cancelled: true}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  # One payload for every mesh surface: `brood mesh status`, the TUI roster,
  # and the web sidebar all read this, and the `mesh.changed` event carries
  # the identical map, so no client derives mesh state a second way.
  defp dispatch(%{"id" => id, "method" => "mesh.status"}, server) do
    send(server, {:response, id, Brood.Server.Mesh.status()})
  end

  defp dispatch(%{"id" => id, "method" => "channels.list"}, server) do
    send(server, {:response, id, %{channels: Channels.list()}})
  end

  defp dispatch(
         %{"id" => id, "method" => "channels.status", "params" => %{"channel" => channel}},
         server
       ) do
    reply_channel(server, id, Channels.status(channel))
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "channels.configure",
           "params" => %{"channel" => channel, "config" => config}
         },
         server
       )
       when is_binary(channel) and is_map(config) do
    reply_channel(server, id, Channels.configure(channel, config))
  end

  defp dispatch(
         %{"id" => id, "method" => "channels.disable", "params" => %{"channel" => channel}},
         server
       )
       when is_binary(channel) do
    reply_channel(server, id, Channels.disable(channel))
  end

  defp dispatch(%{"id" => id, "method" => "models.list"}, server) do
    send(server, {:response, id, %{models: Brood.Server.Provider.Router.available_models()}})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "models.pin",
           "params" => %{"provider" => provider, "model" => model, "pinned" => pinned}
         },
         server
       )
       when is_binary(provider) and is_binary(model) and is_boolean(pinned) do
    case PinnedModels.set_pin(provider, model, pinned) do
      :ok ->
        send(server, {:response, id, %{provider: provider, model: model, pinned: pinned}})

      {:error, reason} ->
        send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "schedules.list"}, server) do
    schedules =
      case Extensions.invoke(Scheduler, :list, [:all], []) do
        list when is_list(list) -> Enum.map(list, &serialize_schedule_json/1)
        _ -> []
      end

    send(server, {:response, id, %{schedules: schedules}})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "schedules.cancel",
           "params" => %{"name" => name} = params
         },
         server
       )
       when is_binary(name) do
    opts =
      case Map.get(params, "agent_id") do
        agent_id when is_binary(agent_id) and agent_id != "" -> [agent_id: agent_id]
        _ -> []
      end

    case Extensions.invoke(Scheduler, :cancel, [name, opts]) do
      :ok ->
        send(server, {:response, id, :ok})

      {:error, reason} ->
        send(server, {:response, id, %{error: to_string(reason)}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "daemon.prepare_restart"}, server) do
    case Agents.prepare_restart() do
      {:ok, ids} ->
        send(server, {:response, id, %{ids: ids}})

      {:error, reason} ->
        send(server, {:response, id, %{error: "prepare_restart failed: #{inspect(reason)}"}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "daemon.restart"}, server) do
    _ = Agents.prepare_restart()
    send(server, {:response, id, %{restarting: true, pid: System.pid()}})
    schedule_daemon_restart(daemon_restart_callback())
  end

  defp dispatch(%{"id" => id, "method" => "daemon.restart_terminals"} = request, server) do
    result =
      case {request[:local_transport], get_in(request, ["params", "target"])} do
        {true, target} when is_binary(target) and target != "" ->
          case validate_terminal_restart_target(target) do
            {:ok, resolved} ->
              Agents.broadcast_sync(%{
                event: "terminal_restart",
                target: resolved,
                source_connection_id: request["connection_id"]
              })

              %{broadcasted: true, target: resolved}

            {:error, reason} ->
              %{error: reason}
          end

        {true, _} ->
          %{error: "target is required"}

        _ ->
          %{error: "local connection required"}
      end

    send(server, {:response, id, result})
  end

  defp validate_terminal_restart_target(target) do
    if Path.type(target) != :absolute do
      {:error, "target must be an absolute path"}
    else
      expanded = Path.expand(target)

      expected =
        Path.join(
          Brood.Server.Paths.normalize_root(Brood.Server.Paths.state_dir()),
          "terminal-dev"
        )

      case File.lstat(expanded) do
        {:ok, %File.Stat{type: :regular, mode: mode}} ->
          resolved = Brood.Server.Paths.normalize_root(expanded)

          cond do
            resolved != expected ->
              {:error, "target must be state_dir/terminal-dev"}

            Bitwise.band(mode, 0o111) == 0 ->
              {:error, "target binary is not executable"}

            true ->
              {:ok, resolved}
          end

        {:ok, %File.Stat{type: :symlink}} ->
          {:error, "target must not be a symlink"}

        _ ->
          {:error, "target binary not found"}
      end
    end
  end

  defp dispatch(%{"id" => id, "method" => "daemon.stop"}, server) do
    send(server, {:response, id, %{stopping: true, pid: System.pid()}})

    Task.start(fn ->
      Process.sleep(100)
      System.stop(0)
    end)
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "agents.update",
           "params" => %{"agent_id" => agent_id} = params
         },
         server
       ) do
    changes =
      params
      |> Map.take([
        "name",
        "provider",
        "model",
        "effort",
        "service_tier",
        "fast_mode",
        "orchestrator",
        "permission_mode",
        "allow_outside_workdir",
        "context_limit",
        "compact_ratio",
        "handoff_ratio",
        "pinned"
      ])
      |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)

    case Agents.update_metadata(agent_id, changes) do
      {:ok, agent} ->
        if params["set_default"] == true and
             (Map.has_key?(params, "provider") or Map.has_key?(params, "model")) do
          # `/model` is both a conversation switch and the user's install-wide
          # choice for future conversations. Persist only after the guarded
          # agent update succeeds, so a context-limit rejection cannot change
          # the default behind the user's back.
          case AgentMetadata.update_defaults(%{provider: agent.provider, model: agent.model}) do
            {:ok, defaults} ->
              send(server, {:response, id, %{agent: agent, defaults: defaults}})

            {:error, reason} ->
              send(server, {:response, id, %{error: reason}})
          end
        else
          send(server, {:response, id, %{agent: agent}})
        end

      {:error, reason} ->
        send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(
         %{"id" => id, "method" => "agents.delete", "params" => %{"agent_id" => agent_id}},
         server
       ) do
    case Agents.delete(agent_id) do
      :ok -> send(server, {:response, id, %{ok: true}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  # Lifecycle, not a setting: hide the conversation from the roster and routing
  # registry without deleting it. `archived` defaults to true so a bare
  # /archive call matches Brood.archive/1; false restores it without requiring
  # the user to send a message.
  defp dispatch(
         %{
           "id" => id,
           "method" => "agents.archive",
           "params" => %{"agent_id" => agent_id} = params
         },
         server
       ) do
    archived = Map.get(params, "archived", true) != false

    case Agents.update_metadata(agent_id, %{archived: archived}) do
      # Keep the payload delete-shaped ({ok:true} only). Returning the agent
      # summary would trip the client's result.Agent path and dismiss the
      # agent-list overlay /archive just opened.
      {:ok, _agent} -> send(server, {:response, id, %{ok: true}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(
         %{"id" => id, "method" => "agents.close", "params" => %{"agent_id" => agent_id}},
         server
       ) do
    case Agents.close(agent_id) do
      # Keep the payload delete-shaped ({ok:true} only). Returning the agent
      # summary would trip the client's result.Agent path and dismiss the
      # agent-list overlay mid-management.
      {:ok, _agent} -> send(server, {:response, id, %{ok: true}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  # The stop itself is daemon-wide, but the roster that rides back replaces
  # the asking terminal's list wholesale — so it has to be this connection's
  # project, or one worktree's stop repopulates another's agent list.
  defp dispatch(%{"id" => id, "method" => "agents.stop_all"} = request, server) do
    {:ok, result} = Agents.stop_all_runs()
    scoped = Map.update!(result, :agents, &Agents.in_scope(&1, request["scope"]))
    send(server, {:response, id, scoped})
  end

  defp dispatch(%{"id" => id, "method" => "conversation.fork"} = request, server) do
    params = Map.get(request, "params", %{})
    from_id = agent_id(request)
    through = params["through"] || params[:through]

    through =
      cond do
        is_integer(through) ->
          through

        is_binary(through) ->
          case Integer.parse(through) do
            {n, ""} -> n
            _ -> -1
          end

        true ->
          -1
      end

    case Agents.fork(from_id, through) do
      {:ok, result} -> send(server, {:response, id, result})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "agents.create"} = request, server) do
    params = Map.get(request, "params") || %{}
    scope = request["scope"] || if(is_map(params), do: params["scope"], else: nil)
    orchestrator = if is_map(params), do: Map.get(params, "orchestrator"), else: nil

    if is_nil(orchestrator) or is_boolean(orchestrator) do
      case Agents.create(project_root: scope, orchestrator: orchestrator == true) do
        {:ok, agent} ->
          {:ok, conversation} = Agents.snapshot(agent.id)
          send(server, {:response, id, %{agent: agent, conversation: conversation}})

        {:error, reason} ->
          send(server, {:response, id, %{error: reason}})
      end
    else
      send(server, {:response, id, %{error: "invalid agent metadata"}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.goal"} = request, server) do
    agent = agent_id(request)
    params = Map.get(request, "params", %{})

    result =
      case params do
        %{"action" => "clear"} ->
          Agents.clear_goal(agent)

        %{"action" => "resume"} ->
          Agents.resume_goal(agent)

        %{"action" => "set", "goal" => goal} when is_binary(goal) ->
          Agents.set_goal(agent, goal)

        %{"goal" => goal} when is_binary(goal) ->
          Agents.set_goal(agent, goal)

        _ ->
          Agents.snapshot(agent)
      end

    reply_agent(server, id, result)
  end

  defp dispatch(%{"id" => id, "method" => "conversation.get"} = request, server) do
    agent = agent_id(request)
    started_at = System.monotonic_time()
    result = ConversationRead.get(agent)

    result =
      case result do
        {:ok, conversation} ->
          case AgentMetadata.mark_read(agent) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "Dispatch conversation.get could not mark #{agent} read: #{AgentMetadata.format_error(reason)}"
              )
          end

          Agents.broadcast_agent_updated(agent)

          :telemetry.execute(
            [:brood, :conversation, :open],
            %{duration: System.monotonic_time() - started_at},
            %{agent_id: agent, woke?: false}
          )

          {:ok,
           window_conversation(ConversationRead.for_display(conversation), request["params"])}

        other ->
          other
      end

    reply_agent(server, id, result)
  end

  # Explicit marker for the conversation already on screen, whose new replies
  # arrive as stream events rather than a fresh snapshot. The reply carries no
  # agent summary on purpose: it must not disturb an open agent-list overlay.
  defp dispatch(%{"id" => id, "method" => "conversation.read"} = request, server) do
    case Agents.mark_read(agent_id(request)) do
      {:ok, _agent} -> send(server, {:response, id, %{read: true}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.events"} = request, server) do
    params = request["params"] || %{}

    case ConversationStore.events(agent_id(request), params) do
      {:ok, page} -> send(server, {:response, id, page})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.search"} = request, server) do
    send(server, {:response, id, conversation_search(request)})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.send",
           "params" => %{"text" => text} = params
         } = request,
         server
       )
       when is_binary(text) do
    # A channel-owned conversation (e.g. Telegram) still accepts a send from
    # here: the agent's reply is mirrored back to the owning channel through
    # its event subscription, so this is an additional dialogue surface
    # rather than a fork.
    #
    # Optional "attachments" carries stored metadata maps returned by
    # conversation.attach; normalize drops anything malformed.
    attachments = Attachments.normalize(params["attachments"] || [])
    reply_agent(server, id, Agents.submit(agent_id(request), String.trim(text), attachments))
  end

  # Uploads image bytes (base64) from the client into the durable attachment
  # store for the addressed agent. The client may sit on the far side of a TCP
  # gateway, so file paths are meaningless here — bytes must travel inline.
  # Only images are accepted; text snippets are inlined client-side instead.
  defp dispatch(
         %{"id" => id, "method" => "conversation.attach", "params" => %{"data" => data} = params} =
           request,
         server
       )
       when is_binary(data) do
    name =
      if is_binary(params["name"]) and params["name"] != "",
        do: params["name"],
        else: "attachment"

    case attach_upload(agent_id(request), name, data) do
      {:ok, stored} -> send(server, {:response, id, stored})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.handoff.commit",
           "params" => %{"agent_id" => source, "token" => token}
         },
         server
       ) do
    case Agents.commit_handoff(source, token) do
      {:ok, result} -> send(server, {:response, id, result})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.handoff.cancel",
           "params" => %{"agent_id" => source, "token" => token}
         },
         server
       ) do
    case Agents.cancel_handoff(source, token) do
      {:ok, result} -> send(server, {:response, id, result})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.steer"} = request, server) do
    reply_agent(server, id, Agents.steer(agent_id(request)))
  end

  defp dispatch(%{"id" => id, "method" => "conversation.unqueue"} = request, server) do
    case Agents.unqueue(agent_id(request)) do
      {:ok, result} -> send(server, {:response, id, result})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.queue.reorder",
           "params" => %{"order" => order}
         } = request,
         server
       )
       when is_list(order) do
    reply_agent(server, id, Agents.reorder_queue(agent_id(request), order))
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.queue.remove",
           "params" => %{"id" => inbox_id}
         } = request,
         server
       )
       when is_binary(inbox_id) do
    reply_agent(server, id, Agents.remove_from_queue(agent_id(request), inbox_id))
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.queue.send_now",
           "params" => %{"id" => inbox_id}
         } = request,
         server
       )
       when is_binary(inbox_id) do
    reply_agent(server, id, Agents.send_queued_now(agent_id(request), inbox_id))
  end

  defp dispatch(%{"id" => id, "method" => "conversation.unsteer"} = request, server) do
    case Agents.unsteer(agent_id(request)) do
      {:ok, conversation} -> send(server, {:response, id, %{conversation: conversation}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.cancel"} = request, server) do
    reply_agent(server, id, Agents.cancel(agent_id(request)))
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "conversation.manual_approval",
           "params" => %{"call_id" => call_id, "decision" => decision} = params
         } = request,
         server
       )
       when is_binary(call_id) and is_binary(decision) do
    agent = params["agent_id"] || agent_id(request)
    reply_agent(server, id, Agents.resolve_manual_approval(agent, call_id, decision))
  end

  defp dispatch(%{"id" => id, "method" => "worktree.list"} = request, server) do
    root = request["scope"]

    trees =
      case Brood.Server.GitWorktree.list(root) do
        {:ok, entries} ->
          entries
          |> then(&Extensions.invoke(Brood.Server.PullRequest, :attach, [&1, root], &1))
          |> Enum.map(fn tree ->
            %{
              path: tree.path,
              branch: tree.branch,
              head: tree.head,
              managed: Brood.Server.GitWorktree.managed_path?(tree.path),
              primary: Brood.Server.GitWorktree.primary?(root, tree.path),
              pr: tree.pr
            }
          end)

        {:error, _} ->
          []
      end

    send(server, {:response, id, %{worktrees: trees, project_root: root}})
  end

  defp dispatch(%{"id" => id, "method" => "worktree.create"} = request, server) do
    params = Map.get(request, "params") || %{}
    branch = (is_map(params) && params["branch"]) || request["branch"]
    root = request["scope"]
    orchestrator = if is_map(params), do: Map.get(params, "orchestrator"), else: nil

    cond do
      not is_binary(branch) or String.trim(branch) == "" ->
        send(server, {:response, id, %{error: "branch is required"}})

      not is_binary(root) or root == "" ->
        send(server, {:response, id, %{error: "no project scope"}})

      not (is_nil(orchestrator) or is_boolean(orchestrator)) ->
        send(server, {:response, id, %{error: "invalid agent metadata"}})

      true ->
        case Brood.Server.GitWorktree.add(root, String.trim(branch)) do
          {:ok, tree} ->
            case Agents.create(
                   project_root: root,
                   work_root: tree.path,
                   orchestrator: orchestrator == true
                 ) do
              {:ok, agent} ->
                {:ok, conversation} = Agents.snapshot(agent.id)

                send(
                  server,
                  {:response, id,
                   %{
                     agent: agent,
                     conversation: conversation,
                     worktree: %{
                       path: tree.path,
                       branch: tree.branch,
                       head: tree.head,
                       created: tree[:created?] == true,
                       managed: Brood.Server.GitWorktree.managed_path?(tree.path)
                     }
                   }}
                )

              {:error, reason} ->
                send(server, {:response, id, %{error: reason}})
            end

          {:error, reason} ->
            send(server, {:response, id, %{error: worktree_error(reason)}})
        end
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.new"}, server) do
    case Agents.create() do
      {:ok, agent} ->
        {:ok, conversation} = Agents.snapshot(agent.id)
        send(server, {:response, id, %{agent: agent, conversation: conversation}})

      {:error, reason} ->
        send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(
         %{"id" => id, "method" => "conversation.compact", "params" => params} = request,
         server
       )
       when is_map(params) do
    case Agents.compact(agent_id(request), params["focus"]) do
      {:ok, conversation} -> send(server, {:response, id, %{conversation: conversation}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "conversation.compact"} = request, server) do
    case Agents.compact(agent_id(request)) do
      {:ok, conversation} -> send(server, {:response, id, %{conversation: conversation}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => method} = request, server)
       when method in ["curator.get", "curator.set"] do
    result =
      case {request[:local_transport], method, request["params"]} do
        {true, "curator.get", _} ->
          %{curator: Brood.Server.Curator.status(agent_id(request))}

        {true, "curator.set", %{"enabled" => enabled} = params} when is_boolean(enabled) ->
          case Agents.set_curator(enabled, params["onboarding"] == true) do
            :ok -> %{curator: Brood.Server.Curator.status(agent_id(request))}
            {:error, reason} -> %{error: reason}
          end

        {true, _, _} ->
          %{error: "invalid curator decision"}

        _ ->
          %{error: "local connection required"}
      end

    send(server, {:response, id, result})
  end

  defp dispatch(%{"id" => id, "method" => "onboarding.complete"}, server) do
    case Onboarding.complete() do
      :ok -> send(server, {:response, id, %{onboarded: true, onboarding: Onboarding.status()}})
      {:error, reason} -> send(server, {:response, id, %{error: reason}})
    end
  end

  # The terminal board view: cards for the connection's project scope plus
  # every in-scope agent's parsed TODO.md, keyed by agent id, so one request
  # renders both columns and per-agent plans.
  defp dispatch(%{"id" => id, "method" => "project.files"} = request, server) do
    root = project_scope(request)
    files = Brood.Server.ProjectFiles.list(root)
    send(server, {:response, id, %{files: files, project_root: root}})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "project.file.read",
           "params" => %{"path" => path}
         } = request,
         server
       )
       when is_binary(path) do
    result =
      case Brood.Server.ProjectFiles.read(project_scope(request), path) do
        {:ok, file} -> %{file: file}
        {:error, reason} -> %{error: reason}
      end

    send(server, {:response, id, result})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "attachment.read",
           "params" => %{"agent_id" => agent_id, "sha256" => sha256}
         },
         server
       )
       when is_binary(agent_id) and is_binary(sha256) do
    result =
      case Attachments.read(agent_id, sha256) do
        {:ok, payload} -> payload
        {:error, reason} -> %{error: reason}
      end

    send(server, {:response, id, result})
  end

  defp dispatch(%{"id" => id, "method" => "attachment.read", "params" => params}, server)
       when is_map(params) do
    error =
      cond do
        not is_binary(Map.get(params, "agent_id")) -> "agent_id must be a string"
        not is_binary(Map.get(params, "sha256")) -> "sha256 must be a string"
        true -> "invalid params"
      end

    send(server, {:response, id, %{error: error}})
  end

  defp dispatch(%{"id" => id, "method" => "attachment.read"}, server) do
    send(server, {:response, id, %{error: "agent_id and sha256 are required"}})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "project.file.write",
           "params" => %{"path" => path, "content" => content}
         } = request,
         server
       )
       when is_binary(path) and is_binary(content) do
    connection_id = Map.fetch!(request, "connection_id")
    root = project_scope(request)

    result =
      case Brood.Server.ProjectFiles.write(root, path, content) do
        {:ok, file, previous} ->
          record_gateway_write(root, connection_id, path, previous, content)
          %{file: file}

        {:error, reason} ->
          %{error: reason}
      end

    send(server, {:response, id, result})
  end

  defp dispatch(%{"id" => id, "method" => "project.file.write"}, server) do
    send(server, {:response, id, %{error: :invalid_params}})
  end

  defp dispatch(%{"id" => id, "method" => "board.snapshot"} = request, server) do
    root = board_scope(request)
    snapshot = Extensions.invoke(Brood.Server.Board, :snapshot, [root], %{cards: []})

    todos =
      Agents.list(root)
      |> Map.new(fn agent -> {agent.id, Brood.Server.Todo.read(agent.id)} end)

    send(
      server,
      {:response, id, Map.merge(snapshot, %{project_root: root, todos: todos})}
    )
  end

  defp dispatch(%{"id" => id, "method" => "defaults.get"}, server) do
    send(server, {:response, id, %{defaults: AgentMetadata.payload()}})
  end

  defp dispatch(%{"id" => id, "method" => "defaults.update", "params" => params}, server)
       when is_map(params) do
    changes =
      params
      |> Map.take([
        "provider",
        "model",
        "effort",
        "fast_mode",
        "permission_mode",
        "context_limit",
        "compact_ratio",
        "handoff_ratio"
      ])
      |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)

    case AgentMetadata.update_defaults(changes) do
      {:ok, defaults} ->
        if Map.has_key?(changes, :context_limit) or Map.has_key?(changes, :compact_ratio) or
             Map.has_key?(changes, :handoff_ratio) do
          if Process.whereis(Agents), do: Agents.refresh_live_settings()
        end

        send(server, {:response, id, %{defaults: defaults}})

      {:error, reason} ->
        send(server, {:response, id, %{error: reason}})
    end
  end

  defp dispatch(%{"id" => id, "method" => "defaults.update"}, server) do
    send(server, {:response, id, %{error: "invalid defaults"}})
  end

  defp dispatch(%{"id" => id, "method" => "mcp.list"}, server) do
    send(server, {:response, id, mcp_snapshot()})
  end

  defp dispatch(
         %{
           "id" => id,
           "method" => "mcp.set",
           "params" => %{"id" => server_id, "config" => config}
         },
         server
       )
       when is_binary(server_id) and is_map(config) do
    result =
      case MCP.Manager.put(server_id, config) do
        {:ok, _} -> mcp_snapshot()
        {:error, reason} -> %{error: reason}
      end

    send(server, {:response, id, result})
  end

  defp dispatch(
         %{"id" => id, "method" => "mcp.delete", "params" => %{"id" => server_id}},
         server
       )
       when is_binary(server_id) do
    result =
      case MCP.Manager.delete(server_id) do
        :ok -> mcp_snapshot()
        {:error, reason} -> %{error: reason}
      end

    send(server, {:response, id, result})
  end

  defp dispatch(%{"id" => id}, server),
    do: send(server, {:response, id, %{error: "unknown_request"}})

  defp serialize_schedule_json(schedule) when is_map(schedule) do
    schedule
    |> Map.update(:kind, nil, fn
      k when is_atom(k) -> Atom.to_string(k)
      k -> k
    end)
    |> Map.update(:on, nil, fn
      {:match, pattern} -> "match:" <> to_string(pattern)
      other when is_atom(other) and not is_nil(other) -> Atom.to_string(other)
      other -> other
    end)
  end

  defp mcp_snapshot do
    {:ok, servers} = MCP.Manager.list()
    %{servers: servers, status: MCP.status()}
  end

  # Reject an oversize upload from base64 length math (4 chars encode 3
  # bytes) before paying for the decode, then re-check the exact decoded size.
  defp attach_upload(agent_id, name, data) when is_binary(agent_id) do
    max = Attachments.max_intake_bytes()

    with :ok <- check_upload_size(name, div(byte_size(data) * 3, 4) - 2, max),
         {:ok, binary} <- decode_upload(name, data),
         :ok <- check_upload_size(name, byte_size(binary), max),
         {:ok, media_type} <- detect_upload_type(name, binary),
         {:ok, stored} <- Attachments.store(binary, media_type, agent_id) do
      {:ok, Map.put(stored, :bytes, byte_size(binary))}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "cannot store #{name}: #{inspect(reason)}"}
    end
  end

  defp attach_upload(_agent_id, _name, _data), do: {:error, "missing agent_id"}

  defp check_upload_size(name, size, max) when size > max,
    do: {:error, "#{name} is #{size} bytes; images over #{max} bytes are not accepted"}

  defp check_upload_size(_name, _size, _max), do: :ok

  defp decode_upload(name, data) do
    case Base.decode64(data, ignore: :whitespace) do
      {:ok, binary} -> {:ok, binary}
      :error -> {:error, "#{name}: attachment data is not valid base64"}
    end
  end

  defp detect_upload_type(name, binary) do
    case Attachments.detect_media_type(binary) do
      {:ok, media_type} -> {:ok, media_type}
      {:error, reason} -> {:error, "#{name}: #{reason}"}
    end
  end

  # An explicit params root wins over the handshake scope so a client can ask
  # for another worktree's board; both are normalized to one spelling.
  defp worktree_error(reason) when is_binary(reason), do: reason
  defp worktree_error(:not_a_git_repository), do: "not a git repository"
  defp worktree_error(:invalid_branch), do: "branch is required"
  defp worktree_error(:ambiguous_remote_branch), do: "branch exists on multiple remotes"
  defp worktree_error(reason), do: inspect(reason)

  # File-browser scope: a connection's reported project root, or the daemon's
  # own project root when it reported none. Brood always runs in a project, so
  # project.files/read/write resolve to that cwd rather than a null "no scope"
  # state. Reads and writes stay confined to the resolved root by
  # ProjectFiles.safe_path (no absolute paths, no `..`, no symlinks).
  defp project_scope(request) do
    case request["scope"] do
      root when is_binary(root) and root != "" -> root
      _ -> Brood.Server.Paths.project_root()
    end
  end

  defp record_gateway_write(root, connection_id, path, previous, content) do
    {added, removed, patch} = file_patch(previous, content)

    Mutations.record(root, %{
      actor_kind: "gateway",
      actor_id: connection_id,
      parent_id: nil,
      eval_id: nil,
      path: path,
      op: "write",
      lines_added: added,
      lines_removed: removed,
      patch: patch,
      worktree_root: root
    })
  end

  defp file_patch(previous, content) do
    {added, removed, lines} =
      previous
      |> String.split("\n")
      |> List.myers_difference(String.split(content, "\n"))
      |> Enum.reduce({0, 0, []}, fn
        {:eq, chunk}, {added, removed, lines} ->
          {added, removed, [eq_lines(chunk) | lines]}

        {:del, chunk}, {added, removed, lines} ->
          {added, removed + length(chunk), [del_lines(chunk) | lines]}

        {:ins, chunk}, {added, removed, lines} ->
          {added + length(chunk), removed, [ins_lines(chunk) | lines]}
      end)

    {added, removed, lines |> Enum.reverse() |> List.flatten() |> Enum.join("\n")}
  end

  defp eq_lines(chunk), do: Enum.map(chunk, &(" " <> &1))
  defp del_lines(chunk), do: Enum.map(chunk, &("-" <> &1))
  defp ins_lines(chunk), do: Enum.map(chunk, &("+" <> &1))

  defp board_scope(request) do
    case get_in(request, ["params", "project_root"]) do
      root when is_binary(root) -> Brood.Server.Paths.normalize_root(root) || request["scope"]
      _ -> request["scope"]
    end
  end

  @search_query_max 200
  @search_per_agent 5
  @search_limit 100
  @search_snippet_window 140

  defp conversation_search(request) do
    params = request["params"] || %{}
    query = params["query"]

    if not is_binary(query) or String.trim(query) == "" do
      %{error: "empty query"}
    else
      query = query |> String.trim() |> String.slice(0, @search_query_max)
      include_archived? = params["archived"] == true

      results =
        request["scope"]
        |> Agents.list()
        |> Enum.reject(fn agent -> not include_archived? and agent.archived == true end)
        |> Enum.sort_by(&search_recency_key/1, :desc)
        |> Enum.flat_map(&search_agent_messages(&1, query))
        |> Enum.take(@search_limit)

      %{results: results}
    end
  end

  defp search_recency_key(agent) do
    case agent.last_active_at do
      ts when is_binary(ts) ->
        case DateTime.from_iso8601(ts) do
          {:ok, datetime, _} -> DateTime.to_unix(datetime, :microsecond)
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp search_agent_messages(agent, query) do
    {:ok, active} = ConversationStore.load(agent.id)
    %{messages: messages} = ConversationRead.for_display(%{agent_id: agent.id, messages: active})
    needle = String.downcase(query)

    messages
    |> Enum.with_index()
    |> Enum.filter(fn {message, _index} ->
      message.role in ["user", "assistant"] and
        String.contains?(String.downcase(message.text), needle)
    end)
    |> Enum.take(@search_per_agent)
    |> Enum.map(fn {message, index} ->
      %{
        agent_id: agent.id,
        message_index: index,
        role: message.role,
        title: agent.name,
        snippet: search_snippet(message.text, query)
      }
    end)
  end

  defp search_snippet(text, query) do
    down = String.downcase(text)
    needle = String.downcase(query)
    start = String.length(hd(String.split(down, needle, parts: 2)))
    mid = start + div(String.length(needle), 2)
    from = max(mid - div(@search_snippet_window, 2), 0)
    excerpt = String.slice(text, from, @search_snippet_window)
    prefix = if from > 0, do: "…", else: ""
    suffix = if from + String.length(excerpt) < String.length(text), do: "…", else: ""
    prefix <> excerpt <> suffix
  end

  defp agent_id(%{"params" => %{"agent_id" => id}}) when is_binary(id), do: id
  defp agent_id(_), do: nil

  defp reply_agent(server, id, {:ok, conversation}),
    do: send(server, {:response, id, %{conversation: conversation}})

  defp reply_agent(server, id, {:error, reason}),
    do: send(server, {:response, id, %{error: reason}})

  # conversation.get may ask for a newest-N window so the terminal can paint
  # immediately. Omitting limit keeps as many rows as fit in a single frame. `before` skips that many newest messages so a later page
  # can walk older history.
  def window_conversation(conversation, params) when is_map(conversation) do
    messages = Map.get(conversation, :messages) || []
    total = length(messages)
    limit = window_int(params, "limit")
    before = window_int(params, "before") || 0

    {page, omitted} =
      cond do
        limit == nil or limit <= 0 ->
          {messages, 0}

        true ->
          newest_skip = min(max(before, 0), total)
          available = total - newest_skip
          take = min(limit, available)
          start = max(available - take, 0)
          {Enum.slice(messages, start, take), start}
      end

    ConversationRead.bound_page(conversation, page, omitted, total)
  end

  defp window_int(params, "limit" = key) when is_map(params) do
    parse_window_int(Map.get(params, key) || Map.get(params, :limit))
  end

  defp window_int(params, "before" = key) when is_map(params) do
    parse_window_int(Map.get(params, key) || Map.get(params, :before))
  end

  defp window_int(_, _), do: nil

  defp parse_window_int(n) when is_integer(n) and n >= 0, do: n
  defp parse_window_int(n) when is_float(n) and n >= 0, do: trunc(n)

  defp parse_window_int(n) when is_binary(n) do
    case Integer.parse(n) do
      {value, ""} when value >= 0 -> value
      _ -> nil
    end
  end

  defp parse_window_int(_), do: nil

  defp reply_channel(server, id, {:error, reason}),
    do: send(server, {:response, id, %{error: reason}})

  defp reply_channel(server, id, channel) when is_map(channel),
    do: send(server, {:response, id, %{channel: channel}})

  defp put_login_default_model(result, provider) do
    if conversation_login?(provider) do
      Map.put(result, :default_model, Router.provider_default_model(provider))
    else
      result
    end
  end

  defp conversation_login?(provider) do
    provider in Credentials.providers() or provider in Credentials.registered_providers()
  end

  defp store_credential(provider, host) when provider in ["ollama", "llamacpp"] do
    case Local.configure(provider, host) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp store_credential(provider, key), do: Credentials.put(provider, key)

  defp cli_logout_guidance("claude_code", _reason),
    do: "Claude Code manages its own sign-in; run `claude auth logout` on the daemon host"

  defp cli_logout_guidance("muse_code", _reason),
    do: "Muse Code manages its own sign-in; run `muse logout` on the daemon host"

  defp cli_logout_guidance("antigravity", _reason),
    do: "Antigravity manages its own sign-in; sign out via the `agy` CLI on the daemon host"

  defp cli_logout_guidance(_provider, reason), do: reason

  defp auth_status, do: %{auth: Credentials.report()}

  defp schedule_daemon_restart(callback) do
    Task.start(fn ->
      Process.sleep(100)
      callback.()
    end)
  end

  defp daemon_restart_callback do
    Application.get_env(:brood_server, :daemon_restart, fn -> System.stop(75) end)
  end
end
