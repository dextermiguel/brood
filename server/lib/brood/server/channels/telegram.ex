defmodule Brood.Server.Channels.Telegram do
  @moduledoc false

  @behaviour Brood.Server.Channels.Adapter

  alias Brood.Server.Telegram.Config

  @impl true
  def migrate, do: Config.migrate()

  @impl true
  def info do
    status = Config.status()

    %{name: "telegram", config: status.config}
    |> Map.merge(Map.take(status, [:enabled, :configured, :detail]))
  end

  @impl true
  def load, do: Config.load()

  @impl true
  def configure(config), do: Config.configure(config)

  @impl true
  def disable, do: Config.disable()

  @impl true
  def child_spec(options) do
    %{
      id: Brood.Server.Telegram.Supervisor,
      start: {Brood.Server.Telegram.Supervisor, :start_link, [options]},
      restart: :temporary,
      type: :supervisor
    }
  end
end
