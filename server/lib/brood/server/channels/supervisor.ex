defmodule Brood.Server.Channels.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(options \\ []) do
    Supervisor.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @impl true
  def init(_options) do
    children = [
      {DynamicSupervisor, strategy: :one_for_one, name: Brood.Server.Channels.DynamicSupervisor},
      Brood.Server.Channels
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
