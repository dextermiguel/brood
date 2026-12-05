defmodule Brood.Server.Provider.Tinfoil do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Tinfoil

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Tinfoil.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
