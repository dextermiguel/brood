defmodule Brood.Server.Channels.Adapter do
  @moduledoc false

  @callback migrate() :: :ok | {:error, String.t()}
  @callback info() :: %{name: String.t(), config: map()}
  @callback load() :: {:ok, keyword()} | :disabled | {:error, String.t()}
  @callback configure(map()) :: :ok | {:error, String.t()}
  @callback disable() :: :ok | {:error, String.t()}
  @callback child_spec(keyword()) :: Supervisor.child_spec()

  @optional_callbacks migrate: 0
end
