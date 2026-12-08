defmodule Brood.Server.WorkdirGate do
  @moduledoc false

  # The outside-worktree write-approval gate was removed: it stalled Agents.
  # Worktrees themselves stay.
  # attached?/inside? still relocate Brood.edit checkout paths into the tree.

  alias Brood.Server.Paths

  def review(_source, _agent_id), do: :ok

  def inside?(path, root) when is_binary(path) and is_binary(root) do
    case {Paths.normalize_root(path), Paths.normalize_root(root)} do
      {nil, _} -> false
      {_, nil} -> false
      {normalized, "/"} -> String.starts_with?(normalized, "/")
      {normalized, base} -> normalized == base or String.starts_with?(normalized, base <> "/")
    end
  end

  def inside?(_path, _root), do: false

  def attached?(agent_id) when is_binary(agent_id) do
    case Brood.Server.AgentMetadata.load(agent_id)[:work_root] do
      root when is_binary(root) and root != "" -> true
      _ -> false
    end
  end

  def attached?(_agent_id), do: false
end
