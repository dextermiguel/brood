defmodule Brood.Server.Extensions.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(options) do
    Supervisor.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @impl true
  def init(options) do
    dynamic_supervisor =
      Keyword.get(options, :dynamic_supervisor, Brood.Server.Extensions.DynamicSupervisor)

    manager_name = Keyword.get(options, :manager_name, Brood.Server.Extensions)

    manager_opts =
      options
      |> Keyword.drop([:name, :manager_name])
      |> Keyword.put(:dynamic_supervisor, dynamic_supervisor)
      |> Keyword.put(:name, manager_name)

    children = [
      {DynamicSupervisor, strategy: :one_for_one, name: dynamic_supervisor},
      {Brood.Server.Extensions, manager_opts}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
