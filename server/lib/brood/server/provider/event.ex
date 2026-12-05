defmodule Brood.Server.Provider.Event do
  @moduledoc """
  Canonical provider runtime events emitted from adapters into `Conversation`.

  Centralizing event construction keeps direct HTTP loops and CLI runtime
  adapters emitting identical shapes for step usage and tool lifecycle updates.
  """

  alias Brood.Server.Provider.Usage

  @doc """
  Builds a canonical `metadata.updated` event for a completed LLM step.

  `Conversation.Handlers` uses this both to keep the context meter synced to
  the latest step's occupancy and to account each step's tokens once for
  session billing without double-counting at turn completion.
  """
  @spec step_usage(Usage.t(), map()) :: map()
  def step_usage(%Usage{} = usage, metadata) when is_map(metadata) do
    %{
      event: "metadata.updated",
      metadata: Map.merge(metadata, Usage.to_metadata(usage))
    }
  end
end
