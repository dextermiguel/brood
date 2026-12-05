defmodule Brood.Server.Provider.Ollama do
  @moduledoc false
  @behaviour Brood.Server.Provider

  alias Brood.Server.Ollama

  @impl true
  def complete(messages, repl, on_delta, on_tool, on_inbox, opts),
    do: Ollama.complete(messages, repl, on_delta, on_tool, on_inbox, opts)
end
