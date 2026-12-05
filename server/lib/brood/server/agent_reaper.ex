defmodule Brood.Server.AgentReaper do
  @moduledoc false
  use GenServer

  alias Brood.Server.Agents

  @name __MODULE__
  @initial_delay 30_000
  @interval 900_000

  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: @name)
  end

  # Sleep eligible agents; their durable inventory and transcript remain.
  def sweep, do: Agents.reap_idle()

  @impl true
  def init(options) do
    initial_delay = Keyword.get(options, :initial_delay, @initial_delay)
    interval = Keyword.get(options, :interval, @interval)
    Process.send_after(self(), :sweep, initial_delay)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:sweep, %{interval: interval} = state) do
    # Agents serializes inventory mutation. A failed sweep must not stop later runs.
    _ = sweep()
    Process.send_after(self(), :sweep, interval)
    {:noreply, state}
  end
end
