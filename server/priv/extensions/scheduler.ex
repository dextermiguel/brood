defmodule Scheduler do
  @moduledoc """
  Persisted timers, recurring check-ins, and zero-token shell condition monitors.

  Schedules are persisted atomically to `$BROOD_STATE_DIR/schedules.json` so
  they survive daemon restarts. Wake-ups are delivered to the owning agent via
  `Brood.Server.Agents.notify_background/2` without tripping peer-hop limits.
  """

  use Brood.Extension
  use GenServer

  require Logger

  alias Brood.Server.{AgentMetadata, Agents, Paths}

  @name __MODULE__
  @default_min_interval_ms 10_000
  @default_watch_interval_ms 60_000
  @default_cmd_timeout_ms 30_000
  @default_max_errors 3
  @max_output_chars 2_000

  @impl Brood.Extension
  def info do
    %{
      name: "scheduler",
      description:
        "Persisted timers, recurring check-ins, and zero-token shell condition monitors",
      exports: [
        "Scheduler.in/3",
        "Scheduler.every/4",
        "Scheduler.watch/3",
        "Scheduler.list/0",
        "Scheduler.cancel/1"
      ]
    }
  end

  # --- Public REPL API ---

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Schedules a one-shot wake-up for the calling agent after `delay_ms` milliseconds.
  Fires once and removes itself from disk.
  """
  for fn_name <- [:in] do
    def unquote(fn_name)(name, delay_ms, message, opts \\ [])
        when is_binary(name) and is_integer(delay_ms) and is_binary(message) and is_list(opts) do
      server = Keyword.get(opts, :server, @name)

      with {:ok, agent_id} <- resolve_agent_id(opts) do
        GenServer.call(
          server,
          {:register,
           %{
             kind: :in,
             name: name,
             agent_id: agent_id,
             delay_ms: delay_ms,
             interval_ms: delay_ms,
             message: message,
             max_runs: 1
           }}
        )
      end
    end
  end

  @doc """
  Schedules a recurring check-in every `interval_ms` milliseconds.
  Supports `max_runs: n` (default `nil` for unbounded).
  """
  def every(name, interval_ms, message, opts \\ [])
      when is_binary(name) and is_integer(interval_ms) and is_binary(message) and is_list(opts) do
    server = Keyword.get(opts, :server, @name)
    max_runs = Keyword.get(opts, :max_runs)

    with {:ok, agent_id} <- resolve_agent_id(opts),
         :ok <- validate_max_runs(max_runs) do
      GenServer.call(
        server,
        {:register,
         %{
           kind: :every,
           name: name,
           agent_id: agent_id,
           delay_ms: interval_ms,
           interval_ms: interval_ms,
           message: message,
           max_runs: max_runs
         }}
      )
    end
  end

  @doc """
  Schedules a zero-token shell condition monitor. Runs `command` in a background
  Task every `interval:` ms (default 60_000) and wakes the owning agent when the
  `on:` trigger condition fires (`:change`, `:exit_zero`, `:exit_nonzero`, or
  `{:match, regex_string}`), or when a liveness/error guard trips.

  ## Liveness & error options

    * `:stale_after` — positive integer ms (default `nil`). Wakes the owning agent
      if the probe's output and exit status remain unchanged for at least this long
      without triggering (resets the stall timer after alerting).
    * `:timeout` — positive integer ms (default `nil`). Hard wall-clock deadline
      from registration; wakes the agent and removes the watch if exceeded.
    * `:max_errors` — positive integer or `nil` (default `3`). Wakes the agent
      when the probe command times out or crashes this many times in a row instead
      of silently rescheduling forever.
  """
  def watch(name, command, opts \\ [])
      when is_binary(name) and is_binary(command) and is_list(opts) do
    server = Keyword.get(opts, :server, @name)
    interval_ms = Keyword.get(opts, :interval, @default_watch_interval_ms)
    on = Keyword.get(opts, :on, :change)
    default_once = on != :change
    once? = Keyword.get(opts, :once, default_once)
    message = Keyword.get(opts, :message)
    stale_after_ms = Keyword.get(opts, :stale_after)
    timeout_ms = Keyword.get(opts, :timeout)
    max_errors = Keyword.get(opts, :max_errors, @default_max_errors)

    with {:ok, agent_id} <- resolve_agent_id(opts),
         {:ok, normalized_on} <- validate_on(on),
         :ok <- validate_optional_pos_int(stale_after_ms, :invalid_stale_after),
         :ok <- validate_optional_pos_int(timeout_ms, :invalid_timeout),
         :ok <- validate_optional_pos_int(max_errors, :invalid_max_errors) do
      cd = Keyword.get_lazy(opts, :cd, fn -> Paths.agent_project_root(agent_id) end)

      GenServer.call(
        server,
        {:register,
         %{
           kind: :watch,
           name: name,
           agent_id: agent_id,
           delay_ms: interval_ms,
           interval_ms: interval_ms,
           command: command,
           on: normalized_on,
           once: once? == true,
           message: message,
           cd: cd,
           stale_after_ms: stale_after_ms,
           timeout_ms: timeout_ms,
           max_errors: max_errors
         }}
      )
    end
  end

  @doc "Lists active schedules/watches for the calling agent, a given `agent_id`, or `:all`."
  def list(arg \\ [])

  def list(:all), do: list(:all, [])

  def list(agent_id) when is_binary(agent_id), do: list(agent_id, [])

  def list(opts) when is_list(opts) do
    server = Keyword.get(opts, :server, @name)
    scope = Keyword.get_lazy(opts, :agent_id, fn -> Brood.whoami() || :all end)
    GenServer.call(server, {:list, scope})
  end

  def list(scope, opts) when (is_binary(scope) or scope == :all) and is_list(opts) do
    server = Keyword.get(opts, :server, @name)
    GenServer.call(server, {:list, scope})
  end

  @doc "Cancels a schedule by name or id and removes it from disk."
  def cancel(name_or_id, opts \\ []) when is_binary(name_or_id) and is_list(opts) do
    server = Keyword.get(opts, :server, @name)
    agent_id = Keyword.get_lazy(opts, :agent_id, &Brood.whoami/0)
    GenServer.call(server, {:cancel, name_or_id, agent_id})
  end

  # --- GenServer Callbacks ---

  @impl GenServer
  def init(opts) do
    store_path = Keyword.get_lazy(opts, :store_path, &default_store_path/0)
    min_interval_ms = Keyword.get(opts, :min_interval_ms, @default_min_interval_ms)
    cmd_timeout_ms = Keyword.get(opts, :cmd_timeout_ms, @default_cmd_timeout_ms)
    custom_wake = Keyword.get(opts, :wake_fn)
    wake_fn = custom_wake || (&default_wake/2)

    agent_exists_fn =
      Keyword.get_lazy(opts, :agent_exists_fn, fn ->
        if custom_wake, do: fn _ -> true end, else: &default_agent_exists?/1
      end)

    cmd_fn = Keyword.get(opts, :cmd_fn, &default_cmd/2)

    state = %{
      store_path: store_path,
      min_interval_ms: min_interval_ms,
      cmd_timeout_ms: cmd_timeout_ms,
      wake_fn: wake_fn,
      agent_exists_fn: agent_exists_fn,
      cmd_fn: cmd_fn,
      schedules: %{},
      timers: %{}
    }

    state = load_and_reschedule(state)
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:register, params}, _from, state) do
    if params.interval_ms < state.min_interval_ms do
      {:reply, {:error, :interval_too_short}, state}
    else
      now = System.system_time(:millisecond)

      state = cancel_by_key(state, params.agent_id, params.name)

      id = generate_id()
      token = make_ref()
      fire_at_ms = now + params.delay_ms

      schedule = %{
        id: id,
        name: params.name,
        agent_id: params.agent_id,
        kind: params.kind,
        interval_ms: params.interval_ms,
        message: Map.get(params, :message),
        max_runs: Map.get(params, :max_runs),
        runs: 0,
        command: Map.get(params, :command),
        on: Map.get(params, :on),
        once: Map.get(params, :once, false),
        cd: Map.get(params, :cd),
        stale_after_ms: Map.get(params, :stale_after_ms),
        timeout_ms: Map.get(params, :timeout_ms),
        max_errors: Map.get(params, :max_errors),
        consecutive_errors: 0,
        last_change_at_ms: now,
        baseline: nil,
        in_flight: false,
        token: token,
        created_at_ms: now,
        fire_at_ms: fire_at_ms
      }

      timer_ref = Process.send_after(self(), {:fire, id, token}, max(0, params.delay_ms))

      state =
        state
        |> put_in([:schedules, id], schedule)
        |> put_in([:timers, id], timer_ref)
        |> persist_state()
        |> notify_changed()

      {:reply, {:ok, public_view(schedule)}, state}
    end
  end

  def handle_call({:list, scope}, _from, state) do
    {:reply, serialized_list(state.schedules, scope), state}
  end

  def handle_call({:cancel, name_or_id, agent_id}, _from, state) do
    case find_schedule(state.schedules, name_or_id, agent_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      schedule ->
        state =
          state
          |> remove_schedule(schedule.id)
          |> persist_state()
          |> notify_changed()

        {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_info({:fire, id, token}, state) do
    case Map.get(state.schedules, id) do
      %{token: ^token} = schedule ->
        state = update_in(state, [:timers], &Map.delete(&1, id))
        handle_fire(schedule, state)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:watch_result, id, token, result}, state) do
    case Map.get(state.schedules, id) do
      %{token: ^token} = schedule ->
        handle_watch_result(schedule, result, state)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.timers, fn {_id, ref} -> Process.cancel_timer(ref) end)
    :ok
  end

  # --- Firing & Watch Evaluation ---

  defp handle_fire(%{kind: :in} = schedule, state) do
    if agent_alive?(state, schedule.agent_id) do
      deliver_wake(state, schedule, schedule.message || "timer fired")
    end

    state =
      state
      |> remove_schedule(schedule.id)
      |> persist_state()
      |> notify_changed()

    {:noreply, state}
  end

  defp handle_fire(%{kind: :every} = schedule, state) do
    if not agent_alive?(state, schedule.agent_id) do
      state =
        state
        |> remove_schedule(schedule.id)
        |> persist_state()
        |> notify_changed()

      {:noreply, state}
    else
      deliver_wake(state, schedule, schedule.message || "recurring check-in")
      new_runs = schedule.runs + 1

      if is_integer(schedule.max_runs) and new_runs >= schedule.max_runs do
        state =
          state
          |> remove_schedule(schedule.id)
          |> persist_state()
          |> notify_changed()

        {:noreply, state}
      else
        state = reschedule_next(state, %{schedule | runs: new_runs})
        {:noreply, state}
      end
    end
  end

  defp handle_fire(%{kind: :watch, in_flight: true} = schedule, state) do
    state = reschedule_next(state, schedule)
    {:noreply, state}
  end

  defp handle_fire(%{kind: :watch} = schedule, state) do
    if not agent_alive?(state, schedule.agent_id) do
      state =
        state
        |> remove_schedule(schedule.id)
        |> persist_state()
        |> notify_changed()

      {:noreply, state}
    else
      scheduler_pid = self()
      cmd_fn = state.cmd_fn
      timeout_ms = state.cmd_timeout_ms
      id = schedule.id
      token = schedule.token
      command = schedule.command
      cd = schedule.cd

      Task.start(fn ->
        result = run_command_with_timeout(cmd_fn, command, cd, timeout_ms)
        send(scheduler_pid, {:watch_result, id, token, result})
      end)

      state = put_in(state, [:schedules, id, :in_flight], true)
      {:noreply, state}
    end
  end

  defp handle_watch_result(schedule, {:ok, status, output}, state) do
    now = System.system_time(:millisecond)
    schedule = schedule |> Map.put(:in_flight, false) |> Map.put(:consecutive_errors, 0)
    trimmed = truncate_output(output)
    current = %{exit_code: status, output: trimmed}

    case evaluate_watch(schedule, current) do
      {:baseline, updated_baseline} ->
        updated = schedule |> Map.put(:baseline, updated_baseline) |> Map.put(:last_change_at_ms, now)
        check_watch_guards(updated, status, trimmed, now, state)

      {:triggered, reason_text, updated_baseline} ->
        if agent_alive?(state, schedule.agent_id) do
          body = format_watch_wake(schedule, reason_text, status, trimmed)
          deliver_wake(state, schedule, body)
        end

        if schedule.once do
          state =
            state
            |> remove_schedule(schedule.id)
            |> persist_state()
            |> notify_changed()

          {:noreply, state}
        else
          updated =
            schedule
            |> Map.put(:baseline, updated_baseline)
            |> Map.put(:last_change_at_ms, now)
            |> Map.put(:runs, schedule.runs + 1)

          state = reschedule_next(state, updated)
          {:noreply, state}
        end

      :no_trigger ->
        # Track output/status changes even on non-:change triggers so stale_after
        # can distinguish a progressing job from a wedged one.
        {updated_baseline, last_change_at_ms} =
          if schedule.baseline == nil or schedule.baseline != current do
            {current, now}
          else
            {schedule.baseline, Map.get(schedule, :last_change_at_ms) || schedule.created_at_ms}
          end

        updated =
          schedule
          |> Map.put(:baseline, updated_baseline)
          |> Map.put(:last_change_at_ms, last_change_at_ms)

        check_watch_guards(updated, status, trimmed, now, state)
    end
  end

  defp handle_watch_result(schedule, {:error, reason}, state) do
    now = System.system_time(:millisecond)
    errors = (Map.get(schedule, :consecutive_errors) || 0) + 1
    schedule = schedule |> Map.put(:in_flight, false) |> Map.put(:consecutive_errors, errors)

    cond do
      not agent_alive?(state, schedule.agent_id) ->
        state =
          state
          |> remove_schedule(schedule.id)
          |> persist_state()
          |> notify_changed()

        {:noreply, state}

      watch_timed_out?(schedule, now) ->
        elapsed = now - schedule.created_at_ms

        body =
          format_watch_alert(
            schedule,
            "timed out after #{format_duration(elapsed)} (last probe error: #{inspect(reason)})"
          )

        deliver_wake(state, schedule, body)

        state =
          state
          |> remove_schedule(schedule.id)
          |> persist_state()
          |> notify_changed()

        {:noreply, state}

      is_integer(Map.get(schedule, :max_errors)) and errors >= Map.get(schedule, :max_errors) ->
        body =
          format_watch_alert(
            schedule,
            "probe failed #{errors} consecutive times (last error: #{inspect(reason)})"
          )

        deliver_wake(state, schedule, body)

        updated =
          schedule
          |> Map.put(:consecutive_errors, 0)
          |> Map.put(:runs, schedule.runs + 1)

        state = reschedule_next(state, updated)
        {:noreply, state}

      true ->
        state = reschedule_next(state, schedule)
        {:noreply, state}
    end
  end

  defp check_watch_guards(schedule, status, trimmed, now, state) do
    cond do
      watch_timed_out?(schedule, now) ->
        elapsed = now - schedule.created_at_ms

        if agent_alive?(state, schedule.agent_id) do
          body =
            format_watch_wake(
              schedule,
              "timed out after #{format_duration(elapsed)}",
              status,
              trimmed
            )

          deliver_wake(state, schedule, body)
        end

        state =
          state
          |> remove_schedule(schedule.id)
          |> persist_state()
          |> notify_changed()

        {:noreply, state}

      watch_stalled?(schedule, now) ->
        elapsed = now - (Map.get(schedule, :last_change_at_ms) || schedule.created_at_ms)

        if agent_alive?(state, schedule.agent_id) do
          body =
            format_watch_wake(
              schedule,
              "stalled (no change for #{format_duration(elapsed)})",
              status,
              trimmed
            )

          deliver_wake(state, schedule, body)
        end

        updated = schedule |> Map.put(:last_change_at_ms, now) |> Map.put(:runs, schedule.runs + 1)
        state = reschedule_next(state, updated)
        {:noreply, state}

      true ->
        state = reschedule_next(state, schedule)
        {:noreply, state}
    end
  end

  defp watch_timed_out?(%{timeout_ms: timeout_ms, created_at_ms: created}, now)
       when is_integer(timeout_ms) and timeout_ms > 0 do
    now - created >= timeout_ms
  end

  defp watch_timed_out?(_, _), do: false

  defp watch_stalled?(%{stale_after_ms: stale_ms} = schedule, now)
       when is_integer(stale_ms) and stale_ms > 0 do
    last_change = schedule.last_change_at_ms || schedule.created_at_ms
    now - last_change >= stale_ms
  end

  defp watch_stalled?(_, _), do: false

  defp format_watch_alert(schedule, reason_text) do
    prefix =
      case schedule.message do
        msg when is_binary(msg) and msg != "" -> "#{msg} — "
        _ -> ""
      end

    "#{prefix}watch #{schedule.name} #{reason_text}"
  end

  defp format_duration(ms) when is_integer(ms) and ms >= 3_600_000 do
    hours = div(ms, 3_600_000)
    mins = div(rem(ms, 3_600_000), 60_000)
    if mins > 0, do: "#{hours}h#{mins}m", else: "#{hours}h"
  end

  defp format_duration(ms) when is_integer(ms) and ms >= 60_000 do
    mins = div(ms, 60_000)
    secs = div(rem(ms, 60_000), 1_000)
    if secs > 0, do: "#{mins}m#{secs}s", else: "#{mins}m"
  end

  defp format_duration(ms) when is_integer(ms) and ms >= 1_000 do
    "#{div(ms, 1_000)}s"
  end

  defp format_duration(ms), do: "#{max(ms, 0)}ms"

  defp evaluate_watch(%{on: :change, baseline: nil}, current) do
    {:baseline, current}
  end

  defp evaluate_watch(%{on: :change, baseline: prev}, current) do
    if current != prev do
      {:triggered, "output or exit status changed", current}
    else
      :no_trigger
    end
  end

  defp evaluate_watch(%{on: :exit_zero}, %{exit_code: 0} = current) do
    {:triggered, "exited with status 0", current}
  end

  defp evaluate_watch(%{on: :exit_zero}, _current), do: :no_trigger

  defp evaluate_watch(%{on: :exit_nonzero}, %{exit_code: code} = current) when code != 0 do
    {:triggered, "exited with non-zero status #{code}", current}
  end

  defp evaluate_watch(%{on: :exit_nonzero}, _current), do: :no_trigger

  defp evaluate_watch(%{on: {:match, pattern}}, %{output: output} = current) do
    case Regex.compile(pattern) do
      {:ok, regex} ->
        if Regex.match?(regex, output) do
          {:triggered, "output matched /#{pattern}/", current}
        else
          :no_trigger
        end

      {:error, _} ->
        :no_trigger
    end
  end

  defp format_watch_wake(schedule, reason_text, status, output) do
    prefix =
      case schedule.message do
        msg when is_binary(msg) and msg != "" -> "#{msg} — "
        _ -> ""
      end

    snippet =
      if output == "" do
        "(no output)"
      else
        output
      end

    "#{prefix}watch #{schedule.name} triggered (#{reason_text}, exit #{status}):\n#{snippet}"
  end

  defp reschedule_next(state, schedule) do
    now = System.system_time(:millisecond)
    token = make_ref()
    fire_at_ms = now + schedule.interval_ms
    updated = %{schedule | token: token, fire_at_ms: fire_at_ms}

    timer_ref =
      Process.send_after(self(), {:fire, schedule.id, token}, max(0, schedule.interval_ms))

    state
    |> put_in([:schedules, schedule.id], updated)
    |> put_in([:timers, schedule.id], timer_ref)
    |> persist_state()
  end

  # --- Command & Wake Helpers ---

  defp run_command_with_timeout(cmd_fn, command, cd, timeout_ms) do
    task =
      Task.async(fn ->
        try do
          case cmd_fn.(command, cd) do
            {output, status} when is_binary(output) and is_integer(status) ->
              {:ok, status, output}

            other ->
              {:error, {:unexpected_cmd_result, other}}
          end
        rescue
          e -> {:error, Exception.message(e)}
        catch
          kind, reason -> {:error, {kind, reason}}
        end
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
    end
  end

  defp default_cmd(command, cd) do
    opts =
      [stderr_to_stdout: true] ++
        if(is_binary(cd) and cd != "" and File.dir?(cd), do: [cd: cd], else: [])

    System.cmd("sh", ["-c", command], opts)
  end

  defp deliver_wake(state, schedule, body) do
    notice = "[scheduler: #{schedule.name}] #{body}"

    try do
      state.wake_fn.(schedule.agent_id, notice)
    rescue
      e ->
        Logger.warning(
          "scheduler wake_fn raised for #{schedule.agent_id}: #{Exception.message(e)}"
        )
    catch
      kind, reason ->
        Logger.warning(
          "scheduler wake_fn failed for #{schedule.agent_id}: #{inspect({kind, reason})}"
        )
    end
  end

  defp default_wake(agent_id, notice) do
    Agents.notify_background(agent_id, notice)
  end

  defp agent_alive?(state, agent_id) do
    try do
      state.agent_exists_fn.(agent_id) == true
    rescue
      _ -> false
    catch
      _, _ -> false
    end
  end

  defp default_agent_exists?(agent_id) when is_binary(agent_id) do
    if File.regular?(AgentMetadata.path(agent_id)) do
      meta = AgentMetadata.load(agent_id)
      meta[:archived] != true and meta[:deleted] != true
    else
      false
    end
  end

  defp default_agent_exists?(_), do: false

  # --- Persistence ---

  defp default_store_path do
    Path.join(Paths.state_dir(), "schedules.json")
  end

  defp load_and_reschedule(state) do
    case File.read(state.store_path) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, list} when is_list(list) ->
            now = System.system_time(:millisecond)

            Enum.reduce(list, state, fn raw, acc ->
              case decode_schedule(raw) do
                {:ok, schedule} ->
                  remaining = max(0, schedule.fire_at_ms - now)
                  token = make_ref()
                  schedule = %{schedule | token: token, in_flight: false}
                  timer_ref = Process.send_after(self(), {:fire, schedule.id, token}, remaining)

                  acc
                  |> put_in([:schedules, schedule.id], schedule)
                  |> put_in([:timers, schedule.id], timer_ref)

                :error ->
                  acc
              end
            end)

          _ ->
            Logger.warning("scheduler ignoring malformed schedules file at #{state.store_path}")
            state
        end

      {:error, :enoent} ->
        state

      {:error, reason} ->
        Logger.warning("scheduler could not read #{state.store_path}: #{inspect(reason)}")
        state
    end
  end

  defp persist_state(state) do
    dir = Path.dirname(state.store_path)
    File.mkdir_p!(dir)

    encoded =
      state.schedules
      |> Map.values()
      |> Enum.sort_by(&{&1.created_at_ms, &1.id})
      |> Enum.map(&encode_schedule/1)
      |> Jason.encode!(pretty: true)

    tmp_path = "#{state.store_path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp_path, encoded)
    File.rename!(tmp_path, state.store_path)
    state
  rescue
    e ->
      Logger.warning("scheduler failed to persist #{state.store_path}: #{Exception.message(e)}")
      state
  end

  defp encode_schedule(s) do
    %{
      "id" => s.id,
      "name" => s.name,
      "agent_id" => s.agent_id,
      "kind" => Atom.to_string(s.kind),
      "interval_ms" => s.interval_ms,
      "message" => s.message,
      "max_runs" => s.max_runs,
      "runs" => s.runs,
      "command" => s.command,
      "on" => encode_on(s.on),
      "once" => s.once,
      "cd" => s.cd,
      "stale_after_ms" => Map.get(s, :stale_after_ms),
      "timeout_ms" => Map.get(s, :timeout_ms),
      "max_errors" => Map.get(s, :max_errors),
      "consecutive_errors" => Map.get(s, :consecutive_errors, 0),
      "last_change_at_ms" => Map.get(s, :last_change_at_ms, s.created_at_ms),
      "baseline" => encode_baseline(s.baseline),
      "created_at_ms" => s.created_at_ms,
      "fire_at_ms" => s.fire_at_ms
    }
  end

  defp decode_schedule(
         %{
           "id" => id,
           "name" => name,
           "agent_id" => agent_id,
           "kind" => kind_str,
           "interval_ms" => interval_ms,
           "fire_at_ms" => fire_at_ms
         } = raw
       )
       when is_binary(id) and is_binary(name) and is_binary(agent_id) and
              is_integer(interval_ms) and is_integer(fire_at_ms) do
    with {:ok, kind} <- decode_kind(kind_str),
         {:ok, on} <- decode_on(raw["on"]) do
      {:ok,
       %{
         id: id,
         name: name,
         agent_id: agent_id,
         kind: kind,
         interval_ms: interval_ms,
         message: raw["message"],
         max_runs: raw["max_runs"],
         runs: raw["runs"] || 0,
         command: raw["command"],
         on: on,
         once: raw["once"] == true,
         cd: raw["cd"],
         baseline: decode_baseline(raw["baseline"]),
         in_flight: false,
         token: nil,
         created_at_ms: raw["created_at_ms"] || fire_at_ms,
         fire_at_ms: fire_at_ms
       }}
    end
  end

  defp decode_schedule(_), do: :error

  defp decode_kind("in"), do: {:ok, :in}
  defp decode_kind("every"), do: {:ok, :every}
  defp decode_kind("watch"), do: {:ok, :watch}
  defp decode_kind(_), do: :error

  defp encode_on(nil), do: nil
  defp encode_on(:change), do: "change"
  defp encode_on(:exit_zero), do: "exit_zero"
  defp encode_on(:exit_nonzero), do: "exit_nonzero"
  defp encode_on({:match, pattern}), do: %{"type" => "match", "pattern" => pattern}

  defp decode_on(nil), do: {:ok, nil}
  defp decode_on("change"), do: {:ok, :change}
  defp decode_on("exit_zero"), do: {:ok, :exit_zero}
  defp decode_on("exit_nonzero"), do: {:ok, :exit_nonzero}

  defp decode_on(%{"type" => "match", "pattern" => pattern}) when is_binary(pattern),
    do: {:ok, {:match, pattern}}

  defp decode_on(_), do: :error

  defp encode_baseline(nil), do: nil

  defp encode_baseline(%{exit_code: code, output: out}),
    do: %{"exit_code" => code, "output" => out}

  defp decode_baseline(%{"exit_code" => code, "output" => out})
       when is_integer(code) and is_binary(out),
       do: %{exit_code: code, output: out}

  defp decode_baseline(_), do: nil

  # --- Validation & Lookup ---

  defp resolve_agent_id(opts) do
    case Keyword.get(opts, :agent_id) || Brood.whoami() do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, :no_agent_id}
    end
  end

  defp validate_max_runs(nil), do: :ok
  defp validate_max_runs(n) when is_integer(n) and n > 0, do: :ok
  defp validate_max_runs(_), do: {:error, :invalid_max_runs}

  defp validate_optional_pos_int(nil, _err), do: :ok
  defp validate_optional_pos_int(n, _err) when is_integer(n) and n > 0, do: :ok
  defp validate_optional_pos_int(_, err), do: {:error, err}


  defp validate_on(on) when on in [:change, :exit_zero, :exit_nonzero], do: {:ok, on}

  defp validate_on({:match, %Regex{source: source}}), do: {:ok, {:match, source}}

  defp validate_on({:match, pattern}) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, _} -> {:ok, {:match, pattern}}
      {:error, reason} -> {:error, {:invalid_regex, reason}}
    end
  end

  defp validate_on(_), do: {:error, :invalid_watch_condition}

  defp cancel_by_key(state, agent_id, name) do
    case Enum.find(state.schedules, fn {_id, s} -> s.agent_id == agent_id and s.name == name end) do
      {id, _s} -> remove_schedule(state, id)
      nil -> state
    end
  end

  defp find_schedule(schedules, name_or_id, agent_id) do
    Map.get(schedules, name_or_id) ||
      Enum.find(Map.values(schedules), fn s ->
        s.name == name_or_id and (is_nil(agent_id) or s.agent_id == agent_id)
      end)
  end

  defp remove_schedule(state, id) do
    case Map.get(state.timers, id) do
      nil -> :ok
      ref -> Process.cancel_timer(ref)
    end

    %{
      state
      | schedules: Map.delete(state.schedules, id),
        timers: Map.delete(state.timers, id)
    }
  end

  defp notify_changed(state) do
    if Process.whereis(Brood.Server.Agents) do
      Brood.Server.Agents.broadcast_event(%{
        event: "schedules.changed",
        schedules: Enum.map(serialized_list(state.schedules, :all), &json_safe_view/1)
      })
    end

    state
  end

  defp json_safe_view(view) do
    view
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

  defp serialized_list(schedules, scope) do
    schedules
    |> Map.values()
    |> Enum.filter(fn s -> scope == :all or s.agent_id == scope end)
    |> Enum.sort_by(&{&1.created_at_ms, &1.name})
    |> Enum.map(&public_view/1)
  end

  defp public_view(s) do
    %{
      id: s.id,
      name: s.name,
      agent_id: s.agent_id,
      kind: s.kind,
      interval_ms: s.interval_ms,
      message: s.message,
      max_runs: s.max_runs,
      runs: s.runs,
      command: s.command,
      on: s.on,
      once: s.once,
      cd: s.cd,
      stale_after_ms: Map.get(s, :stale_after_ms),
      timeout_ms: Map.get(s, :timeout_ms),
      max_errors: Map.get(s, :max_errors),
      consecutive_errors: Map.get(s, :consecutive_errors, 0),
      last_change_at_ms: Map.get(s, :last_change_at_ms, s.created_at_ms),
      created_at_ms: s.created_at_ms,
      fire_at_ms: s.fire_at_ms
    }
  end

  defp truncate_output(output) do
    trimmed = String.trim(output)

    if String.length(trimmed) > @max_output_chars do
      String.slice(trimmed, 0, @max_output_chars) <> "\n...[truncated]"
    else
      trimmed
    end
  end

  defp generate_id do
    "sched-" <> Integer.to_string(System.unique_integer([:positive, :monotonic]))
  end
end
