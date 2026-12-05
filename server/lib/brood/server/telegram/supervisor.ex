defmodule Brood.Server.Telegram.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(options), do: Supervisor.start_link(__MODULE__, options, name: __MODULE__)

  @impl true
  def init(options) do
    Supervisor.init([{Brood.Server.Telegram.Bot, options}], strategy: :one_for_one)
  end
end
