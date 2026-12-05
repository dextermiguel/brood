defmodule Brood.Server.Provider.Antigravity do
  @moduledoc false
  @behaviour Brood.Server.Provider
  alias Brood.Server.Antigravity

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Antigravity.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
