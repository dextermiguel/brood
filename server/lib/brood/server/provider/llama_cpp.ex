defmodule Brood.Server.Provider.LlamaCpp do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.LlamaCpp

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: LlamaCpp.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
