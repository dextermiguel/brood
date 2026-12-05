defmodule Brood.Server.Provider.TeamoRouter do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.TeamoRouter

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: TeamoRouter.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
