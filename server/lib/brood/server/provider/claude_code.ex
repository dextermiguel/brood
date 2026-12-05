defmodule Brood.Server.Provider.ClaudeCode do
  @moduledoc false
  @behaviour Brood.Server.Provider
  alias Brood.Server.ClaudeCode

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: ClaudeCode.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
