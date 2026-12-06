defmodule Brood.Server.ConversationRead do
  @moduledoc false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore, Todo}
  alias Brood.Server.Conversation.Usage
  alias Brood.Server.Conversation.Usage

  @registry Brood.Server.AgentRegistry

  def get(id) do
    with :ok <- valid_id(id), true <- known?(id) do
      case Registry.lookup(@registry, id) do
        [{pid, _}] -> {:ok, Conversation.snapshot(pid)}
        [] -> {:ok, dormant(id)}
      end
    else
      false -> {:error, "unknown agent"}
      {:error, reason} -> {:error, reason}
    end
  end

  def known?(id) when is_binary(id) do
    File.exists?(AgentMetadata.path(id)) and AgentMetadata.load(id)[:deleted] != true
  end

  def known?(_), do: false

  def dormant(id) do
    agent_meta = AgentMetadata.load(id)
    {:ok, restored} = ConversationStore.load_with_context(id)
    messages = restored.messages

    conv_metadata =
      agent_meta
      |> Map.merge(Map.get(restored, :metadata, %{}))
      |> Usage.metadata_with_settings(agent_meta)

    limit = conv_metadata.context_limit

    context =
      Usage.context_summary(%{
        messages: messages,
        metadata: conv_metadata,
        settings: agent_meta
      })

    conv_metadata
    |> Map.merge(%{
      agent_id: id,
      context_limit: limit,
      messages: messages,
      input: restored.input,
      status: "idle",
      draft: nil,
      reasoning: nil,
      draft_seq: nil,
      reasoning_seq: nil,
      live_tools: [],
      run_started_at: nil,
      queue_count: 0,
      queued_messages: [],
      steer_count: 0,
      steered_messages: [],
      todos: Todo.read(id),
      goal: agent_meta[:goal] || "",
      goal_status: agent_meta[:goal_status] || "none",
      goal_turns: agent_meta[:goal_turns] || 0,
      permission_mode:
        Map.get(agent_meta, :permission_mode, Brood.Server.Permission.default_mode()),
      allow_outside_workdir: Map.get(agent_meta, :allow_outside_workdir, false),
      orchestrator: Map.get(agent_meta, :orchestrator, false),
      pending_manual_approvals: [],
      claude_session_compatible: false,
      claude_session_model: nil,
      context: context
    })
  end

  defp valid_id(id) when is_binary(id) do
    if String.match?(id, ~r/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/),
      do: :ok,
      else: {:error, "invalid agent id"}
  end

  defp valid_id(_), do: {:error, "invalid agent id"}
end
