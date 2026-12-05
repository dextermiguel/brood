defmodule Brood.Server.UpdateCheck do
  @moduledoc """
  Periodically compares the running release version against the remote
  `latest/VERSION` channel file and broadcasts an `update_available` event to
  connected sessions when a different version is published. Purely advisory:
  it never downloads or stages anything — `/update` remains the explicit path.

  Checks fail silent and closed: an unreachable channel simply schedules the
  next tick. The last-known available version is retained so late-connecting
  terminals can read it from the ready payload via `available/0`.

  In addition to the boot timer, every new terminal session should call
  `request_check/0` so a release published while the daemon was idle is not
  stuck behind the long backstop interval.
  """

  use GenServer

  alias Brood.Server.Update

  @name __MODULE__
  # First check after boot: short enough to catch a fresh install, long enough
  # not to contend with the ready handshake on a cold start.
  @initial_delay_ms :timer.minutes(1)
  # Backstop while a newer version is already advertised (or we are current).
  @interval_ms :timer.hours(6)
  # While no update is known, recheck more often so a mid-day publish is not
  # invisible until the six-hour tick.
  @pending_interval_ms :timer.hours(1)
  # Coalesce bursty session connects (many terminals, reconnect storms).
  @session_debounce_ms :timer.seconds(30)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @name))
  end

  @doc "The newer version last seen on the channel, or nil."
  def available(server \\ @name) do
    GenServer.call(server, :available)
  catch
    :exit, _ -> nil
  end

  @doc "Runs one check immediately; returns the available version or nil."
  def check_now(server \\ @name), do: GenServer.call(server, :check, 30_000)

  @doc """
  Ask for a check soon (session connect). No-ops when the checker is not
  running (dev) or when a check ran inside the debounce window.
  """
  def request_check(server \\ @name) do
    GenServer.cast(server, :request_check)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    state = %{
      opts: opts,
      available: nil,
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      pending_interval_ms: Keyword.get(opts, :pending_interval_ms, @pending_interval_ms),
      session_debounce_ms: Keyword.get(opts, :session_debounce_ms, @session_debounce_ms),
      broadcast: Keyword.get(opts, :broadcast, &Brood.Server.Agents.broadcast/1),
      last_check_at_ms: nil,
      timer: nil
    }

    state =
      schedule_at(state, Keyword.get(opts, :initial_delay_ms, @initial_delay_ms))

    {:ok, state}
  end

  @impl true
  def handle_call(:available, _from, state), do: {:reply, state.available, state}

  def handle_call(:check, _from, state) do
    state = state |> cancel_timer() |> run_check() |> schedule_next()
    {:reply, state.available, state}
  end

  @impl true
  def handle_cast(:request_check, state) do
    if recently_checked?(state) do
      {:noreply, state}
    else
      state = state |> cancel_timer() |> run_check() |> schedule_next()
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:check, state) do
    state = state |> Map.put(:timer, nil) |> run_check() |> schedule_next()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp recently_checked?(%{last_check_at_ms: nil}), do: false

  defp recently_checked?(state) do
    now = System.monotonic_time(:millisecond)
    now - state.last_check_at_ms < state.session_debounce_ms
  end

  defp run_check(state) do
    current = Update.current_version(state.opts)
    now = System.monotonic_time(:millisecond)

    state =
      case Update.remote_version(state.opts) do
        {:ok, ^current} ->
          # Channel matches the running build. Clear any stale notice so ready
          # payloads and live terminals stop advertising it.
          if state.available not in [nil, ""] do
            state.broadcast.(%{event: "update_available", version: ""})
          end

          %{state | available: nil}

        {:ok, version} ->
          if version != state.available do
            state.broadcast.(%{event: "update_available", version: version})
          end

          %{state | available: version}

        {:error, _reason} ->
          state
      end

    %{state | last_check_at_ms: now}
  end

  defp schedule_next(state) do
    ms =
      if state.available in [nil, ""] do
        state.pending_interval_ms
      else
        state.interval_ms
      end

    schedule_at(state, ms)
  end

  defp schedule_at(state, ms) do
    state = cancel_timer(state)
    ref = Process.send_after(self(), :check, ms)
    %{state | timer: ref}
  end

  defp cancel_timer(%{timer: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | timer: nil}
  end

  defp cancel_timer(state), do: %{state | timer: nil}
end
