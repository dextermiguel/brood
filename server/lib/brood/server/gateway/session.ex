defmodule Brood.Server.Gateway.Session do
  @moduledoc false

  @behaviour WebSock

  alias Brood.Server.{Agents, Dispatch, Paths}
  alias Brood.Server.Gateway.Runtime

  @heartbeat_ms 5_000
  @agents_retry_ms 100

  def max_message_bytes do
    div(Brood.Server.Attachments.max_intake_bytes() * 4, 3) + 64 * 1024
  end

  @impl true
  def init(options) do
    authenticated? = Keyword.get(options, :authentication) == :local
    token_digest = Keyword.get(options, :token_digest)
    {agents_monitor, agents_retry} = subscribe_or_retry()
    heartbeat = Process.send_after(self(), :heartbeat, @heartbeat_ms)

    auth_timer =
      if authenticated?, do: nil, else: Process.send_after(self(), :authentication_timeout, 5_000)

    state = %{
      local?: authenticated?,
      authenticated?: authenticated?,
      token_digest: token_digest,
      connection_id: connection_id(),
      root: Keyword.get(options, :default_scope),
      show_all: false,
      agents_monitor: agents_monitor,
      agents_retry: agents_retry,
      heartbeat: heartbeat,
      auth_timer: auth_timer
    }

    if authenticated? do
      send(self(), :send_ready)
    else
      send(self(), :send_authentication_required)
    end

    {:ok, state}
  end

  @impl true
  def handle_in({payload, opcode: :text}, state) do
    with {:ok, message} <- Jason.decode(payload) do
      handle_message(message, state)
    else
      _ -> close(1007, "invalid JSON", state)
    end
  end

  def handle_in({_payload, opcode: :binary}, state),
    do: close(1003, "text frames required", state)

  @impl true
  def handle_info(:send_ready, state) do
    Brood.Server.UpdateCheck.request_check()
    {:push, encode(ready_event(state)), state}
  end

  def handle_info(:send_authentication_required, state) do
    {:push, encode(%{type: "event", event: "authentication.required", method: "token"}), state}
  end

  def handle_info(:authentication_timeout, %{authenticated?: false} = state),
    do: close(1008, "authentication timed out", state)

  def handle_info(:authentication_timeout, state), do: {:ok, state}

  def handle_info({:response, id, %{error: reason} = result}, state)
      when not is_binary(reason) and not is_atom(reason) do
    sanitized = %{result | error: Brood.Server.AgentMetadata.format_error(reason)}
    {:push, encode(%{type: "response", id: id, result: sanitized}), state}
  end

  def handle_info({:response, id, result}, state) do
    {:push, encode(%{type: "response", id: id, result: result}), state}
  end

  def handle_info({:conversation_event, event}, state) do
    case visible_event(event, state) do
      :skip -> {:ok, state}
      visible -> {:push, encode(Map.put(visible, :type, "event")), state}
    end
  end

  def handle_info({:update_event, event}, state) do
    {:push, encode(Map.put(event, :type, "event")), state}
  end

  def handle_info(:heartbeat, state) do
    heartbeat = Process.send_after(self(), :heartbeat, @heartbeat_ms)
    {:push, encode(%{type: "event", event: "ping"}), %{state | heartbeat: heartbeat}}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{agents_monitor: monitor} = state) do
    retry =
      state.agents_retry || Process.send_after(self(), :resubscribe_agents, @agents_retry_ms)

    {:ok, %{state | agents_monitor: nil, agents_retry: retry}}
  end

  def handle_info(:resubscribe_agents, state) do
    case subscribe_agents() do
      {:ok, monitor} ->
        {:ok, %{state | agents_monitor: monitor, agents_retry: nil}}

      :error ->
        retry = Process.send_after(self(), :resubscribe_agents, @agents_retry_ms)
        {:ok, %{state | agents_retry: retry}}
    end
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    cancel_timer(state.heartbeat)
    cancel_timer(state.agents_retry)
    cancel_timer(state.auth_timer)
    :ok
  end

  defp handle_message(
         %{"type" => "authenticate", "token" => token} = frame,
         %{authenticated?: false} = state
       )
       when map_size(frame) == 2 and is_binary(token) do
    if secure_match?(token, state.token_digest) do
      cancel_timer(state.auth_timer)
      send(self(), :send_ready)
      {:ok, %{state | authenticated?: true, auth_timer: nil}}
    else
      close(1008, "authentication failed", state)
    end
  end

  defp handle_message(_message, %{authenticated?: false} = state),
    do: close(1008, "authentication required", state)

  defp handle_message(
         %{"type" => "request", "id" => id, "method" => "session.scope"} = request,
         state
       ) do
    params = Map.get(request, "params") || %{}
    reported = params["root"] || params["cwd"]
    root = Paths.normalize_root(reported)
    response = %{type: "response", id: id, result: %{project_root: root}}
    {:reply, :ok, encode(response), %{state | root: root}}
  end

  defp handle_message(%{"type" => "request", "id" => id} = request, state) do
    session = self()
    request = Map.put(request, :local_transport, state.local?)
    scope = state.root

    Task.start(fn ->
      send(session, {:response, id, Dispatch.handle(request, scope, state.connection_id)})
    end)

    {:ok, remember_reveal(state, request)}
  end

  defp handle_message(%{"type" => "update"}, %{local?: false} = state) do
    {:push, encode(%{type: "error", error: "local connection required"}), state}
  end

  defp handle_message(%{"type" => "update"} = request, state) do
    session = self()

    if Paths.dev_runtime?() do
      send(session, {
        :update_event,
        %{
          event: "update_failed",
          reason: "development daemon runs from source; update with git and restart"
        }
      })
    else
      Task.start(fn ->
        Brood.Server.Update.run(request, fn event -> send(session, {:update_event, event}) end)
      end)
    end

    {:ok, state}
  end

  defp handle_message(_message, state), do: {:ok, state}

  defp ready_event(state) do
    payload =
      %{type: "event", event: "ready"}
      |> Map.merge(Runtime.identity())
      |> Map.merge(Dispatch.ready_payload())

    if state.local? do
      payload
    else
      Map.delete(payload, :terminal_installed)
    end
  end

  defp remember_reveal(state, %{"method" => "agents.list"} = request) do
    %{state | show_all: get_in(request, ["params", "show_all"]) == true}
  end

  defp remember_reveal(state, _request), do: state

  defp visible_event(%{event: "terminal_restart"}, %{local?: false}), do: :skip
  defp visible_event(%{event: "terminal_installed"}, %{local?: false}), do: :skip

  defp visible_event(
         %{event: "terminal_restart", source_connection_id: source},
         %{connection_id: source}
       )
       when is_binary(source) and source != "",
       do: :skip

  defp visible_event(%{event: "terminal_restart"} = event, _state),
    do: Map.delete(event, :source_connection_id)

  defp visible_event(event, %{show_all: true}), do: event
  defp visible_event(event, %{root: nil}), do: event

  defp visible_event(%{event: "agents.updated", agents: agents} = event, %{root: root}),
    do: %{event | agents: Agents.in_scope(agents, root)}

  defp visible_event(%{event: "agent.updated", agent: agent} = event, %{root: root}) do
    if Agents.in_scope([agent], root) == [], do: :skip, else: event
  end

  defp visible_event(event, _state), do: event

  defp subscribe_or_retry do
    case subscribe_agents() do
      {:ok, monitor} -> {monitor, nil}
      :error -> {nil, Process.send_after(self(), :resubscribe_agents, @agents_retry_ms)}
    end
  end

  defp subscribe_agents do
    case Process.whereis(Agents) do
      pid when is_pid(pid) ->
        monitor = Process.monitor(pid)

        try do
          :ok = Agents.subscribe(self())
          {:ok, monitor}
        catch
          :exit, _reason ->
            Process.demonitor(monitor, [:flush])
            :error
        end

      nil ->
        :error
    end
  end

  defp secure_match?(_candidate, nil), do: false

  defp secure_match?(candidate, expected_digest) do
    candidate
    |> then(&:crypto.hash(:sha256, &1))
    |> :crypto.hash_equals(expected_digest)
  end

  defp connection_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  defp encode(message), do: {:text, Jason.encode!(message)}
  defp close(code, reason, state), do: {:stop, :normal, {code, reason}, state}
  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)
end
