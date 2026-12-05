defmodule Brood.Server.Channels do
  @moduledoc "Runtime manager for optional external channel adapters."

  use GenServer

  @env Application.compile_env(:brood_server, :environment, :prod)

  # Test builds must never boot real adapters: mix test frequently inherits the
  # developer's BROOD_STATE_DIR (agent REPLs export it), and booting adapters
  # from that live config makes every test run poll a production Telegram
  # token - announcing crash recoveries and 409-conflict delivery errors in the
  # user's real chat. Channel tests inject their adapters explicitly.
  @default_adapters if @env == :test,
                      do: %{},
                      else: %{"telegram" => Brood.Server.Channels.Telegram}
  @retry_ms 250

  def start_link(options \\ []) do
    case Keyword.get(options, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, options)
      name -> GenServer.start_link(__MODULE__, options, name: name)
    end
  end

  def list, do: list(default_server())
  def list(server), do: GenServer.call(server, :list)

  def status(channel), do: status(channel, default_server())
  def status(channel, server), do: GenServer.call(server, {:status, channel})

  def configure(channel, config), do: configure(channel, config, default_server())

  def configure(channel, config, server) when is_map(config),
    do: GenServer.call(server, {:configure, channel, config})

  def disable(channel), do: disable(channel, default_server())
  def disable(channel, server), do: GenServer.call(server, {:disable, channel})

  def reconcile, do: reconcile(default_server())
  def reconcile(server), do: GenServer.call(server, :reconcile)

  @impl true
  def init(options) do
    state = %{
      adapters: Keyword.get(options, :adapters, @default_adapters),
      supervisor: Keyword.get(options, :supervisor, Brood.Server.Channels.DynamicSupervisor),
      runtime: %{},
      migration_errors: %{},
      retry_ms: Keyword.get(options, :retry_ms, @retry_ms)
    }

    state = state |> migrate_all() |> reconcile_all()
    {:ok, state}
  end

  @impl true
  def handle_call(:list, _from, state) do
    {:reply, summaries(state), state}
  end

  def handle_call({:status, channel}, _from, state) do
    {:reply, summary(channel, state), state}
  end

  def handle_call({:configure, channel, config}, _from, state) do
    with {:ok, adapter} <- adapter(state, channel),
         :ok <- adapter.configure(config) do
      state = %{state | migration_errors: Map.delete(state.migration_errors, channel)}
      state = reconcile_one(channel, state, true)
      {:reply, summary(channel, state), state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:disable, channel}, _from, state) do
    with {:ok, adapter} <- adapter(state, channel),
         :ok <- adapter.disable() do
      state = %{state | migration_errors: Map.delete(state.migration_errors, channel)}
      state = stop_channel(state, channel)
      {:reply, summary(channel, state), state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:reconcile, _from, state) do
    state = reconcile_all(state)
    {:reply, summaries(state), state}
  end

  @impl true
  def handle_info(:reconcile, state), do: {:noreply, reconcile_all(state)}

  def handle_info({:reconcile, channel}, state),
    do: {:noreply, reconcile_one(channel, state, false)}

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Enum.find(state.runtime, fn {_name, runtime} -> runtime.monitor == monitor end) do
      {channel, _runtime} ->
        runtime = %{pid: nil, monitor: nil, fingerprint: nil, error: exit_detail(reason)}
        Process.send_after(self(), {:reconcile, channel}, state.retry_ms)
        {:noreply, put_in(state.runtime[channel], runtime)}

      nil ->
        {:noreply, state}
    end
  end

  defp migrate_all(state) do
    errors =
      Enum.reduce(state.adapters, %{}, fn {channel, adapter}, errors ->
        # ensure_loaded: function_exported? is false for a not-yet-loaded
        # module, which silently skipped migration when nothing else had
        # touched the adapter (exposed once test builds stopped booting it).
        if Code.ensure_loaded?(adapter) and function_exported?(adapter, :migrate, 0) do
          case adapter.migrate() do
            :ok -> errors
            {:error, reason} -> Map.put(errors, channel, reason)
          end
        else
          errors
        end
      end)

    %{state | migration_errors: errors}
  end

  defp reconcile_all(state) do
    Enum.reduce(Map.keys(state.adapters), state, &reconcile_one(&1, &2, false))
  end

  defp reconcile_one(channel, state, force?) do
    adapter = Map.fetch!(state.adapters, channel)

    if reason = state.migration_errors[channel] do
      state |> stop_channel(channel) |> put_runtime_error(channel, reason)
    else
      reconcile_loaded(channel, state, adapter, force?)
    end
  end

  defp reconcile_loaded(channel, state, adapter, force?) do
    case adapter.load() do
      :disabled ->
        stop_channel(state, channel)

      {:error, reason} ->
        state
        |> stop_channel(channel)
        |> put_runtime_error(channel, reason)

      {:ok, options} ->
        fingerprint = :crypto.hash(:sha256, :erlang.term_to_binary(options))
        runtime = Map.get(state.runtime, channel)

        if runtime && is_pid(runtime.pid) && Process.alive?(runtime.pid) &&
             runtime.fingerprint == fingerprint && not force? do
          state
        else
          state
          |> stop_channel(channel)
          |> start_channel(channel, adapter, options, fingerprint)
        end
    end
  end

  defp start_channel(state, channel, adapter, options, fingerprint) do
    case DynamicSupervisor.start_child(state.supervisor, adapter.child_spec(options)) do
      {:ok, pid} ->
        runtime = %{
          pid: pid,
          monitor: Process.monitor(pid),
          fingerprint: fingerprint,
          error: nil
        }

        put_in(state.runtime[channel], runtime)

      {:error, {:already_started, pid}} ->
        runtime = %{
          pid: pid,
          monitor: Process.monitor(pid),
          fingerprint: fingerprint,
          error: nil
        }

        put_in(state.runtime[channel], runtime)

      {:error, reason} ->
        put_runtime_error(state, channel, "could not start: #{inspect(reason)}")
    end
  end

  defp stop_channel(state, channel) do
    case Map.get(state.runtime, channel) do
      %{pid: pid, monitor: monitor} when is_pid(pid) ->
        if monitor, do: Process.demonitor(monitor, [:flush])
        _ = DynamicSupervisor.terminate_child(state.supervisor, pid)
        put_in(state.runtime[channel], %{pid: nil, monitor: nil, fingerprint: nil, error: nil})

      _ ->
        put_in(state.runtime[channel], %{pid: nil, monitor: nil, fingerprint: nil, error: nil})
    end
  end

  defp put_runtime_error(state, channel, reason) do
    runtime = Map.get(state.runtime, channel, %{})

    put_in(
      state.runtime[channel],
      Map.merge(runtime, %{pid: nil, monitor: nil, fingerprint: nil, error: to_string(reason)})
    )
  end

  defp summaries(state) do
    state.adapters
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(&summary(&1, state))
  end

  defp summary(channel, state) do
    case adapter(state, channel) do
      {:ok, adapter} ->
        info = adapter.info()
        runtime = Map.get(state.runtime, channel, %{})
        running? = is_pid(runtime[:pid]) && Process.alive?(runtime.pid)
        detail = nonempty(info[:detail]) || nonempty(runtime[:error]) || ""

        status =
          cond do
            info.enabled && not info.configured -> "misconfigured"
            info.enabled && running? -> "running"
            true -> "stopped"
          end

        %{
          name: channel,
          enabled: info.enabled,
          configured: info.configured,
          status: status,
          detail: detail,
          config: info.config
        }

      {:error, _reason} = error ->
        error
    end
  end

  defp adapter(state, channel) when is_binary(channel) do
    case Map.fetch(state.adapters, channel) do
      {:ok, adapter} -> {:ok, adapter}
      :error -> {:error, "unknown channel: #{channel}"}
    end
  end

  defp adapter(_state, _channel), do: {:error, "channel must be a string"}

  defp nonempty(value) when is_binary(value) and value != "", do: value
  defp nonempty(_value), do: nil

  defp default_server, do: Application.get_env(:brood_server, :channels_server, __MODULE__)

  defp exit_detail(:normal), do: "channel stopped"
  defp exit_detail(:shutdown), do: "channel stopped"
  defp exit_detail(reason), do: "channel exited: #{inspect(reason)}"
end
