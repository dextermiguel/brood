defmodule Brood.TelemetryProbe do
  @moduledoc """
  A telemetry probe scoped to one test.

  `:telemetry` handlers are global to the VM and every event name is shared, so
  a probe that forwards everything it sees hands a test whatever any other
  process happened to emit inside its receive window. Work left running by an
  earlier test (a conversation's inference task, a detached eval) keeps emitting
  after that test has finished, which made a bare `refute_receive` fail at some
  seeds and pass at others.

  Every forwarded message therefore carries the pid that called
  `:telemetry.execute/3`, so a test pins the emitter it drove and a stray event
  from anywhere else cannot satisfy the assertion. Handlers are detached when
  the test ends.
  """

  @doc """
  Attaches a probe for `events` that forwards
  `{:telemetry, event, measurements, metadata, emitter_pid}` to the calling
  test process. Returns the handler id.
  """
  def attach(events) do
    id = "brood-telemetry-probe-#{System.unique_integer([:positive])}"
    parent = self()

    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward/4, parent)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)

    id
  end

  @doc false
  def forward(event, measurements, metadata, parent) do
    send(parent, {:telemetry, event, measurements, metadata, self()})
  end

  @doc "Whether `id` is still attached to any event."
  def attached?(id) do
    Enum.any?(:telemetry.list_handlers([]), &(&1.id == id))
  end
end
