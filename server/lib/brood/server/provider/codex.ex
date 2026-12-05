defmodule Brood.Server.Provider.Codex do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Codex

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Codex.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
