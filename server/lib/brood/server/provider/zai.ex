defmodule Brood.Server.Provider.ZAI do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.ZAI

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: ZAI.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
