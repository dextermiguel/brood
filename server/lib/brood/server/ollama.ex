defmodule Brood.Server.Ollama do
  @moduledoc """
  Local Ollama adapter via the OpenAI-compatible Responses endpoint.

  Ollama needs no API key. What it needs is a reachable host: stored by
  `brood login ollama` or `Brood.configure_provider/2`, taken from OLLAMA_HOST,
  and defaulting to http://127.0.0.1:11434 only when the user explicitly
  saves an empty host. A Docker daemon cannot see the host's loopback, so
  the host is configurable.
  """

  alias Brood.Server.Local

  def list_models(opts \\ []), do: Local.list_models("ollama", opts)
  def configure(host, opts \\ []), do: Local.configure("ollama", host, opts)
  def default_selection, do: Local.default_selection("ollama")

  def complete(messages, repl),
    do: Local.complete("ollama", messages, repl)

  def complete(messages, repl, on_delta),
    do: Local.complete("ollama", messages, repl, on_delta)

  def complete(messages, repl, on_delta, on_tool),
    do: Local.complete("ollama", messages, repl, on_delta, on_tool)

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ []),
    do: Local.complete("ollama", messages, repl, on_delta, on_tool, on_inbox, opts)
end
