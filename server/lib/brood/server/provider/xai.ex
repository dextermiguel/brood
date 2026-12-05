defmodule Brood.Server.Provider.XAI do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.XAI

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: XAI.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
