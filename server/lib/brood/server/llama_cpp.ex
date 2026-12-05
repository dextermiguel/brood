defmodule Brood.Server.LlamaCpp do
  @moduledoc """
  Local llama.cpp server adapter via the OpenAI-compatible Responses endpoint.

  llama-server needs no API key. Point Brood Agent at the host the daemon can
  reach (`brood login llamacpp` or `Brood.configure_provider/2`). The default
  is http://127.0.0.1:8080; a published Docker port is often 8081.
  """

  alias Brood.Server.Local

  def list_models(opts \\ []), do: Local.list_models("llamacpp", opts)
  def configure(host, opts \\ []), do: Local.configure("llamacpp", host, opts)
  def default_selection, do: Local.default_selection("llamacpp")

  def complete(messages, repl),
    do: Local.complete("llamacpp", messages, repl)

  def complete(messages, repl, on_delta),
    do: Local.complete("llamacpp", messages, repl, on_delta)

  def complete(messages, repl, on_delta, on_tool),
    do: Local.complete("llamacpp", messages, repl, on_delta, on_tool)

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ []),
    do: Local.complete("llamacpp", messages, repl, on_delta, on_tool, on_inbox, opts)
end
