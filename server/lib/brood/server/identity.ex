defmodule Brood.Server.Identity do
  @moduledoc """
  The unclaimed-identity notice.

  A name is a routing signal: peers discover handoff targets through
  `Brood.agents/0`, so an unnamed agent is unreachable. Agents are created
  unnamed on purpose and are expected to claim a lane on their first turn,
  but nothing enforced that.

  This notice is synthesized at dispatch time and injected immediately before
  the trailing run of user messages in the provider payload. It is never
  persisted to the durable transcript, never added to `state.messages`, and
  never broadcast to clients, so it cannot be replayed, persisted, counted by
  the provider-session cursor, or rendered in a UI. The moment the agent calls
  `Brood.identify/2` the predicate goes false and the notice stops appearing,
  with nothing to clean up.
  """

  @doc """
  True when this agent should be nudged to claim a name.

  Subagents are excluded: a spawned worker's parent-assigned brief is its
  intended identity, and it is archived after reporting back.

  Both representations of "unnamed" count. `AgentMetadata.create/2` writes an
  empty name, while its load fallback substitutes the agent id, so an agent
  whose name still equals its own id has not claimed anything.
  """
  def unclaimed?(settings, agent_id) when is_map(settings) do
    not subagent?(settings) and unnamed?(settings[:name], agent_id)
  end

  def unclaimed?(_settings, _agent_id), do: false

  defp subagent?(settings), do: settings[:subagent] == true

  defp unnamed?(nil, _agent_id), do: true

  defp unnamed?(name, agent_id) when is_binary(name),
    do: String.trim(name) == "" or name == agent_id

  defp unnamed?(_name, _agent_id), do: false

  @doc """
  The notice text.

  Worded as an imperative with a firing condition and an explicit exit, in the
  mood of a standing instruction rather than a status line: a status line is
  what the system prompt already carries, and it does not bind. The
  self-invalidating last clause matters for stateful providers, where only the
  delta is sent and past notices linger in the provider's own session history.
  """
  def notice do
    """
    ## Identity not claimed
    You have not claimed a name yet. Until you do, peers cannot route work to
    you: `Brood.agents/0` shows you as unnamed, so you are not a handoff
    target, and this conversation is harder to surface in swarm search later.

    Call `Brood.identify/2` in this turn's first tool batch, inferring your
    lane from the message that follows, then carry on with that message in the
    same turn. A first name is cheap and revisable - refine it later with
    `Brood.rename/2` if the lane turns out narrower or wider than it looked.

    If you have already claimed a name, disregard this.
    """
    |> String.trim()
    |> Brood.Server.Reminder.wrap()
  end

  @doc """
  The notice as a provider message, or `[]` when the agent has a name.
  """
  def message_suffix(settings, agent_id) do
    if unclaimed?(settings, agent_id), do: [%{role: "user", text: notice()}], else: []
  end

  @doc """
  Insert `items` before the trailing run of user messages in `list`.

  The notice belongs in front of the user's message, not after it: the user's
  own words stay last so the actual request keeps the recency position, and
  the agent reads the nudge on its way into the request rather than after it.

  `trailing` is the number of trailing user messages counted on the durable
  message list. The provider input list is either that same list mapped to
  items, a suffix of it (a stateful provider's delta), or an accumulated
  parallel of it, so counting on messages and applying the offset to either
  list is sound. Insertion clamps to the front of a shorter list.
  """
  def insert_before_trailing(list, items, trailing)
      when is_list(list) and is_list(items) and is_integer(trailing) do
    at = max(length(list) - min(trailing, length(list)), 0)
    {head, tail} = Enum.split(list, at)
    head ++ items ++ tail
  end

  @doc """
  How many messages at the end of `messages` are user messages.

  Tool results are a distinct role here even though they are encoded as user
  items for the provider, so a tool-loop round does not read as a user turn.
  """
  def trailing_user_count(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1[:role] == "user"))
    |> length()
  end
end
