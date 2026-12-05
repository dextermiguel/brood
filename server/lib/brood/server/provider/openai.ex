defmodule Brood.Server.Provider.OpenAI do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.OpenAI

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: OpenAI.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
