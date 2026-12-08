defmodule Brood.Server.AgentReaper do
  @moduledoc false
  use GenServer

  alias Brood.Server.Agents

  @name __MODULE__
  @initial_delay 30_000
  @interval 900_000

  def start_link(options \\ []) do
    name = Keyword.get(options, :name, @name)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  # Sleep eligible agents; their durable inventory and transcript remain.
  def sweep, do: Agents.reap_idle()

  @impl true
  def init(options) do
    initial_delay = Keyword.get(options, :initial_delay, @initial_delay)
    interval = Keyword.get(options, :interval, @interval)
    sweep_fn = Keyword.get(options, :sweep_fn, &__MODULE__.sweep/0)
    Process.send_after(self(), :sweep, initial_delay)
    {:ok, %{interval: interval, sweep_fn: sweep_fn}}
  end

  @impl true
  def handle_info(:sweep, %{interval: interval, sweep_fn: sweep_fn} = state) do
    # Agents serializes inventory mutation. A failed sweep must not stop later runs.
    try do
      _ = sweep_fn.()
    catch
      :exit, _ -> :ok
    end

    Process.send_after(self(), :sweep, interval)
    {:noreply, state}
  end
end
