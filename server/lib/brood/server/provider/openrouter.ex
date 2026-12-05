defmodule Brood.Server.Provider.OpenRouter do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.OpenRouter

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: OpenRouter.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
