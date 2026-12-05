defmodule Brood.Server.MCP.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(options) do
    Supervisor.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @impl true
  def init(options) do
    config_path = Keyword.fetch!(options, :config_path)

    children = [
      {Registry, keys: :unique, name: Brood.Server.MCP.ClientRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: Brood.Server.MCP.ClientSupervisor},
      {Brood.Server.MCP.Manager,
       config_path: config_path,
       client_supervisor: Brood.Server.MCP.ClientSupervisor,
       name: Brood.Server.MCP.Manager}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
