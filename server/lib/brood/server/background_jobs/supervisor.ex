defmodule Brood.Server.BackgroundJobs.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(options \\ []) do
    Supervisor.start_link(__MODULE__, options, name: __MODULE__)
  end

  @impl true
  def init(_options) do
    children = [
      Brood.Server.BackgroundJobs,
      {Task.Supervisor, name: Brood.Server.BackgroundJobs.TaskSupervisor}
    ]

    # If the registry loses its monitor state, terminate every worker before
    # restarting it. This prevents successful but permanently untracked jobs.
    Supervisor.init(children, strategy: :rest_for_one)
  end
end
