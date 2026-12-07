defmodule Brood.Server.Curator do
  @moduledoc """
  A per-agent memory curator: it watches its agent's conversation, waits for the
  agent to fall idle, and then lets a cheap model distil durable lessons from
  that activity into the agent's SOUL.md.

  The curator writes nothing itself. It hands the model an ordinary REPL whose
  bindings carry `soul_path`, exactly like the agent's own REPL, so curation is
  plain `File.read!/1` + `File.write!/2` with no bespoke API. The guarantees
  live here instead, as an envelope around the run:

    * the pre-run file is snapshotted, and the post-run file is validated
      (non-empty, within the prompt budget, hand-written text outside the
      curated fence preserved) before it is accepted;
    * a rejected curation is reverted from the snapshot, so a bad rewrite can
      never poison every future system prompt;
    * an accepted curation leaves the previous contents in SOUL.md.bak and
      announces itself as a durable system note (kind "memory"), so the
      terminal can show
      that memory moved and the user can recover the previous file.

  Curation runs only while the agent is idle: the soul is read when a turn
  starts, so rewriting it mid-run would swap the system prompt under a live
  conversation.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Brood.Server.{AgentRepl, Codex, Conversation, ConversationStore, Soul}

  @model "gpt-5.6-luna"
  @effort "low"
  @max_rounds 8

  # Quiet period after the last observed event before curation may start, and
  # the floor between two accepted runs. Both are conservative: memory is a
  # background concern and every run costs a model call.
  @idle_delay :timer.seconds(25)
  @min_interval :timer.minutes(5)

  @window_chars 8_000
  @item_chars 1_200
  @min_window_chars 200
  @max_soul_chars 16_384

  @fence_start "<!-- curated:start -->"
  @fence_end "<!-- curated:end -->"

  @instructions """
  You are an agent's curator: you keep that agent's SOUL.md thin — identity
  and only the smallest agent-specific lessons. Shared procedures, project
  how-tos, and recovered failure modes belong in skills files (the daemon
  maintains those), not in SOUL.md. The prompt gives recent activity and the
  paths to the soul file and transcript. Read with File.read!/1; rewrite with
  File.write!/2 only when identity-level memory truly changed.

  Rules:
  - Your edits live between the marker lines #{@fence_start} and #{@fence_end}.
    If the file has no such block, append one at the end. Everything outside
    that block was written by the agent or its user: reproduce it unchanged.
  - Record only durable, agent-specific identity: who this agent is, how the
    user wants *this* agent to behave, hard-won personal corrections. Do not
    stockpile procedures, conventions, or tooling notes — those are skills.
  - Never record transient task detail, raw tool output, file dumps, secrets,
    or generic advice any competent agent already follows.
  - Curate, do not accumulate: merge into existing lines, delete what is
    obsolete or was disproven, and keep the whole file well under
    #{@max_soul_chars} characters.
  - If this activity taught nothing about identity, write nothing and reply
    with exactly PASS.

  When you do write, reply with one short line naming what you recorded; the
  user sees that line in the terminal.
  """

  def enabled?, do: Application.get_env(:brood_server, :curator, true)

  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name))

  def idle?(server), do: GenServer.call(server, :idle?)

  @impl true
  def init(options) do
    conversation = Keyword.fetch!(options, :conversation)
    :ok = Conversation.subscribe_observer(self(), conversation)

    monitor_target =
      cond do
        is_pid(conversation) -> conversation
        true -> GenServer.whereis(conversation)
      end

    if is_pid(monitor_target), do: Process.monitor(monitor_target)
    agent_id = Keyword.fetch!(options, :agent_id)
    {:ok, repl} = AgentRepl.start_link(agent_id: agent_id)

    {:ok,
     %{
       agent_id: agent_id,
       conversation: conversation,
       repl: repl,
       curate: Keyword.get(options, :curate),
       idle_delay: Keyword.get(options, :idle_delay, @idle_delay),
       min_interval: Keyword.get(options, :min_interval, @min_interval),
       window: "",
       dirty: false,
       last_run: nil,
       timer: nil,
       task: nil,
       snapshot: nil
     }}
  end

  @impl true
  def handle_call(:idle?, _from, state), do: {:reply, is_nil(state.task), state}

  @impl true
  def handle_info({:conversation_event, event}, state) do
    {:noreply, state |> observe(event) |> schedule(event)}
  end

  def handle_info(:curate, state), do: {:noreply, curate(state, :idle)}

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    reply = with {:ok, text} <- result, do: String.trim(text)
    {:noreply, settle(%{state | task: nil}, reply)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %{ref: ref}} = state),
    do: {:noreply, settle(%{state | task: nil}, :error)}

  # The curator exists only for a live conversation; when the agent's process is
  # gone (deleted, retired, reset by the supervisor) it retires with it rather
  # than curating for an agent nobody can talk to.
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_pid(state.repl) and Process.alive?(state.repl), do: Process.exit(state.repl, :kill)
    :ok
  end

  defp observe(state, %{event: "message.created", message: message}),
    do: push(state, "#{message[:role] || "user"}: #{message[:text]}")

  defp observe(state, %{event: "assistant.completed", message: message}),
    do: push(state, "assistant: #{message[:text]}")

  defp observe(state, %{event: "tool.completed", code: code, output: output}),
    do: push(state, "eval: #{clip(code)}\n-> #{clip(output)}")

  defp observe(state, _event), do: state

  defp push(state, text) do
    combined = state.window <> "\n" <> clip(text)
    start = max(String.length(combined) - @window_chars, 0)
    %{state | window: String.slice(combined, start, @window_chars), dirty: true}
  end

  defp clip(text) when is_binary(text) do
    if String.length(text) > @item_chars,
      do: String.slice(text, 0, @item_chars) <> " […]",
      else: text
  end

  defp clip(_), do: ""

  defp schedule(%{dirty: false} = state, _event), do: state

  defp schedule(state, _event) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :curate, state.idle_delay)}
  end

  defp curate(%{task: task} = state, _reason) when not is_nil(task), do: state

  defp curate(state, reason) do
    cond do
      String.length(String.trim(state.window)) < @min_window_chars ->
        state

      not state.dirty ->
        state

      reason == :idle and throttled?(state) ->
        # Too soon after the last run, but the window is still interesting:
        # come back when the floor has passed.
        %{state | timer: Process.send_after(self(), :curate, state.min_interval)}

      running?(state) ->
        %{state | timer: Process.send_after(self(), :curate, state.idle_delay)}

      true ->
        start_run(state)
    end
  end

  defp throttled?(%{last_run: nil}), do: false

  defp throttled?(state),
    do: System.monotonic_time(:millisecond) - state.last_run < state.min_interval

  defp running?(state) do
    Conversation.snapshot(state.conversation).status == "running"
  catch
    :exit, _ -> true
  end

  defp start_run(state) do
    prompt = prompt(state)
    run = state.curate
    repl = state.repl
    agent_id = state.agent_id

    task =
      Task.Supervisor.async_nolink(Brood.Server.TaskSupervisor, fn ->
        run_curation(run, prompt, repl, agent_id)
      end)

    %{
      state
      | task: task,
        dirty: false,
        timer: nil,
        last_run: System.monotonic_time(:millisecond),
        snapshot: Soul.read(state.agent_id)
    }
  end

  defp prompt(state) do
    """
    ## The agent's memory file
    soul_path: #{Soul.path(state.agent_id)}

    ## The agent's transcript (read it only if the activity below is not enough)
    #{ConversationStore.path(state.agent_id)}

    ## The agent's recent activity
    #{state.window}
    """
  end

  defp run_curation(run, prompt, _repl, _agent_id) when is_function(run, 1), do: run.(prompt)

  defp run_curation(nil, prompt, repl, agent_id) do
    case Codex.complete(
           [%{role: "user", text: prompt}],
           repl,
           fn _delta -> :ok end,
           fn _event -> :ok end,
           fn -> [] end,
           agent_id: agent_id,
           model: @model,
           effort: @effort,
           instructions: @instructions,
           max_rounds: @max_rounds,
           ephemeral: true
         ) do
      {:ok, %{text: text}} -> {:ok, text}
      error -> error
    end
  end

  # The envelope: whatever the model did to the file on disk is judged here.
  defp settle(state, reply) do
    before = state.snapshot || ""
    current = Soul.read(state.agent_id)
    state = %{state | snapshot: nil}

    cond do
      normalize(current) == normalize(before) ->
        state

      match?({:error, _}, validate(before, current)) ->
        {:error, reason} = validate(before, current)

        Logger.warning(
          "curator rejected a SOUL.md rewrite for #{state.agent_id}: #{inspect(reason)}"
        )

        :ok = Soul.write(state.agent_id, before)
        state

      true ->
        accept(state, before, current, reply)
    end
  end

  defp accept(state, before, current, reply) do
    :ok = File.write(Soul.path(state.agent_id) <> ".bak", before)
    {added, removed} = line_diff(before, current)

    # A durable system row, not a live-only event: the note must survive a
    # terminal restart or agent switch like every other system message. The
    # "memory" kind lets the terminal keep the ✎ glyph on replay.
    Conversation.system_note(
      %{
        kind: "memory",
        text: "memory updated · +#{added} −#{removed} · #{summary(reply)}"
      },
      state.conversation
    )

    state
  end

  defp summary({:ok, text}), do: summary(text)

  defp summary(text) when is_binary(text) do
    case text |> String.split("\n", trim: true) |> List.first() do
      nil -> "curated SOUL.md"
      line -> line |> String.replace(~r/^[-*#>\s]+/, "") |> String.slice(0, 120)
    end
  end

  defp summary(_), do: "curated SOUL.md"

  defp validate(before, current) do
    cond do
      String.trim(current) == "" -> {:error, :empty}
      byte_size(current) > @max_soul_chars -> {:error, :too_long}
      not fenced?(current) -> {:error, :unfenced}
      normalize(outside(current)) != normalize(outside(before)) -> {:error, :handwritten_changed}
      true -> :ok
    end
  end

  defp fenced?(text),
    do: String.contains?(text, @fence_start) and String.contains?(text, @fence_end)

  # Everything the curator is not allowed to touch: the file with its curated
  # block (if any) removed.
  defp outside(text) do
    if fenced?(text) do
      [head, rest] = String.split(text, @fence_start, parts: 2)
      [_curated, tail] = String.split(rest, @fence_end, parts: 2)
      head <> tail
    else
      text
    end
  end

  # Comparison ignores blank lines and trailing whitespace: a reflowed file is
  # not a rewritten one, and holding the model to byte equality would reject
  # otherwise good curations.
  defp normalize(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp line_diff(before, current) do
    old = counts(before)
    new = counts(current)

    added =
      Enum.reduce(new, 0, fn {line, count}, total ->
        total + max(count - Map.get(old, line, 0), 0)
      end)

    removed =
      Enum.reduce(old, 0, fn {line, count}, total ->
        total + max(count - Map.get(new, line, 0), 0)
      end)

    {added, removed}
  end

  # Fence markers are structure, not memory: counting them would report two
  # extra added lines the first time an agent's soul is ever curated.
  defp counts(text) do
    text
    |> normalize()
    |> String.split("\n")
    |> Enum.reject(&(&1 == "" or &1 == @fence_start or &1 == @fence_end))
    |> Enum.frequencies()
  end
end
