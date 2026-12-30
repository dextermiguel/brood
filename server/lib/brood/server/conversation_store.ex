defmodule Brood.Server.ConversationStore do
  @moduledoc false

  require Logger

  @default_agent "agent-1"

  def load(agent_id \\ @default_agent) do
    messages =
      case File.read(path(agent_id)) do
        {:ok, contents} -> replay(contents)
        {:error, :enoent} -> []
        {:error, _} -> []
      end

    {:ok, messages}
  end

  def load_with_context(agent_id \\ @default_agent) do
    started_at = System.monotonic_time()

    {result, status, bytes} =
      case File.read(path(agent_id)) do
        {:ok, contents} ->
          {{:ok, replay_with_context(contents)}, :loaded, byte_size(contents)}

        {:error, :enoent} ->
          {{:ok, empty_context()}, :missing, 0}

        {:error, _reason} ->
          {{:ok, empty_context()}, :error, 0}
      end

    :telemetry.execute(
      [:brood, :transcript, :load],
      %{duration: System.monotonic_time() - started_at, bytes: bytes},
      %{agent_id: agent_id, status: status}
    )

    result
  end

  defp empty_context do
    %{
      messages: [],
      input: [],
      context_provider: nil,
      context_model: nil,
      metadata: %{},
      inbox: []
    }
  end

  def append_compact(agent_id \\ @default_agent),
    do: append(agent_id, %{event: "conversation.compact", at: now()})

  @doc """
  Prepends archived rows for display only. The caller supplies the authoritative
  active segment, including any changes not reflected in the journal.
  """
  def with_history(agent_id, messages) do
    {latest, older} =
      path(agent_id)
      |> File.stream!(:line)
      |> Enum.reduce({[], []}, fn line, {rows, older} = acc ->
        case Jason.decode(line) do
          {:ok, %{"event" => "conversation.reset"}} ->
            {[], []}

          {:ok, %{"event" => "conversation.compact"} = event} ->
            {[], [{rows, event["retained_count"]} | older]}

          {:ok, %{"event" => "message"} = event} ->
            {replay_message(event, rows), older}

          _ ->
            acc
        end
      end)

    latest = Enum.reverse(latest)
    {history, current} = find_segment(older, latest, boundary_key(messages)) || {older, latest}
    prepend_history(history, current, tag_summary(messages, history))
  rescue
    File.Error -> messages
  end

  # The journal can advance after the snapshot was taken. Start at the
  # newest matching boundary, even if the next compact is only partly written.
  defp find_segment(_, _, nil), do: nil

  defp find_segment(older, current, key) do
    case {boundary_key(current), older} do
      {^key, _} -> {older, current}
      {_, [{rows, _} | rest]} -> find_segment(rest, Enum.reverse(rows), key)
      _ -> nil
    end
  end

  defp boundary_key([summary, %{kind: "compaction"} = marker | _]) do
    if Brood.Server.Compaction.summary_row?(summary),
      do: {summary.text, marker.text}
  end

  defp boundary_key(_), do: nil

  # Work backwards: the retained tail belongs after the next boundary, not
  # before it as well. Compare adjacent *journal* segments, not live rows
  # which may have been pruned or enriched since they were written.
  # Only synthesize a legacy kind immediately after a recorded compact.
  # A user quoting the summary header elsewhere is still an ordinary user.
  defp tag_summary([head | tail] = rows, [_ | _]) do
    if Brood.Server.Compaction.summary_row?(head),
      do: [Map.put(head, :kind, "summary") | tail],
      else: rows
  end

  defp tag_summary(rows, _), do: rows

  defp prepend_history([], _next, messages), do: messages

  defp prepend_history([{rows, retained} | older], next, messages) do
    previous = Enum.reverse(rows)
    boundary = next |> Enum.take(2) |> Enum.take_while(&boundary?/1)
    copies = Enum.drop(next, length(boundary))

    count =
      if is_integer(retained) and retained >= 0 do
        if retained <= length(copies) and retained <= length(previous), do: retained, else: 0
      else
        legacy_overlap(previous, boundary, copies)
      end

    archive = rows |> Enum.drop(count) |> Enum.reverse() |> tag_summary(older)
    prepend_history(older, previous, archive ++ messages)
  end

  defp boundary?(%{kind: "compaction"}), do: true
  defp boundary?(row), do: Brood.Server.Compaction.summary_row?(row)

  # Old markers record how many rows were summarized. This disambiguates
  # repeated turns and rows whose timestamp was generated afresh on append.
  defp legacy_overlap(previous, boundary, copies) do
    with %{text: text} when is_binary(text) <-
           Enum.find(boundary, &match?(%{kind: "compaction"}, &1)),
         [_, dropped] <- Regex.run(~r/summarized (\d+) messages/, text) do
      tail = Enum.drop(previous, String.to_integer(dropped))

      if length(tail) <= length(copies) and
           Enum.zip_reduce(tail, copies, true, fn a, b, matches ->
             matches and Map.delete(a, :at) == Map.delete(b, :at)
           end) do
        length(tail)
      else
        matching_tail(previous, copies)
      end
    else
      _ -> matching_tail(previous, copies)
    end
  end

  # For older journals lacking a dropped count, require a contiguous match
  # (including timestamps), never global deduplication by message text.
  defp matching_tail([], _copies), do: 0
  defp matching_tail(_previous, []), do: 0

  defp matching_tail([row | rest] = previous, [row | _] = copies) do
    if List.starts_with?(copies, previous),
      do: length(previous),
      else: matching_tail(rest, copies)
  end

  defp matching_tail([_ | rest], copies), do: matching_tail(rest, copies)

  def append_compact(agent_id, retained_count)
      when is_integer(retained_count) and retained_count >= 0,
      do:
        append(agent_id, %{
          event: "conversation.compact",
          retained_count: retained_count,
          at: now()
        })

  def append_metadata(metadata, agent_id) when is_map(metadata),
    do: append(agent_id, %{event: "conversation.metadata", metadata: metadata, at: now()})

  def append_provider_session(session, agent_id) when is_map(session),
    do: append(agent_id, %{event: "provider.session", session: session, at: now()})

  def clear_provider_session(agent_id),
    do: append(agent_id, %{event: "provider.session", session: nil, at: now()})

  @doc "Durably records an abnormal conversation-process exit for later diagnosis."
  def append_crash(agent_id, crashed_pid, reason)
      when is_binary(agent_id) and is_binary(crashed_pid) and is_binary(reason) do
    # Crashes are journaled per agent, so nothing counts them across the
    # swarm: a daemon-wide crash rate is exactly what an operator needs.
    :telemetry.execute(
      [:brood, :conversation, :crashed],
      %{count: 1},
      %{agent_id: agent_id, reason: reason}
    )

    append(agent_id, %{
      event: "conversation.crashed",
      crashed_pid: crashed_pid,
      reason: reason,
      at: now()
    })
  end

  # Inbox entries are journaled before acknowledgement. A committed inbox
  # message carries its entry id, so replay removes it after a restart.
  def acknowledge_background(agent_id, job_id),
    do: append(agent_id, %{event: "background.acknowledged", job_id: job_id, at: now()})

  def background_acknowledgements(agent_id) do
    {:ok, replay} = load_with_context(agent_id)
    Map.get(replay, :background_acknowledgements, MapSet.new())
  end

  def append_inbox(item, agent_id) when is_map(item),
    do: append(agent_id, %{event: "inbox.enqueued", inbox: item, at: now()})

  # A recalled (unqueued) message leaves the live inbox but its enqueue entry
  # is still journaled. Write a tombstone so replay drops it instead of
  # resurrecting and redelivering it after a restart.
  def append_inbox_recalled(inbox_id, agent_id) when is_binary(inbox_id),
    do: append(agent_id, %{event: "inbox.recalled", inbox_id: inbox_id, at: now()})

  def append_inbox_message(message, inbox_id, agent_id) when is_binary(inbox_id),
    do: append_inbox_message(message, [inbox_id], agent_id)

  def append_inbox_message(message, [inbox_id | _] = inbox_ids, agent_id)
      when is_map(message) do
    at = Map.get(message, :at) || now()

    append(
      agent_id,
      message
      |> Map.put(:event, "message")
      |> Map.put(:inbox_id, inbox_id)
      |> Map.put(:inbox_ids, inbox_ids)
      |> Map.put(:at, at)
    )
  end

  def append_context_items(items, provider, agent_id)
      when is_list(items) and is_binary(provider),
      do:
        append(agent_id, %{event: "response.context", provider: provider, items: items, at: now()})

  # Compatibility writer for callers that have no provider identity. Untagged
  # continuations are intentionally never reused; canonical transcript replay
  # remains safe after upgrades and provider switches.
  def append_context_items(items, agent_id) when is_list(items),
    do: append(agent_id, %{event: "response.context", items: items, at: now()})

  def append_message(message, agent_id \\ @default_agent)

  def append_message(%{role: "tool"} = message, agent_id) do
    at = Map.get(message, :at) || now()
    append(agent_id, message |> Map.put(:event, "message") |> Map.put(:at, at))
  end

  def append_message(%{role: role, text: text} = message, agent_id) do
    at = Map.get(message, :at) || now()
    event = %{event: "message", role: role, text: text, at: at}

    event =
      case Brood.Server.Attachments.normalize(Map.get(message, :attachments, [])) do
        [] -> event
        attachments -> Map.put(event, :attachments, attachments)
      end

    # kind marks rows that carry a provider role but a different origin (a
    # legacy summary is "user" text nobody typed). It must survive replay,
    # or a restart hands clients rows they cannot tell apart.
    event =
      case Map.get(message, :kind) do
        kind when is_binary(kind) and kind != "" -> Map.put(event, :kind, kind)
        _ -> event
      end

    event =
      case Map.get(message, :mention_context) do
        ctx when is_binary(ctx) and ctx != "" -> Map.put(event, :mention_context, ctx)
        _ -> event
      end

    append(agent_id, event)
  end

  def path(agent_id), do: Path.join([agents_dir(), agent_id, "conversation.jsonl"])

  def agent_ids do
    case File.ls(agents_dir()) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&File.dir?(Path.join(agents_dir(), &1)))
        |> Enum.filter(&File.regular?(path(&1)))
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc """
  Search durable transcripts for a substring.

  Options:
    * `:limit` (default 20) — max hits
    * `:agent_id` — restrict to one agent
    * `:roles` (default `["user", "assistant"]`) — message roles to match
    * `:include_retired` (default false) — also scan retired-agents-* trees
    * `:include_tools` (default false) — also match tool code/output

  Returns a list of `%{agent_id, role, at, text, path}` ordered by recency (`at` desc).
  """
  def search(query, opts \\ []) when is_binary(query) do
    query = String.trim(query)
    if query == "", do: [], else: do_search(query, opts)
  end

  defp do_search(query, opts) do
    limit = Keyword.get(opts, :limit, 20) |> max(1)
    roles = opts |> Keyword.get(:roles, ["user", "assistant"]) |> MapSet.new()
    include_tools? = Keyword.get(opts, :include_tools, false)
    needle = String.downcase(query)

    opts
    |> search_targets()
    |> Enum.flat_map(fn {agent_id, path} ->
      search_file(path, agent_id, needle, roles, include_tools?)
    end)
    |> Enum.sort_by(& &1.at, :desc)
    |> Enum.take(limit)
  end

  defp search_targets(opts) do
    case Keyword.get(opts, :agent_id) do
      id when is_binary(id) and id != "" ->
        [{id, path(id)}]

      _ ->
        active =
          agent_ids()
          |> Enum.map(&{&1, path(&1)})

        retired =
          if Keyword.get(opts, :include_retired, false),
            do: retired_transcripts(),
            else: []

        active ++ retired
    end
    |> Enum.filter(fn {_id, path} -> File.regular?(path) end)
  end

  defp retired_transcripts do
    state = state_dir()

    case File.ls(state) do
      {:ok, entries} ->
        entries
        |> Enum.filter(&String.starts_with?(&1, "retired-agents-"))
        |> Enum.flat_map(fn dir ->
          root = Path.join(state, dir)

          case File.ls(root) do
            {:ok, agents} ->
              Enum.map(agents, fn id ->
                {id, Path.join([root, id, "conversation.jsonl"])}
              end)

            _ ->
              []
          end
        end)

      _ ->
        []
    end
  end

  defp search_file(path, agent_id, needle, roles, include_tools?) do
    path
    |> File.stream!(:line)
    |> Enum.reduce([], fn line, acc ->
      case Jason.decode(line) do
        {:ok, %{"event" => "message", "role" => role} = event} ->
          if MapSet.member?(roles, role) or (include_tools? and role == "tool") do
            text = searchable_text(event)

            if text != "" and String.contains?(String.downcase(text), needle) do
              [
                %{
                  agent_id: agent_id,
                  name: agent_name(agent_id, path),
                  role: role,
                  at: event["at"] || "",
                  text: String.slice(text, 0, 280),
                  path: path
                }
                | acc
              ]
            else
              acc
            end
          else
            acc
          end

        {:ok, %{"event" => "conversation.crashed", "reason" => reason} = event}
        when is_binary(reason) ->
          text = "conversation crashed: " <> reason

          if String.contains?(String.downcase(text), needle) do
            [
              %{
                agent_id: agent_id,
                name: agent_name(agent_id, path),
                role: "system",
                at: event["at"] || "",
                text: String.slice(text, 0, 280),
                path: path
              }
              | acc
            ]
          else
            acc
          end

        _ ->
          acc
      end
    end)
  end

  defp searchable_text(%{"role" => "tool"} = event) do
    [event["code"], event["output"], event["tool"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  defp searchable_text(%{"text" => text}) when is_binary(text), do: text
  defp searchable_text(_), do: ""

  # Move the former single transcript into the first agent exactly once. If an
  # agent-1 log was created before migration, retain both histories in order.
  def migrate_legacy do
    ids = agent_ids()

    if File.regular?(legacy_path()) do
      destination = path(@default_agent)
      :ok = File.mkdir_p(Path.dirname(destination))
      legacy = File.read!(legacy_path())
      existing = if File.regular?(destination), do: File.read!(destination), else: ""
      :ok = File.write(destination, legacy <> existing)
      :ok = File.rm(legacy_path())
      Enum.uniq([@default_agent | ids])
    else
      ids
    end
  end

  @doc """
  Most recent meaningful conversation timestamp: user/peer arrival, assistant
  settlement, or a failed run returning idle. Tool and metadata churn are
  ignored so roster rows do not jump while a response streams.
  """
  def last_activity_at(agent_id) when is_binary(agent_id) do
    Brood.Server.AgentMetadata.load(agent_id).last_active_at
  end

  @doc """
  Roster summary for an agent. Returns `%{message_count: integer, preview: binary}`.
  """
  def summary_info(agent_id) when is_binary(agent_id) do
    metadata = Brood.Server.AgentMetadata.load(agent_id)
    %{message_count: metadata.message_count, preview: metadata.preview}
  end

  defp meaningful_activity_at(%{event: "message", role: role, at: at})
       when role in ["user", "assistant", "sent"] and is_binary(at) and at != "",
       do: at

  defp meaningful_activity_at(%{event: event, at: at})
       when event in ["inbox.enqueued", "conversation.crashed"] and is_binary(at) and at != "",
       do: at

  defp meaningful_activity_at(_event), do: nil

  defp format_preview(0, _text), do: "New agent"

  defp format_preview(_count, text) when is_binary(text) and text != "" do
    text
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, 72)
  end

  defp format_preview(_count, _), do: "Working…"

  # Provider response items can contain opaque, provider-specific state (for
  # example encrypted reasoning or function-call objects). They are not part of
  # the durable transcript boundary: a process restart must work even if the
  # next request uses a different provider. Keep old response.context events
  # readable in the log, but deliberately ignore them during replay.
  defp replay_with_context(contents) do
    initial = %{
      messages: [],
      inbox: [],
      metadata: %{},
      provider_session: nil
    }

    folded =
      contents
      |> String.split("\n", trim: true)
      |> Enum.reduce(initial, fn line, acc ->
        case Jason.decode(line) do
          {:ok, event} when is_map(event) ->
            fold_replay_event(event, acc)

          _ ->
            acc
        end
      end)

    %{
      messages: Enum.reverse(folded.messages),
      input: [],
      context_provider: folded.provider_session && folded.provider_session.provider,
      context_model: folded.provider_session && folded.provider_session.model,
      provider_session: folded.provider_session,
      metadata: folded.metadata,
      background_acknowledgements: Map.get(folded, :background_acknowledgements, MapSet.new()),
      inbox:
        Enum.reverse(folded.inbox)
        |> Enum.reject(fn item ->
          MapSet.member?(Map.get(folded, :background_acknowledgements, MapSet.new()), item.id)
        end)
    }
  end

  defp fold_replay_event(%{"event" => "background.acknowledged", "job_id" => id}, acc) do
    Map.update(acc, :background_acknowledgements, MapSet.new([id]), &MapSet.put(&1, id))
  end

  defp fold_replay_event(%{"event" => event}, acc)
       when event in ["conversation.reset", "conversation.compact"] do
    %{
      messages: [],
      inbox: [],
      metadata: %{},
      provider_session: nil,
      background_acknowledgements: Map.get(acc, :background_acknowledgements, MapSet.new())
    }
  end

  defp fold_replay_event(%{"event" => "conversation.metadata", "metadata" => value}, acc)
       when is_map(value) do
    %{acc | metadata: metadata_from_event(value)}
  end

  defp fold_replay_event(%{"event" => "provider.session", "session" => value}, acc)
       when is_map(value) do
    %{acc | provider_session: provider_session_from_event(value)}
  end

  defp fold_replay_event(%{"event" => "provider.session", "session" => nil}, acc) do
    %{acc | provider_session: nil}
  end

  defp fold_replay_event(%{"event" => "inbox.enqueued", "inbox" => item}, acc) do
    case inbox_item(item) do
      nil -> acc
      item -> %{acc | inbox: [item | acc.inbox]}
    end
  end

  defp fold_replay_event(%{"event" => "inbox.recalled", "inbox_id" => id}, acc)
       when is_binary(id) do
    %{acc | inbox: Enum.reject(acc.inbox, &(&1.id == id))}
  end

  defp fold_replay_event(%{"event" => "message"} = event, acc) do
    acc =
      case event["inbox_id"] do
        id when is_binary(id) and id != "" ->
          %{acc | inbox: Enum.reject(acc.inbox, &(&1.id in Map.get(event, "inbox_ids", [id])))}

        _ ->
          acc
      end

    %{acc | messages: replay_message(event, acc.messages)}
  end

  defp fold_replay_event(_event, acc), do: acc

  @metadata_keys %{
    "provider" => :provider,
    "model" => :model,
    "context_limit" => :context_limit,
    "input_tokens" => :input_tokens,
    "input_tokens_source" => :input_tokens_source,
    "cached_input_tokens" => :cached_input_tokens,
    "output_tokens" => :output_tokens,
    "usage_input_tokens" => :usage_input_tokens,
    "usage_cache_tokens" => :usage_cache_tokens,
    "usage_output_tokens" => :usage_output_tokens,
    "usage_turns" => :usage_turns,
    "effort" => :effort,
    "service_tier" => :service_tier,
    "fast_mode" => :fast_mode,
    "orchestrator" => :orchestrator,
    "pending_question" => :pending_question,
    "pending_secret" => :pending_secret,
    "projection" => :projection
  }

  @provider_session_keys %{
    "provider" => :provider,
    "model" => :model,
    "session_id" => :session_id,
    "cursor" => :cursor,
    "version" => :version,
    "cwd" => :cwd
  }

  defp provider_session_from_event(session) do
    Enum.reduce(@provider_session_keys, %{}, fn {json_key, atom_key}, restored ->
      case Map.fetch(session, json_key) do
        {:ok, value} -> Map.put(restored, atom_key, value)
        :error -> restored
      end
    end)
  end

  defp metadata_from_event(metadata) do
    Enum.reduce(@metadata_keys, %{}, fn {json_key, atom_key}, restored ->
      case Map.fetch(metadata, json_key) do
        {:ok, value} -> Map.put(restored, atom_key, value)
        :error -> restored
      end
    end)
  end

  # Admission must distinguish an empty inbox from a failed or torn read.
  def strict_pending(agent_id) do
    with {:ok, contents} <- File.read(path(agent_id)),
         true <- String.ends_with?(contents, "\n") do
      contents
      |> String.split("\n", trim: true)
      |> Enum.reduce_while(
        %{inbox: [], messages: [], metadata: %{}, provider_session: nil},
        fn line, acc ->
          case Jason.decode(line) do
            # Normal replay omits queued timestamps. Manual admission needs
            # the original receipt even if the live process was replaced.
            {:ok, %{"event" => "inbox.enqueued", "inbox" => raw}} ->
              case inbox_item(raw) do
                nil ->
                  {:halt, :invalid}

                item ->
                  item = if is_binary(raw["at"]), do: Map.put(item, :at, raw["at"]), else: item
                  {:cont, %{acc | inbox: [item | acc.inbox]}}
              end

            {:ok, %{"event" => "inbox.enqueued"}} ->
              {:halt, :invalid}

            {:ok, %{"event" => _} = event} ->
              folded = fold_replay_event(event, acc)
              {:cont, %{folded | messages: []}}

            _ ->
              {:halt, :invalid}
          end
        end
      )
      |> case do
        :invalid ->
          {:error, :unreadable_journal}

        state ->
          ack = Map.get(state, :background_acknowledgements, MapSet.new())
          {:ok, state.inbox |> Enum.reverse() |> Enum.reject(&MapSet.member?(ack, &1.id))}
      end
    else
      _ -> {:error, :unreadable_journal}
    end
  end

  # Slice 2 (card 3695): the journal's inbox projection for one agent, so the
  # live Conversation can assert its at-rest invariant against disk without a
  # full transcript replay. Reads the same events replay_inbox/1 folds.
  def journaled_inbox(agent_id) when is_binary(agent_id) do
    case File.read(path(agent_id)) do
      {:ok, contents} -> replay_inbox(contents)
      _ -> []
    end
  end

  # Slice 4 (card 3695): the raw journal, so a reconnecting client (or an
  # operator) rebuilds its view from the log instead of probing live memory.
  # `after:` is the last-seen event `at` timestamp; `limit:` pages forward.
  def events(agent_id, opts \\ []) when is_binary(agent_id) do
    opts = Map.new(opts)
    limit = event_page_limit(Map.get(opts, :limit) || Map.get(opts, "limit"))
    after_at = Map.get(opts, :after) || Map.get(opts, "after")

    case read_events(agent_id) do
      {:ok, events} ->
        rest = drop_through(events, after_at)
        page = Enum.take(rest, limit)

        {:ok,
         %{
           events: page,
           cursor: event_cursor(List.last(page)),
           has_more: length(rest) > length(page)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_events(agent_id) do
    case File.read(path(agent_id)) do
      {:ok, contents} ->
        {:ok,
         contents
         |> String.split("\n", trim: true)
         |> Enum.flat_map(fn line ->
           case Jason.decode(line) do
             {:ok, event} when is_map(event) -> [event]
             _ -> []
           end
         end)}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drop_through(events, after_at) when after_at in [nil, ""], do: events

  defp drop_through(events, after_at) when is_binary(after_at) do
    {_, rest} = Enum.split_while(events, fn event -> event["at"] != after_at end)

    case rest do
      [_match | tail] -> tail
      [] -> events
    end
  end

  defp drop_through(events, _), do: events

  defp event_cursor(%{"at" => at}) when is_binary(at), do: at
  defp event_cursor(_), do: nil

  defp event_page_limit(n) when is_integer(n) and n > 0, do: min(n, 1_000)
  defp event_page_limit(_), do: 200

  defp replay_inbox(contents) do
    acknowledged =
      contents
      |> String.split("\n", trim: true)
      |> Enum.reduce(MapSet.new(), fn line, ids ->
        case Jason.decode(line) do
          {:ok, %{"event" => "background.acknowledged", "job_id" => id}} -> MapSet.put(ids, id)
          _ -> ids
        end
      end)

    contents
    |> String.split("\n", trim: true)
    |> Enum.reduce([], fn line, inbox ->
      case Jason.decode(line) do
        {:ok, %{"event" => event}} when event in ["conversation.reset", "conversation.compact"] ->
          []

        {:ok, %{"event" => "inbox.enqueued", "inbox" => item}} ->
          case inbox_item(item) do
            nil -> inbox
            item -> [item | inbox]
          end

        {:ok, %{"event" => "inbox.recalled", "inbox_id" => id}} when is_binary(id) ->
          Enum.reject(inbox, &(&1.id == id))

        {:ok, %{"event" => "message", "inbox_id" => id} = event} when is_binary(id) ->
          Enum.reject(inbox, &(&1.id in Map.get(event, "inbox_ids", [id])))

        _ ->
          inbox
      end
    end)
    |> Enum.reverse()
    |> Enum.reject(&MapSet.member?(acknowledged, &1.id))
  end

  defp inbox_item(%{"id" => id, "sender" => sender, "text" => text, "hops" => hops} = item)
       when is_binary(id) and is_binary(sender) and is_binary(text) and is_integer(hops) do
    restored = %{id: id, sender: sender, text: text, hops: hops}

    restored =
      if item["completion"],
        do: Map.put(restored, :completion, item["completion"]),
        else: restored

    restored =
      case Brood.Server.Attachments.normalize(item["attachments"] || []) do
        [] -> restored
        attachments -> Map.put(restored, :attachments, attachments)
      end

    restored =
      case item["mention_context"] do
        ctx when is_binary(ctx) and ctx != "" -> Map.put(restored, :mention_context, ctx)
        _ -> restored
      end

    case item["lane"] do
      lane when lane in ["inbox", "steer", "daemon"] -> Map.put(restored, :lane, lane)
      _ -> restored
    end
  end

  defp inbox_item(_), do: nil

  defp replay(contents) do
    contents
    |> String.split("
",
      trim: true
    )
    |> Enum.reduce([], fn line, messages ->
      case Jason.decode(line) do
        {:ok, %{"event" => event}} when event in ["conversation.reset", "conversation.compact"] ->
          []

        {:ok, %{"event" => "message"} = event} ->
          replay_message(event, messages)

        _ ->
          messages
      end
    end)
    |> Enum.reverse()
  end

  defp replay_message(%{"role" => "tool"} = event, messages),
    do: [tool_message(event) | messages]

  defp replay_message(%{"role" => role, "text" => text} = event, messages) do
    [
      restore_message(
        role,
        text,
        event["attachments"],
        event["kind"],
        event["mention_context"],
        event["at"]
      )
      | messages
    ]
  end

  defp replay_message(_, messages), do: messages

  # Attachment metadata survives replay; absent attachments mean none. The
  # bytes themselves are hydrated lazily at provider-request time, so replay
  # never touches the filesystem here.
  defp restore_message(role, text, attachments, kind, mention_context, at) do
    message =
      case Brood.Server.Attachments.normalize(attachments || []) do
        [] -> %{role: role, text: text}
        restored -> %{role: role, text: text, attachments: restored}
      end

    message =
      if is_binary(kind) and kind != "" do
        Map.put(message, :kind, kind)
      else
        message
      end

    message =
      if is_binary(mention_context) and mention_context != "" do
        Map.put(message, :mention_context, mention_context)
      else
        message
      end

    if is_binary(at) and at != "" do
      Map.put(message, :at, at)
    else
      message
    end
  end

  defp tool_message(event) do
    msg = %{
      role: "tool",
      tool: event["tool"],
      call_id: event["call_id"],
      code: event["code"],
      description: event["description"],
      status: event["status"],
      output: event["output"],
      files_changed: event["files_changed"] || 0,
      lines_changed: event["lines_changed"] || 0,
      diff: restore_diff(event["diff"])
    }

    msg =
      if is_binary(event["thought_signature"]) and event["thought_signature"] != "" do
        Map.put(msg, :thought_signature, event["thought_signature"])
      else
        msg
      end

    if is_binary(event["at"]) and event["at"] != "" do
      Map.put(msg, :at, event["at"])
    else
      msg
    end
  end

  # Transcripts written before diff capture carry no "diff" key at all, and a
  # malformed entry must not take the whole reload down: anything unexpected
  # replays as "no diff" beside counts that still render.
  defp restore_diff(entries) when is_list(entries), do: Enum.flat_map(entries, &diff_entry/1)
  defp restore_diff(_), do: []

  defp diff_entry(%{"path" => path, "patch" => patch} = entry) when is_binary(path) do
    [
      %{
        path: path,
        status: entry["status"] || "modified",
        added: entry["added"] || 0,
        removed: entry["removed"] || 0,
        patch: patch || "",
        truncated: entry["truncated"] == true
      }
    ]
  end

  defp diff_entry(_), do: []

  defp append(agent_id, event), do: write_jsonl(path(agent_id), event)

  defp write_jsonl(path, event) do
    :ok = File.mkdir_p(Path.dirname(path))
    event = event |> Map.put_new(:pid, inspect(self())) |> Map.put_new(:at, now())
    encoded = Jason.encode!(event) <> "\n"

    if roster_event?(event) do
      id = Path.basename(Path.dirname(path))

      Brood.Server.AgentMetadata.with_agent_lock(id, fn ->
        case File.write(path, encoded, [:append]) do
          :ok ->
            :ok = apply_roster_summary(id, event)
            :ok

          error ->
            error
        end
      end)
    else
      File.write(path, encoded, [:append])
    end
  end

  defp apply_roster_summary(id, event) do
    case Brood.Server.AgentMetadata.update(id, fn metadata ->
           roster_changes(metadata, event)
         end) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ConversationStore skipped roster summary update for #{id}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp roster_event?(%{event: event})
       when event in ["conversation.reset", "conversation.compact", "message"],
       do: true

  defp roster_event?(event), do: meaningful_activity_at(event) != nil

  defp roster_changes(metadata, event) do
    case meaningful_activity_at(event) do
      nil -> roster_count_preview(metadata, event)
      at -> Map.put(roster_count_preview(metadata, event), :last_active_at, at)
    end
  end

  defp roster_count_preview(_metadata, %{event: event})
       when event in ["conversation.reset", "conversation.compact"] do
    %{message_count: 0, preview: "New agent"}
  end

  defp roster_count_preview(metadata, %{event: "message", role: role})
       when role in ["tool", "reasoning"] do
    %{message_count: current_message_count(metadata) + 1}
  end

  defp roster_count_preview(metadata, %{event: "message", text: text})
       when is_binary(text) do
    count = current_message_count(metadata) + 1
    %{message_count: count, preview: format_preview(count, text)}
  end

  defp roster_count_preview(metadata, %{event: "message"}) do
    %{message_count: current_message_count(metadata) + 1}
  end

  defp roster_count_preview(_metadata, _event), do: %{}

  defp current_message_count(%{message_count: count}) when is_integer(count) and count >= 0,
    do: count

  defp current_message_count(_), do: 0

  defp agent_name(agent_id, transcript_path) do
    meta = Path.join(Path.dirname(transcript_path), "metadata.json")

    with true <- File.regular?(meta),
         {:ok, contents} <- File.read(meta),
         {:ok, %{"name" => name}} <- Jason.decode(contents),
         true <- is_binary(name) and name != "" do
      name
    else
      _ ->
        case Brood.Server.AgentMetadata.load(agent_id) do
          %{name: name} when is_binary(name) and name != "" -> name
          _ -> agent_id
        end
    end
  end

  defp agents_dir, do: Path.join(state_dir(), "agents")

  defp legacy_path, do: Path.join(state_dir(), "conversation.jsonl")

  defp state_dir,
    do: Brood.Server.Paths.state_dir()

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
