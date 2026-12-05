defmodule Brood.Server.Provider.Google do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Google

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Google.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
