defmodule Brood.Server.Provider.Capabilities do
  @moduledoc """
  Declared provider capabilities at the adapter boundary.

  Orchestration reads declared capabilities rather than branching on provider
  names so behavioral differences between direct HTTP loops and stateful CLI
  runtimes stay explicit and fail-closed.
  """

  @enforce_keys [:native_session?, :per_step_usage?, :steering?, :pruning?, :compaction?]
  defstruct native_session?: false,
            per_step_usage?: true,
            steering?: true,
            pruning?: true,
            compaction?: false

  @type t :: %__MODULE__{
          native_session?: boolean(),
          per_step_usage?: boolean(),
          steering?: boolean(),
          pruning?: boolean(),
          compaction?: boolean()
        }

  @doc "Returns declared capabilities for a provider id."
  @spec for_provider(String.t() | nil) :: t()
  def for_provider("antigravity"), do: Brood.Server.Antigravity.capabilities()
  def for_provider("claude_code"), do: Brood.Server.ClaudeCode.capabilities()

  def for_provider("codex") do
    %__MODULE__{
      native_session?: true,
      per_step_usage?: false,
      steering?: false,
      pruning?: false,
      compaction?: true
    }
  end

  def for_provider(_provider), do: direct_http()

  @doc "Default capabilities for Brood-owned direct HTTP API providers."
  @spec direct_http() :: t()
  def direct_http do
    %__MODULE__{
      native_session?: false,
      per_step_usage?: true,
      steering?: true,
      pruning?: true,
      compaction?: false
    }
  end
end
