defmodule Brood.Server.Tinfoil.Proxy do
  @moduledoc """
  Supervised lifecycle manager for the embedded verified Tinfoil enclave proxy.

  Spawns `brood __tinfoil_proxy` lazily on first use, waits for the enclave
  attestation handshake (`ready` JSON line on stdout), caches the verified
  loopback endpoint and verification summary, and fails closed if verification
  or startup fails. Never falls back to unverified direct HTTPS.
  """

  use GenServer

  alias Brood.Server.Paths

  @default_timeout_ms 35_000
  @cache_secret_filename "tinfoil_cache_secret"

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Ensure the local verified enclave proxy is running and return its connection
  metadata (`base_url`, `listen`, `transport`, `verification`).

  Options:
    * `:server` - GenServer name/pid (default: `#{__MODULE__}`)
    * `:executable` - override path to the `brood` binary (for tests)
    * `:extra_args` - extra CLI arguments appended after default proxy flags
    * `:state_dir` - override state directory for persisted `tinfoil_cache_secret`
    * `:timeout` - startup/attestation timeout in milliseconds (default: 35_000)
  """
  def ensure_started(opts \\ []) when is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    GenServer.call(server, {:ensure_started, opts}, timeout + 5_000)
  end

  @doc "Return the active enclave verification summary, or `:not_started`."
  def verification(opts \\ []) when is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, :verification)
  end

  @doc "Return the current proxy status map."
  def status(opts \\ []) when is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, :status)
  end

  @doc "Stop the running proxy subprocess (if any) and return to `:idle`."
  def stop(opts \\ []) when is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, :stop)
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       status: :idle,
       port: nil,
       info: nil,
       waiters: [],
       buffer: "",
       last_error: nil,
       timer_ref: nil,
       startup_ref: nil,
       default_opts: opts
     }}
  end

  @impl true
  def handle_call({:ensure_started, _opts}, _from, %{status: :ready, info: info} = state) do
    {:reply, {:ok, info}, state}
  end

  def handle_call({:ensure_started, _opts}, from, %{status: :starting} = state) do
    {:noreply, %{state | waiters: [from | state.waiters]}}
  end

  def handle_call({:ensure_started, call_opts}, from, %{status: :idle} = state) do
    merged = Keyword.merge(state.default_opts, call_opts)

    with {:ok, exe} <- resolve_executable(merged),
         {:ok, secret} <- ensure_cache_secret(merged) do
      args = build_args(secret, merged)
      timeout = Keyword.get(merged, :timeout, @default_timeout_ms)
      startup_ref = make_ref()

      port =
        Port.open({:spawn_executable, exe}, [
          :binary,
          :exit_status,
          {:line, 65_536},
          :use_stdio,
          {:args, args}
        ])

      timer_ref = Process.send_after(self(), {:startup_timeout, startup_ref}, timeout)

      {:noreply,
       %{
         state
         | status: :starting,
           port: port,
           info: nil,
           waiters: [from],
           buffer: "",
           last_error: nil,
           timer_ref: timer_ref,
           startup_ref: startup_ref
       }}
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:verification, _from, %{status: :ready, info: %{verification: v}} = state) do
    {:reply, {:ok, v}, state}
  end

  def handle_call(:verification, _from, state) do
    {:reply, :not_started, state}
  end

  def handle_call(:status, _from, state) do
    reply =
      case state do
        %{status: :ready, info: info} ->
          Map.put(info, :status, :ready)

        %{status: status, last_error: err} ->
          %{status: status, last_error: err}
      end

    {:reply, reply, state}
  end

  def handle_call(:stop, _from, state) do
    state = shutdown_port(state, "Tinfoil enclave proxy stopped")
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, %{state | buffer: state.buffer <> chunk}}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    line = state.buffer <> chunk
    state = %{state | buffer: ""}
    handle_stdout_line(line, state)
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    cancel_timer(state.timer_ref)
    reason = state.last_error || "Tinfoil enclave proxy exited with status #{code}"
    reply_waiters(state.waiters, {:error, reason})

    {:noreply,
     %{
       state
       | status: :idle,
         port: nil,
         info: nil,
         waiters: [],
         buffer: "",
         last_error: reason,
         timer_ref: nil,
         startup_ref: nil
     }}
  end

  def handle_info({:startup_timeout, ref}, %{status: :starting, startup_ref: ref} = state) do
    reason = "timed out waiting for Tinfoil enclave verification"
    state = shutdown_port(state, reason)
    {:noreply, %{state | last_error: reason}}
  end

  def handle_info({:startup_timeout, _stale_ref}, state) do
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close_port(state.port)
    :ok
  end

  defp handle_stdout_line(line, %{status: :starting} = state) do
    case Jason.decode(String.trim(line)) do
      {:ok, %{"type" => "ready", "base_url" => base_url} = msg}
      when is_binary(base_url) and base_url != "" ->
        cancel_timer(state.timer_ref)

        info = %{
          base_url: String.trim_trailing(base_url, "/"),
          listen: msg["listen"],
          transport: msg["transport"] || "tls",
          verification: msg["verification"]
        }

        reply_waiters(state.waiters, {:ok, info})

        {:noreply,
         %{
           state
           | status: :ready,
             info: info,
             waiters: [],
             last_error: nil,
             timer_ref: nil,
             startup_ref: nil
         }}

      {:ok, %{"type" => "error", "error" => reason}} when is_binary(reason) ->
        state = shutdown_port(state, reason)
        {:noreply, %{state | last_error: reason}}

      _ ->
        {:noreply, state}
    end
  end

  defp handle_stdout_line(_line, state), do: {:noreply, state}

  defp shutdown_port(state, reason) do
    cancel_timer(state.timer_ref)
    close_port(state.port)
    reply_waiters(state.waiters, {:error, reason})

    %{
      state
      | status: :idle,
        port: nil,
        info: nil,
        waiters: [],
        buffer: "",
        timer_ref: nil,
        startup_ref: nil
    }
  end

  defp close_port(port) when is_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp close_port(_), do: :ok

  defp cancel_timer(ref) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer(_), do: :ok

  defp reply_waiters(waiters, reply) do
    Enum.each(waiters, &GenServer.reply(&1, reply))
  end

  defp resolve_executable(opts) do
    candidate =
      Keyword.get(opts, :executable) ||
        System.get_env("BROOD_CLIENT_EXECUTABLE") ||
        System.find_executable("brood")

    cond do
      is_binary(candidate) and candidate != "" and File.exists?(candidate) ->
        {:ok, candidate}

      true ->
        {:error,
         "brood executable not found for verified Tinfoil enclave proxy (set BROOD_CLIENT_EXECUTABLE or ensure `brood` is on PATH)"}
    end
  end

  defp build_args(secret, opts) do
    extra = Keyword.get(opts, :extra_args, [])

    base =
      case Keyword.get(opts, :raw_args) do
        args when is_list(args) ->
          args

        _ ->
          [
            "__tinfoil_proxy",
            "--bind",
            "127.0.0.1",
            "--port",
            "0",
            "--shutdown-on-stdin-eof",
            "--cache-secret",
            secret
          ]
      end

    base ++ extra
  end

  defp ensure_cache_secret(opts) do
    case System.get_env("TINFOIL_CACHE_SECRET") do
      env_secret when is_binary(env_secret) and env_secret != "" ->
        {:ok, String.trim(env_secret)}

      _ ->
        dir = Keyword.get(opts, :state_dir) || Paths.state_dir()
        path = Path.join(dir, @cache_secret_filename)

        case File.read(path) do
          {:ok, existing} ->
            trimmed = String.trim(existing)
            if trimmed != "", do: {:ok, trimmed}, else: write_new_cache_secret(dir, path)

          {:error, :enoent} ->
            write_new_cache_secret(dir, path)

          {:error, reason} ->
            {:error, "failed to read Tinfoil cache secret #{path}: #{:file.format_error(reason)}"}
        end
    end
  end

  defp write_new_cache_secret(dir, path) do
    secret = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, secret <> "\n") do
      _ = File.chmod(path, 0o600)
      {:ok, secret}
    else
      {:error, reason} ->
        {:error, "failed to persist Tinfoil cache secret #{path}: #{:file.format_error(reason)}"}
    end
  end
end
