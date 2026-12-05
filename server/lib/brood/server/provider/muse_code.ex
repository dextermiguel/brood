defmodule Brood.Server.Provider.MuseCode do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.MuseCode

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: MuseCode.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
