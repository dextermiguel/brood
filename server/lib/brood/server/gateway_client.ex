defmodule Brood.Server.GatewayClient do
  @moduledoc false

  use WebSockex

  @timeout 5_000

  def call(endpoint, token_file, method, params \\ %{})
      when is_binary(endpoint) and is_binary(token_file) and is_binary(method) and is_map(params) do
    with :ok <- validate_endpoint(endpoint),
         {:ok, token} <- read_token(token_file) do
      id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      state = %{caller: self(), id: id, token: token, method: method, params: params}

      case WebSockex.start(endpoint, __MODULE__, state) do
        {:ok, pid} ->
          monitor = Process.monitor(pid)
          authentication = Jason.encode!(%{type: "authenticate", token: token})

          case WebSockex.send_frame(pid, {:text, authentication}, @timeout) do
            :ok -> :ok
            {:error, reason} -> send(self(), {:gateway_result, id, {:error, reason}})
          end

          receive do
            {:gateway_result, ^id, result} ->
              Process.demonitor(monitor, [:flush])
              Process.exit(pid, :normal)
              result

            {:DOWN, ^monitor, :process, ^pid, reason} ->
              {:error, reason}
          after
            @timeout ->
              Process.demonitor(monitor, [:flush])
              Process.exit(pid, :kill)
              {:error, :gateway_timeout}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def handle_connect(_connection_status, state), do: {:ok, state}

  @impl true
  def handle_frame({:text, payload}, state) do
    case Jason.decode(payload) do
      {:ok, %{"type" => "event", "event" => "ready"}} ->
        request =
          Jason.encode!(%{
            type: "request",
            id: state.id,
            method: state.method,
            params: state.params
          })

        {:reply, {:text, request}, state}

      {:ok, %{"type" => "response", "id" => id, "result" => %{"error" => error}}}
      when id == state.id ->
        send(state.caller, {:gateway_result, state.id, {:error, error}})
        {:close, state}

      {:ok, %{"type" => "response", "id" => id, "result" => result}} when id == state.id ->
        send(state.caller, {:gateway_result, state.id, {:ok, result}})
        {:close, state}

      _ ->
        {:ok, state}
    end
  end

  def handle_frame(_frame, state), do: {:ok, state}

  defp validate_endpoint(endpoint) do
    case URI.parse(endpoint) do
      %URI{scheme: scheme, host: host, path: "/socket"}
      when scheme in ["ws", "wss"] and is_binary(host) ->
        :ok

      _ ->
        {:error, "gateway endpoint must be a ws:// or wss:// URL ending in /socket"}
    end
  end

  defp read_token(path) do
    case File.read(path) do
      {:ok, token} ->
        token = String.trim(token)

        if byte_size(token) >= 32,
          do: {:ok, token},
          else: {:error, "gateway token must be at least 32 bytes"}

      {:error, reason} ->
        {:error, "read gateway token: #{:file.format_error(reason)}"}
    end
  end
end
