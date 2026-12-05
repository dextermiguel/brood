defmodule Brood.Server.Provider.Meta do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Meta

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Meta.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
