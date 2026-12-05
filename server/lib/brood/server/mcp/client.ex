defmodule Brood.Server.MCP.Client do
  @moduledoc false

  use GenServer

  alias Brood.Server.MCP.Config

  @protocol_version "2025-06-18"
  @max_buffer_bytes 4 * 1024 * 1024

  # Port processes inherit the daemon environment unless every unwanted entry
  # is explicitly removed. Keep only ordinary process/runtime paths and locale;
  # credentials must be named in this server's configured env map.
  @safe_environment_names MapSet.new(~w(
    APPDATA COMSPEC HOME HOMEDRIVE HOMEPATH LANG LC_ALL LC_CTYPE LOCALAPPDATA PATH
    PATHEXT SYSTEMROOT TEMP TMP TMPDIR USERPROFILE WINDIR
  ))

  # A crashed or exiting child is recovered in-process rather than by crashing this GenServer.
  # Crashing would charge the shared client DynamicSupervisor's restart budget and, once
  # exhausted, take down every sibling client (and the Manager via rest_for_one) — one bad
  # server restarting the whole fleet. Instead the client stays up as a stable process and
  # reconnects its child with exponential backoff, then goes sticky-error if it never holds.
  @reconnect_initial_ms 1_000
  @reconnect_max_ms 30_000
  @max_reconnect_attempts 8

  def child_spec(options) do
    config = Keyword.fetch!(options, :config)
    %{id: {__MODULE__, config.id}, start: {__MODULE__, :start_link, [options]}}
  end

  def start_link(options) do
    config = Keyword.fetch!(options, :config)
    registry = Keyword.get(options, :registry, Brood.Server.MCP.ClientRegistry)
    GenServer.start_link(__MODULE__, options, name: via(registry, config.id))
  end

  def list_tools(client), do: GenServer.call(client, :list_tools)

  def call_tool(client, name, arguments),
    do: GenServer.call(client, {:call_tool, name, arguments}, :infinity)

  def status(client), do: GenServer.call(client, :status)

  @impl true
  def init(options) do
    config = Keyword.fetch!(options, :config)

    state = %{
      config: config,
      port: nil,
      buffer: "",
      next_id: 1,
      pending: %{},
      tools: [],
      status: :starting,
      error: nil,
      reconnect_attempts: 0,
      reconnect_timer: nil
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    state = %{state | reconnect_timer: nil}

    case open_port(state.config) do
      {:ok, port} ->
        state = %{state | port: port, buffer: ""}
        {:noreply, request(state, "initialize", initialize_params(), :initialize)}

      {:error, reason} ->
        {:noreply, schedule_reconnect(failed(state, reason))}
    end
  end

  @impl true
  def handle_call(:list_tools, _from, state), do: {:reply, state.tools, state}

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       id: state.config.id,
       status: Atom.to_string(state.status),
       tool_count: length(state.tools),
       error: state.error
     }, state}
  end

  def handle_call({:call_tool, _name, _arguments}, _from, %{status: status} = state)
      when status != :ready do
    {:reply, {:error, "MCP server #{state.config.id} is not ready"}, state}
  end

  def handle_call({:call_tool, name, arguments}, from, state)
      when is_binary(name) and is_map(arguments) do
    {:noreply,
     request(state, "tools/call", %{"name" => name, "arguments" => arguments}, {:call, from})}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    consume(%{state | buffer: state.buffer <> data})
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    reason = "MCP server exited with status #{status}"

    # Recover in-process instead of crashing: a crash would charge the shared client
    # DynamicSupervisor's restart budget and, once exhausted, collapse every sibling client.
    # Keep this GenServer alive and reconnect the child with backoff so one flapping server
    # cannot restart the whole fleet.
    state =
      state
      |> reply_pending(reason)
      |> Map.merge(%{port: nil, buffer: "", tools: [], pending: %{}})
      |> failed(reason)
      |> schedule_reconnect()

    {:noreply, state}
  end

  def handle_info(:reconnect, state) do
    {:noreply, state, {:continue, :connect}}
  end

  # A request timeout abandons one call, never the server. The client and its child stay up
  # (only a real port exit tears them down), and we tell the child to stop working on the
  # abandoned id so a slow tool does not keep churning and emit a response we no longer await.
  def handle_info({:mcp_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {entry, pending} ->
        cancel_pending(entry)
        timeout_reply(entry, state.config.id)

        {:noreply,
         notify(%{state | pending: pending}, "notifications/cancelled", %{
           "requestId" => id,
           "reason" => "request timed out"
         })}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.pending, fn {_id, entry} -> entry.monitor == monitor end) do
      nil ->
        {:noreply, state}

      {id, entry} ->
        Process.cancel_timer(entry.timer, async: false, info: false)
        state = %{state | pending: Map.delete(state.pending, id)}

        {:noreply,
         notify(state, "notifications/cancelled", %{
           "requestId" => id,
           "reason" => "caller cancelled"
         })}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port) do
    Port.close(port)
    :ok
  catch
    :error, :badarg -> :ok
  end

  def terminate(_reason, _state), do: :ok

  defp open_port(config) do
    with {:ok, config} <- Config.resolve_environment(config),
         {:ok, executable} <- find_executable(config.command) do
      options = [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args: config.args,
        env: isolated_environment(config.env)
      ]

      options = if config.cwd, do: options ++ [{:cd, config.cwd}], else: options
      {:ok, Port.open({:spawn_executable, executable}, options)}
    end
  rescue
    error -> {:error, "start MCP server: #{Exception.message(error)}"}
  end

  defp isolated_environment(configured) do
    inherited =
      Enum.reduce(System.get_env(), %{}, fn {name, value}, environment ->
        entry =
          if safe_environment_name?(name),
            do: {String.to_charlist(name), String.to_charlist(value)},
            else: {String.to_charlist(name), false}

        Map.put(environment, environment_name(name), entry)
      end)

    configured
    |> Enum.reduce(inherited, fn {name, value}, environment ->
      Map.put(
        environment,
        environment_name(name),
        {String.to_charlist(name), String.to_charlist(value)}
      )
    end)
    |> Map.values()
  end

  defp safe_environment_name?(name) do
    normalized = environment_name(name)
    MapSet.member?(@safe_environment_names, normalized) or String.starts_with?(normalized, "LC_")
  end

  defp environment_name(name) do
    case :os.type() do
      {:win32, _} -> String.upcase(name)
      _ -> name
    end
  end

  defp find_executable(command) do
    cond do
      Path.type(command) == :absolute and File.exists?(command) -> {:ok, command}
      executable = System.find_executable(command) -> {:ok, executable}
      true -> {:error, "MCP executable not found: #{command}"}
    end
  end

  defp initialize_params do
    %{
      "protocolVersion" => @protocol_version,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "Brood Agent", "version" => "0.3.0"}
    }
  end

  defp request(state, method, params, action) do
    id = state.next_id
    payload = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    case write(state.port, payload) do
      :ok ->
        timer = Process.send_after(self(), {:mcp_timeout, id}, state.config.timeout_ms)
        monitor = action_monitor(action)
        pending = Map.put(state.pending, id, %{action: action, timer: timer, monitor: monitor})
        %{state | next_id: id + 1, pending: pending}

      {:error, reason} ->
        action_error(action, reason)
        failed(state, reason)
    end
  end

  defp notify(state, method, params \\ %{}) do
    case write(state.port, %{"jsonrpc" => "2.0", "method" => method, "params" => params}) do
      :ok -> state
      {:error, reason} -> failed(state, reason)
    end
  end

  defp write(port, payload) when is_port(port) do
    if Port.command(port, Jason.encode!(payload) <> "\n"),
      do: :ok,
      else: {:error, "MCP process closed"}
  rescue
    error -> {:error, "write MCP request: #{Exception.message(error)}"}
  end

  defp write(_port, _payload), do: {:error, "MCP process is not running"}

  defp consume(%{buffer: buffer} = state) when byte_size(buffer) > @max_buffer_bytes do
    {:noreply, failed(%{state | buffer: ""}, "MCP server output exceeded buffer limit")}
  end

  defp consume(state) do
    case :binary.match(state.buffer, "\n") do
      :nomatch ->
        {:noreply, state}

      {index, 1} ->
        line = binary_part(state.buffer, 0, index) |> String.trim()
        rest_size = byte_size(state.buffer) - index - 1
        rest = binary_part(state.buffer, index + 1, rest_size)
        state = if line == "", do: state, else: decode_line(state, line)
        consume_state(%{state | buffer: rest})
    end
  end

  defp consume_state(state) do
    case :binary.match(state.buffer, "\n") do
      :nomatch ->
        {:noreply, state}

      _match ->
        {:noreply, state} = consume(state)
        consume_state(state)
    end
  end

  defp decode_line(state, line) do
    case Jason.decode(line) do
      {:ok, message} when is_map(message) -> handle_message(state, message)
      _ -> failed(state, "MCP server returned invalid JSON-RPC")
    end
  end

  defp handle_message(state, %{"id" => id} = message) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {entry, pending} ->
        cancel_pending(entry)
        state = %{state | pending: pending}
        handle_response(state, entry.action, message)
    end
  end

  defp handle_message(state, %{"method" => "notifications/tools/list_changed"}) do
    request(state, "tools/list", %{}, :list_tools)
  end

  defp handle_message(state, _message), do: state

  defp handle_response(state, action, %{"error" => error}) do
    reason = rpc_error(error)
    action_error(action, reason)
    if action in [:initialize, :list_tools], do: failed(state, reason), else: state
  end

  defp handle_response(state, :initialize, %{"result" => result}) when is_map(result) do
    state
    |> notify("notifications/initialized")
    |> request("tools/list", %{}, :list_tools)
  end

  defp handle_response(state, :list_tools, %{"result" => %{"tools" => tools}})
       when is_list(tools) do
    case normalize_tools(tools) do
      {:ok, tools} -> %{state | tools: tools, status: :ready, error: nil, reconnect_attempts: 0}
      {:error, reason} -> failed(state, reason)
    end
  end

  defp handle_response(state, {:call, from}, %{"result" => result}) when is_map(result) do
    GenServer.reply(from, {:ok, result})
    state
  end

  defp handle_response(state, action, _message) do
    reason = "MCP server returned an invalid response"
    action_error(action, reason)
    if action in [:initialize, :list_tools], do: failed(state, reason), else: state
  end

  defp normalize_tools(tools) do
    Enum.reduce_while(tools, {:ok, []}, fn tool, {:ok, normalized} ->
      case tool do
        %{"name" => name} when is_binary(name) and name != "" ->
          definition = %{
            name: name,
            description: if(is_binary(tool["description"]), do: tool["description"], else: ""),
            input_schema:
              if(is_map(tool["inputSchema"]),
                do: tool["inputSchema"],
                else: %{"type" => "object"}
              )
          }

          {:cont, {:ok, [definition | normalized]}}

        _ ->
          {:halt, {:error, "MCP server returned an invalid tool definition"}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      error -> error
    end
  end

  defp rpc_error(error) when is_map(error) do
    message = error["message"] || "unknown JSON-RPC error"
    "MCP error: #{message}"
  end

  defp rpc_error(_error), do: "MCP server returned a JSON-RPC error"

  defp timeout_reply(%{action: action}, server_id) do
    action_error(action, "MCP server #{server_id} request timed out")
  end

  defp action_error({:call, from}, reason), do: GenServer.reply(from, {:error, reason})
  defp action_error(_action, _reason), do: :ok

  defp action_monitor({:call, {pid, _tag}}), do: Process.monitor(pid)
  defp action_monitor(_action), do: nil

  defp cancel_pending(entry) do
    Process.cancel_timer(entry.timer, async: false, info: false)
    if entry.monitor, do: Process.demonitor(entry.monitor, [:flush])
    :ok
  end

  defp reply_pending(state, reason) do
    Enum.each(state.pending, fn {_id, entry} ->
      cancel_pending(entry)
      action_error(entry.action, reason)
    end)

    %{state | pending: %{}}
  end

  defp failed(state, reason), do: %{state | status: :error, error: reason}

  # Reconnect the child with exponential backoff, capped, and give up into a sticky error
  # after too many attempts so a server that can never hold a connection stops storming.
  # Because this reschedules in-process, a flapping server never charges the shared
  # DynamicSupervisor's restart budget and so can never collapse its sibling clients.
  defp schedule_reconnect(%{reconnect_attempts: attempts} = state)
       when attempts >= @max_reconnect_attempts do
    %{
      state
      | error: "#{state.error} (gave up after #{attempts} reconnect attempts)",
        reconnect_timer: nil
    }
  end

  defp schedule_reconnect(state) do
    attempts = state.reconnect_attempts + 1

    delay =
      min(@reconnect_initial_ms * Integer.pow(2, attempts - 1), @reconnect_max_ms)

    timer = Process.send_after(self(), :reconnect, delay)
    %{state | reconnect_attempts: attempts, reconnect_timer: timer}
  end

  defp via(registry, id), do: {:via, Registry, {registry, id}}
end
