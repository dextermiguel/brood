defmodule Brood.Server.Board do
  @moduledoc """
  The daemon-owned kanban board of canonical user asks.

  A card is one ask, not one utterance: repeated phrasings of the same
  request fold into the card that already exists, and a closed card the user
  raises again is resurrected rather than duplicated. The board is a single
  writer (this GenServer) over an append-only event log at
  `<state_dir>/board.jsonl`; in-memory state is the fold of that log and is
  rebuilt at boot, so a crash between two mutations loses nothing but the
  half-written trailing line.

  Agents never touch the log. Every read and mutation goes through this
  module (and the `Brood.*` facade wrappers around it).
  """

  use Brood.Extension
  use GenServer

  @impl Brood.Extension
  def info do
    %{
      name: "board",
      description: "Daemon-owned kanban board of canonical user asks",
      exports: [
        "Brood.Server.Board.snapshot/1",
        "Brood.Server.Board.open/3",
        "Brood.Server.Board.card/1",
        "Brood.Server.Board.claim/2",
        "Brood.Server.Board.move/2",
        "Brood.Server.Board.match/2"
      ]
    }
  end

  alias Brood.Server.Paths

  @name __MODULE__
  @statuses ~w(backlog active done dropped)
  @closed_statuses ~w(done dropped)

  # Forward moves are the only legal edges; done/dropped -> active exists but
  # is deliberately reachable only through resurrect/1, which also bumps the
  # resurrection count so a recurring ask is visible as recurring.
  @transitions %{
    {"backlog", "active"} => true,
    # Abandoning an ask before anyone starts on it is ordinary, so backlog
    # drops directly without a detour through active.
    {"backlog", "dropped"} => true,
    {"active", "done"} => true,
    {"active", "dropped"} => true
  }

  # Trigram-Jaccard thresholds, chosen from measured separation rather than
  # taste. Against "Fix the login button on mobile": rephrasings of the same
  # ask score 0.65-0.73 ("fix login button mobile", "the login button on
  # mobile is broken, fix it"), while near-miss neighbours that share most of
  # their words but ask for something else score 0.35-0.60 ("Fix the signup
  # button on mobile", "the logout button on mobile logs out twice", "the
  # login button on desktop is misaligned") and unrelated asks score under
  # 0.1. Strong sits above the near misses so auto-attach never merges two
  # distinct asks; weak sits below them so those neighbours still surface as
  # suggestions the agent can mention.
  #
  # Strong is deliberately biased high: a false merge destroys a distinct ask
  # (it becomes a turn on someone else's card and is never worked), while a
  # false open only costs a duplicate the user can drop. Two restatements of
  # one question that share no vocabulary ("is something wrong with the
  # daemon?" / "what's taking up so much CPU?", 0.175) cannot be folded by any
  # threshold that still keeps "signup button" and "login button" (0.595)
  # apart - such turns are kept off the board by the request-shape gate
  # below rather than by the matcher.
  @strong_threshold 0.62
  @weak_threshold 0.15

  @max_turn_chars 4_000
  @max_title_chars 80

  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, @name))
  end

  @doc "Thresholds are part of the matcher contract; tests and callers read them here."
  def strong_threshold, do: @strong_threshold
  def weak_threshold, do: @weak_threshold
  def statuses, do: @statuses

  @doc """
  The client-facing projection for one project root: every card without its
  turn bodies, plus `turns_count`. This shape is a contract with the terminal
  board view - extend it, never reshape it.
  """
  def snapshot(project_root, server \\ @name),
    do: GenServer.call(server, {:snapshot, project_root})

  @doc "One card with its full turn history, or nil."
  def card(card_id, server \\ @name), do: GenServer.call(server, {:card, card_id})

  @doc "Every card, newest activity first, across all project roots."
  def list(server \\ @name), do: GenServer.call(server, :list)

  @doc "Opens a card explicitly. `opts` accepts :owner_agent and :status."
  def open(project_root, title, opts \\ [], server \\ @name),
    do: GenServer.call(server, {:open, project_root, title, opts})

  @doc "Appends a user turn to an existing card."
  def attach_turn(card_id, text, agent_id, server \\ @name),
    do: GenServer.call(server, {:attach_turn, card_id, text, agent_id})

  @doc "Guarded status move. Returns {:error, {:invalid_transition, from, to}}."
  def move(card_id, status, server \\ @name), do: GenServer.call(server, {:move, card_id, status})

  @doc "Reopens a done/dropped card, preserving its turns and counting the recurrence."
  def resurrect(card_id, server \\ @name), do: GenServer.call(server, {:resurrect, card_id})

  @doc "First-claim-wins ownership. Returns {:error, {:assigned, other_agent}} when taken."
  def claim(card_id, agent_id, server \\ @name),
    do: GenServer.call(server, {:claim, card_id, agent_id})

  @doc "Reassigns ownership regardless of the current owner."
  def assign(card_id, agent_id, server \\ @name),
    do: GenServer.call(server, {:assign, card_id, agent_id})

  @doc "Drops ownership, leaving the card in place."
  def release(card_id, server \\ @name), do: GenServer.call(server, {:release, card_id})

  @doc "Renames a card."
  def retitle(card_id, title, server \\ @name),
    do: GenServer.call(server, {:retitle, card_id, title})

  @doc """
  Fuzzy match `text` against the project's cards.

  Normalized character-trigram Jaccard over the title and each attached turn,
  best document wins, `String.jaro_distance/2` breaking ties. Returns
  `[{score, card}]` at or above the weak threshold, strongest first.
  """
  def match(project_root, text, server \\ @name),
    do: GenServer.call(server, {:match, project_root, text})

  @doc "Releases every card owned by `agent_id` (retirement/archival hook)."
  def release_agent(agent_id, server \\ @name),
    do: GenServer.call(server, {:release_agent, agent_id})

  @impl true
  def init(options) do
    path = Keyword.get(options, :path) || default_path!(options)
    File.mkdir_p!(Path.dirname(path))
    {cards, next_id} = hydrate(path)

    # Agents may not be up yet (supervision order) and can restart under us;
    # the subscribe loop is self-healing rather than a boot-time dependency.
    if Keyword.get(options, :subscribe?, true), do: send(self(), :subscribe_agents)

    {:ok,
     %{
       path: path,
       cards: cards,
       next_id: next_id,
       subscribe?: Keyword.get(options, :subscribe?, true)
     }}
  end

  @impl true
  def handle_call({:snapshot, project_root}, _from, state) do
    cards =
      state
      |> scoped(project_root)
      |> Enum.map(&summarize/1)

    {:reply, %{cards: cards}, state}
  end

  def handle_call({:card, card_id}, _from, state),
    do: {:reply, Map.get(state.cards, card_id), state}

  def handle_call(:list, _from, state),
    do: {:reply, state.cards |> Map.values() |> sort_cards(), state}

  def handle_call({:open, project_root, title, opts}, _from, state) do
    case normalize_title(title) do
      "" ->
        {:reply, {:error, :empty_title}, state}

      title ->
        status = Keyword.get(opts, :status, "backlog")

        if status in @statuses do
          {card, state} =
            do_open(state, project_root, title, Keyword.get(opts, :owner_agent), status)

          {:reply, {:ok, card}, state}
        else
          {:reply, {:error, {:invalid_status, status}}, state}
        end
    end
  end

  def handle_call({:attach_turn, card_id, text, agent_id}, _from, state) do
    with_card(state, card_id, fn card, state ->
      {card, state} = do_attach(state, card, text, agent_id)
      {{:ok, card}, state}
    end)
  end

  def handle_call({:move, card_id, status}, _from, state) do
    with_card(state, card_id, fn card, state ->
      cond do
        status not in @statuses ->
          {{:error, {:invalid_status, status}}, state}

        @transitions[{card.status, status}] ->
          {card, state} =
            commit(
              state,
              "card.moved",
              card,
              %{"from" => card.status, "to" => status},
              &%{&1 | status: status}
            )

          {{:ok, card}, state}

        true ->
          {{:error, {:invalid_transition, card.status, status}}, state}
      end
    end)
  end

  def handle_call({:resurrect, card_id}, _from, state) do
    with_card(state, card_id, fn card, state ->
      if card.status in @closed_statuses do
        {card, state} =
          commit(state, "card.resurrected", card, %{"from" => card.status}, fn card ->
            %{card | status: "active", resurrected: card.resurrected + 1}
          end)

        {{:ok, card}, state}
      else
        {{:error, {:invalid_transition, card.status, "active"}}, state}
      end
    end)
  end

  def handle_call({:claim, card_id, agent_id}, _from, state) do
    with_card(state, card_id, fn card, state ->
      case card.owner_agent do
        nil ->
          {card, state} = do_assign(state, card, agent_id)
          {{:ok, card}, state}

        ^agent_id ->
          {{:ok, card}, state}

        other ->
          {{:error, {:assigned, other}}, state}
      end
    end)
  end

  def handle_call({:assign, card_id, agent_id}, _from, state) do
    with_card(state, card_id, fn card, state ->
      {card, state} = do_assign(state, card, agent_id)
      {{:ok, card}, state}
    end)
  end

  def handle_call({:release, card_id}, _from, state) do
    with_card(state, card_id, fn card, state ->
      {card, state} = do_release(state, card)
      {{:ok, card}, state}
    end)
  end

  def handle_call({:retitle, card_id, title}, _from, state) do
    with_card(state, card_id, fn card, state ->
      case normalize_title(title) do
        "" ->
          {{:error, :empty_title}, state}

        title ->
          {card, state} =
            commit(state, "card.retitled", card, %{"title" => title}, &%{&1 | title: title})

          {{:ok, card}, state}
      end
    end)
  end

  def handle_call({:match, project_root, text}, _from, state),
    do: {:reply, ranked(state, project_root, text), state}

  def handle_call({:release_agent, agent_id}, _from, state) do
    {released, state} =
      state.cards
      |> Map.values()
      |> Enum.filter(&(&1.owner_agent == agent_id))
      |> Enum.reduce({[], state}, fn card, {released, state} ->
        {card, state} = do_release(state, card)
        {[card.id | released], state}
      end)

    {:reply, {:ok, Enum.reverse(released)}, state}
  end

  @impl true
  def handle_info(:subscribe_agents, state) do
    case Process.whereis(Brood.Server.Agents) do
      pid when is_pid(pid) ->
        Process.monitor(pid)
        Brood.Server.Agents.subscribe(self(), :observer)

      _ ->
        Process.send_after(self(), :subscribe_agents, 1_000)
    end

    {:noreply, state}
  catch
    :exit, _reason ->
      Process.send_after(self(), :subscribe_agents, 1_000)
      {:noreply, state}
  end

  # Retirement and archival both surface as a roster broadcast: an archived
  # agent is still listed, a retired one is gone. Either way it can no longer
  # own work, so its cards go back to unowned instead of stranding.
  def handle_info({:conversation_event, %{event: "agents.updated", agents: agents}}, state) do
    live =
      for agent <- agents, agent[:archived] != true, into: MapSet.new(), do: agent.id

    stale =
      state.cards
      |> Map.values()
      |> Enum.filter(&(is_binary(&1.owner_agent) and not MapSet.member?(live, &1.owner_agent)))

    state =
      Enum.reduce(stale, state, fn card, state ->
        {_card, state} = do_release(state, card)
        state
      end)

    {:noreply, state}
  end

  def handle_info({:conversation_event, _event}, state), do: {:noreply, state}

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    if state.subscribe?, do: Process.send_after(self(), :subscribe_agents, 1_000)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  ## Mutations ---------------------------------------------------------------

  defp do_open(state, project_root, title, owner_agent, status) do
    now = timestamp()
    id = Integer.to_string(state.next_id)

    card = %{
      id: id,
      title: title,
      status: status,
      owner_agent: owner_agent,
      project_root: project_root,
      opened_at: now,
      updated_at: now,
      resurrected: 0,
      turns: []
    }

    append(state, %{
      "type" => "card.opened",
      "at" => now,
      "card_id" => id,
      "title" => title,
      "status" => status,
      "owner_agent" => owner_agent,
      "project_root" => project_root
    })

    {card, %{state | cards: Map.put(state.cards, id, card), next_id: state.next_id + 1}}
  end

  defp do_attach(state, card, text, agent_id) do
    text = trim_turn(text)
    now = timestamp()

    append(state, %{
      "type" => "turn.attached",
      "at" => now,
      "card_id" => card.id,
      "text" => text,
      "agent_id" => agent_id
    })

    card = %{
      card
      | turns: card.turns ++ [%{text: text, agent_id: agent_id, at: now}],
        updated_at: now
    }

    {card, %{state | cards: Map.put(state.cards, card.id, card)}}
  end

  defp do_assign(state, card, agent_id),
    do:
      commit(
        state,
        "card.assigned",
        card,
        %{"agent_id" => agent_id},
        &%{&1 | owner_agent: agent_id}
      )

  defp do_release(state, card),
    do: commit(state, "card.released", card, %{}, &%{&1 | owner_agent: nil})

  # Every mutation is one appended event plus one in-memory update, in that
  # order: a crash after the append replays into the same state at boot.
  defp commit(state, type, card, payload, update) do
    now = timestamp()

    append(
      state,
      payload |> Map.merge(%{"type" => type, "at" => now, "card_id" => card.id})
    )

    card = card |> update.() |> Map.put(:updated_at, now)
    {card, %{state | cards: Map.put(state.cards, card.id, card)}}
  end

  defp with_card(state, card_id, fun) do
    case Map.get(state.cards, card_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      card ->
        {reply, state} = fun.(card, state)
        {:reply, reply, state}
    end
  end

  ## Matching ----------------------------------------------------------------

  defp ranked(state, project_root, text) do
    query = normalize(text)
    query_grams = trigrams(query)

    state
    |> scoped(project_root)
    |> Enum.map(fn card -> {score(card, query, query_grams), card} end)
    |> Enum.filter(fn {{jaccard, _jaro}, _card} -> jaccard >= @weak_threshold end)
    |> Enum.sort_by(fn {{jaccard, jaro}, card} -> {-jaccard, -jaro, card.id} end)
    |> Enum.map(fn {{jaccard, _jaro}, card} -> {jaccard, card} end)
  end

  # Each card is a bag of documents (its title and every attached turn) and
  # scores as its best-matching document. Folding them into one blob instead
  # would let a long card dilute its own strongest phrasing away.
  defp score(card, query, query_grams) do
    query_words = content_words(query)

    [card.title | Enum.map(card.turns, & &1.text)]
    |> Enum.map(&normalize/1)
    |> Enum.reduce({0.0, 0.0}, fn document, {best_jaccard, best_jaro} ->
      jaccard = max(jaccard(trigrams(document), query_grams), containment(document, query_words))
      jaro = jaro(document, query)
      {max(best_jaccard, jaccard), max(best_jaro, jaro)}
    end)
  end

  # Character trigrams alone cannot tell a restatement ("the login button on
  # mobile is broken, please fix") from a sibling ask ("fix the signup button
  # on mobile") - they score within a hundredth of each other. Content-word
  # containment can: a restatement reuses every meaningful word of the ask it
  # restates, while a sibling swaps one out. Scaled below 1.0 so containment
  # alone reads as a strong match without ever outranking a literal repeat,
  # and floored at a few words so terse asks cannot swallow each other.
  @containment_weight 0.7
  @containment_min_words 3
  @stopwords ~w(the a an and or but if then so of to in on at for with from by is are was were be been being do does did done have has had it its this that these those i we you they me my our your please can could would should will just about into over under again now not no yes as up out)

  defp containment(document, query_words) do
    document_words = content_words(document)

    smaller =
      if MapSet.size(query_words) <= MapSet.size(document_words),
        do: query_words,
        else: document_words

    larger = if smaller == query_words, do: document_words, else: query_words

    if MapSet.size(smaller) < @containment_min_words do
      0.0
    else
      shared = MapSet.size(MapSet.intersection(smaller, larger))
      @containment_weight * shared / MapSet.size(smaller)
    end
  end

  defp content_words(text) do
    text
    |> normalize()
    |> String.split(" ", trim: true)
    |> Enum.reject(&(String.length(&1) < 3 or &1 in @stopwords))
    |> MapSet.new()
  end

  defp normalize(text) do
    text
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, " ")
    |> String.trim()
  end

  defp trigrams(""), do: MapSet.new()

  defp trigrams(text) do
    padded = " " <> text <> " "

    if String.length(padded) < 3 do
      MapSet.new([padded])
    else
      padded
      |> String.graphemes()
      |> Enum.chunk_every(3, 1, :discard)
      |> Enum.map(&Enum.join/1)
      |> MapSet.new()
    end
  end

  defp jaccard(a, b) do
    union = MapSet.size(MapSet.union(a, b))
    if union == 0, do: 0.0, else: MapSet.size(MapSet.intersection(a, b)) / union
  end

  defp jaro("", _b), do: 0.0
  defp jaro(_a, ""), do: 0.0
  defp jaro(a, b), do: String.jaro_distance(a, b)

  ## Projection --------------------------------------------------------------

  defp scoped(state, project_root) do
    state.cards
    |> Map.values()
    |> Enum.filter(&(project_root == nil or &1.project_root == project_root))
    |> sort_cards()
  end

  defp sort_cards(cards), do: Enum.sort_by(cards, &{&1.updated_at, &1.id}, :desc)

  defp summarize(card) do
    card
    |> Map.delete(:turns)
    |> Map.put(:turns_count, length(card.turns))
  end

  ## Persistence -------------------------------------------------------------

  defp default_path, do: Path.join(Paths.state_dir(), "board.jsonl")

  # The default path is the daemon's production log, and the log carries no
  # writer identity: two Boards over one file each hydrate it, then allocate
  # `next_id` from their own copy. Both then emit `card.opened` for the same
  # id, and because hydrate folds opens with `Map.put/3`, the later one
  # silently replaces the earlier card and every turn attached to it.
  #
  # Only the canonically named Board may take the default. A second instance
  # started without an explicit `path:` - a REPL experiment, a test helper -
  # is asking for its own board and must say where it lives.
  defp default_path!(options) do
    case Keyword.get(options, :name, @name) do
      @name ->
        default_path()

      other ->
        raise ArgumentError,
              "#{inspect(other)} was started without a :path, which would append into the " <>
                "daemon's board at #{default_path()}. Two boards over one log allocate " <>
                "colliding card ids and destroy cards at hydrate. Pass an explicit path: " <>
                "Board.start_link(name: #{inspect(other)}, path: \"/tmp/…/board.jsonl\")."
    end
  end

  defp append(state, event), do: File.write!(state.path, Jason.encode!(event) <> "\n", [:append])

  # A daemon killed mid-append leaves a truncated final line. Every
  # undecodable line is skipped rather than crashing the boot: losing the
  # last event is recoverable, refusing to start is not.
  defp hydrate(path) do
    case File.read(path) do
      {:ok, contents} ->
        contents
        |> String.split("\n", trim: true)
        |> Enum.reduce({%{}, 1}, fn line, acc ->
          case Jason.decode(line) do
            {:ok, event} -> apply_event(acc, event)
            _ -> acc
          end
        end)

      {:error, _reason} ->
        {%{}, 1}
    end
  end

  defp apply_event({cards, next_id}, %{"type" => "card.opened", "card_id" => id} = event) do
    card = %{
      id: id,
      title: event["title"],
      status: event["status"] || "backlog",
      owner_agent: event["owner_agent"],
      project_root: event["project_root"],
      opened_at: event["at"],
      updated_at: event["at"],
      resurrected: 0,
      turns: []
    }

    {Map.put(cards, id, card), max(next_id, numeric_id(id) + 1)}
  end

  defp apply_event({cards, next_id}, %{"type" => type, "card_id" => id} = event) do
    case Map.fetch(cards, id) do
      {:ok, card} -> {Map.put(cards, id, fold(card, type, event)), next_id}
      :error -> {cards, next_id}
    end
  end

  defp apply_event(acc, _event), do: acc

  defp fold(card, "turn.attached", event) do
    turn = %{text: event["text"], agent_id: event["agent_id"], at: event["at"]}
    %{card | turns: card.turns ++ [turn], updated_at: event["at"]}
  end

  defp fold(card, "card.moved", event),
    do: %{card | status: event["to"], updated_at: event["at"]}

  defp fold(card, "card.resurrected", event),
    do: %{card | status: "active", resurrected: card.resurrected + 1, updated_at: event["at"]}

  defp fold(card, "card.assigned", event),
    do: %{card | owner_agent: event["agent_id"], updated_at: event["at"]}

  defp fold(card, "card.released", event),
    do: %{card | owner_agent: nil, updated_at: event["at"]}

  defp fold(card, "card.retitled", event),
    do: %{card | title: event["title"], updated_at: event["at"]}

  defp fold(card, _type, _event), do: card

  defp numeric_id(id) do
    case Integer.parse(id) do
      {value, ""} -> value
      _ -> 0
    end
  end

  ## Helpers -----------------------------------------------------------------

  defp normalize_title(title) when is_binary(title),
    do: title |> String.trim() |> truncate(@max_title_chars)

  defp normalize_title(_title), do: ""

  defp truncate(text, limit) do
    if String.length(text) > limit,
      do: String.slice(text, 0, limit - 1) <> "…",
      else: text
  end

  defp trim_turn(text), do: text |> to_string() |> String.trim() |> truncate(@max_turn_chars)

  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
