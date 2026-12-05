defmodule Brood.Server.MCP.Manager do
  @moduledoc false

  use GenServer

  alias Brood.Server.MCP.{Client, Config}

  def start_link(options) do
    case Keyword.get(options, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, options)
      name -> GenServer.start_link(__MODULE__, options, name: name)
    end
  end

  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  def put(id, attributes, server \\ __MODULE__),
    do: GenServer.call(server, {:put, id, attributes})

  def delete(id, server \\ __MODULE__), do: GenServer.call(server, {:delete, id})

  def reload(server \\ __MODULE__), do: GenServer.call(server, :reload)

  @impl true
  def init(options) do
    path = Keyword.fetch!(options, :config_path)
    supervisor = Keyword.get(options, :client_supervisor, Brood.Server.MCP.ClientSupervisor)
    registry = Keyword.get(options, :client_registry, Brood.Server.MCP.ClientRegistry)

    servers =
      case Config.load(path) do
        {:ok, servers} ->
          servers

        {:error, reason} ->
          # A malformed mcp.json must not take the whole server down with it;
          # boot with no MCP servers and leave the reason in the server log.
          IO.warn("invalid MCP configuration (#{path}): #{reason}")
          []
      end

    state = %{
      path: path,
      client_supervisor: supervisor,
      client_registry: registry,
      servers: Map.new(servers, &{&1.id, &1})
    }

    {:ok, state, {:continue, :start_clients}}
  end

  @impl true
  def handle_continue(:start_clients, state) do
    Enum.each(state.servers, fn {_id, config} -> start_client(state, config) end)
    {:noreply, state}
  end

  @impl true
  def handle_call(:list, _from, state) do
    statuses = Map.new(Brood.Server.MCP.status(), &{&1.id, &1})

    servers =
      state.servers
      |> Map.values()
      |> Enum.map(fn server ->
        status = Map.get(statuses, server.id, %{status: "starting", tool_count: 0, error: nil})
        public_server(server, status)
      end)
      |> Enum.sort_by(& &1.id)

    {:reply, {:ok, servers}, state}
  end

  def handle_call({:put, id, attributes}, _from, state) do
    with {:ok, config} <- Config.validate(id, attributes),
         {:ok, config} <- require_enabled(config),
         config = preserve_masked_environment(config, Map.get(state.servers, config.id)),
         servers = Map.put(state.servers, config.id, config),
         :ok <- Config.save(state.path, Map.values(servers)),
         :ok <- replace_client(state, config) do
      {:reply, {:ok, public_server(config)}, %{state | servers: servers}}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # Re-reads mcp.json and reconciles running clients, so agents can edit the
  # config file and apply it without a server restart (the file is otherwise
  # only read at boot).
  def handle_call(:reload, _from, state) do
    case Config.load(state.path) do
      {:ok, servers} ->
        desired = Map.new(servers, &{&1.id, &1})

        Enum.each(Map.keys(state.servers) -- Map.keys(desired), &stop_client(state, &1))

        Enum.each(desired, fn {id, config} ->
          if Map.get(state.servers, id) != config, do: replace_client(state, config)
        end)

        {:reply, {:ok, desired |> Map.keys() |> Enum.sort()}, %{state | servers: desired}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:delete, id}, _from, state) do
    case Map.pop(state.servers, id) do
      {nil, _servers} ->
        {:reply, {:error, :mcp_server_not_found}, state}

      {_config, servers} ->
        with :ok <- Config.save(state.path, Map.values(servers)),
             :ok <- stop_client(state, id) do
          {:reply, :ok, %{state | servers: servers}}
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  defp preserve_masked_environment(config, nil), do: config

  defp preserve_masked_environment(config, existing) do
    environment =
      Map.new(config.env, fn {key, value} ->
        if value == "" and Map.has_key?(existing.env, key),
          do: {key, existing.env[key]},
          else: {key, value}
      end)

    %{config | env: environment}
  end

  defp public_server(config, status \\ %{}) do
    config
    |> Config.public()
    |> Map.delete(:env)
    |> Map.merge(%{
      status: Map.get(status, :status, "starting"),
      tool_count: Map.get(status, :tool_count, 0),
      error: Map.get(status, :error),
      env_keys: config.env |> Map.keys() |> Enum.sort()
    })
  end

  defp require_enabled(nil), do: {:error, "MCP server must be enabled"}
  defp require_enabled(config), do: {:ok, config}

  defp replace_client(state, config) do
    with :ok <- stop_client(state, config.id) do
      case start_client(state, config) do
        :ok -> :ok
        {:error, reason} -> {:error, "start MCP server: #{inspect(reason)}"}
      end
    end
  end

  defp start_client(state, config) do
    spec = {Client, config: config, registry: state.client_registry}

    case DynamicSupervisor.start_child(state.client_supervisor, spec) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop_client(state, id) do
    case Registry.lookup(state.client_registry, id) do
      [{pid, _value}] -> DynamicSupervisor.terminate_child(state.client_supervisor, pid)
      [] -> :ok
    end
  end
end
