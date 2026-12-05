defmodule Brood.Server.Provider.Anthropic do
  @moduledoc false
  @behaviour Brood.Server.Provider
  alias Brood.Server.Anthropic
  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Anthropic.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
