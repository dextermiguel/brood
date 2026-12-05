defmodule Brood.Server.Provider.Vertex do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Vertex

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Vertex.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
