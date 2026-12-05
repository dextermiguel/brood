defmodule Brood.Server.Mesh.Protocol do
  @moduledoc false

  alias Brood.Server.Agents
  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.Roster

  @version 1
  @max_hops 8
  @max_text_bytes 256 * 1024

  def version, do: @version
  def max_hops, do: @max_hops

  @doc "The handshake frame a dialing daemon sends first."
  def hello(token) do
    %{type: "hello", node_name: Mesh.node_name(), version: @version, token: token}
  end

  @doc "The answer a listening daemon returns once the token checks out."
  def welcome do
    %{type: "welcome", node_name: Mesh.node_name(), version: @version}
  end

  @doc """
  Apply one decoded frame from an authenticated peer.

  Returns `:ok`, or `{:error, reason}` for a frame this daemon refuses. A
  refusal is never fatal to the link: a peer running an older build will send
  frames this one does not know, and dropping the connection over an unknown
  type would make every mesh upgrade a simultaneous one.
  """
  def handle(frame, context)

  def handle(%{"type" => type, "agents" => agents}, %{node: node})
      when type in ["roster.snapshot", "roster.updated"] and is_list(agents) and is_binary(node) do
    Roster.put_remote_agents(node, agents)
  end

  def handle(%{"type" => "agent.send"} = frame, %{node: node}) when is_binary(node) do
    with {:ok, target} <- target_agent(frame["target"]),
         {:ok, text} <- message_text(frame["text"]),
         {:ok, id} <- resolve_local_agent(target) do
      Agents.send(origin(frame, node), id, text, hops(frame["hops"]), false)
    end
  end

  def handle(%{"type" => "ping"}, _context), do: :ok
  def handle(%{"type" => "pong"}, _context), do: :ok
  def handle(%{"type" => type}, _context), do: {:error, {:unknown_frame, type}}
  def handle(_frame, _context), do: {:error, :malformed_frame}

  @doc """
  Split `"<node>/<agent>"` into its parts.

  Returns `:local` for a bare agent reference so a caller can tell a mesh
  route from an ordinary same-daemon dispatch without a second parse.
  """
  def split_address(value) when is_binary(value) do
    case String.split(value, "/", parts: 2) do
      [node, agent] ->
        node = String.trim(node)
        agent = String.trim(agent)

        if node == "" or agent == "", do: :error, else: {:ok, node, agent}

      [_agent] ->
        :local
    end
  end

  def split_address(_value), do: :error

  @doc """
  Resolve an agent reference a peer sent us: an exact id, or the exact name of
  a live agent.

  Names are matched exactly and only against non-archived agents. A fuzzy or
  archived match would route a cross-machine dispatch to an agent the sender
  did not mean, which is far worse than an error it can see.
  """
  def resolve_local_agent(reference) when is_binary(reference) do
    agents = Agents.list()

    cond do
      agent = Enum.find(agents, &(&1.id == reference)) ->
        {:ok, agent.id}

      agent = Enum.find(agents, &(&1[:name] == reference and &1[:archived] != true)) ->
        {:ok, agent.id}

      true ->
        {:error, {:unknown_agent, reference}}
    end
  end

  def resolve_local_agent(_reference), do: {:error, :unknown_agent}

  # The target must name this node. A mesh link is a peering, not a transit
  # route: forwarding on someone else's behalf would create exactly the
  # multi-hop relay the hop budget exists to bound.
  defp target_agent(target) do
    case split_address(target) do
      {:ok, node, agent} ->
        if node == Mesh.node_name(), do: {:ok, agent}, else: {:error, {:wrong_node, node}}

      :local ->
        {:ok, String.trim(target)}

      :error ->
        {:error, :invalid_target}
    end
  end

  defp message_text(text) when is_binary(text) do
    cond do
      String.trim(text) == "" -> {:error, :empty_text}
      byte_size(text) > @max_text_bytes -> {:error, :text_too_large}
      true -> {:ok, text}
    end
  end

  defp message_text(_text), do: {:error, :invalid_text}

  # The sender label the recipient sees. A peer that omits (or lies about) its
  # own name still produces a label rooted at the node the frame actually
  # arrived from, so `[from: ...]` can never credit a machine that is not on
  # the other end of this socket.
  defp origin(frame, node) do
    from = frame["from"]

    case split_address(from) do
      {:ok, _claimed_node, agent} -> node <> "/" <> agent
      :local -> node <> "/" <> String.trim(from)
      _ -> node
    end
  end

  # Hops are clamped on arrival. The budget is loop protection, so a peer must
  # not be able to refresh it by sending a larger number than this daemon
  # would ever hand out, and a negative value must still read as exhausted.
  defp hops(value) when is_integer(value), do: value |> max(0) |> min(@max_hops)

  defp hops(value) when is_binary(value) do
    case Integer.parse(value) do
      {hops, ""} -> hops(hops)
      _ -> @max_hops
    end
  end

  defp hops(_value), do: @max_hops
end
