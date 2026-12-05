defmodule Brood.Server.Provider.Fireworks do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Fireworks

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Fireworks.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
