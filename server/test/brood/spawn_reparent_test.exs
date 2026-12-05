defmodule Brood.Server.SpawnReparentTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Paths}

  test "spawn without peer is a child of the caller" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_id} = Agents.spawn(parent.id, "inspect this task")
    on_exit(fn -> Agents.delete(child_id) end)

    metadata = AgentMetadata.load(child_id)
    assert metadata.parent_id == parent.id
    assert metadata.subagent == true

    child = Enum.find(Agents.list(), &(&1.id == child_id))
    assert child.parent_id == parent.id
    assert child.subagent
    assert child.role == "subagent"

    assert %{parent: parent_id, nudged: false} = :sys.get_state(Agents).monitors[child_id]
    assert parent_id == parent.id

    {:ok, snapshot} = Agents.snapshot(child_id)
    assert Enum.any?(snapshot.messages, &(&1[:text] =~ "inspect this task"))
  end

  test "spawn peer: true names an independent peer and delivers the brief" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    name = "lane-308610"

    assert {:ok, peer_id} =
             Agents.spawn(parent.id, "default", "own the payments lane", 4,
               peer: true,
               name: name,
               description: "Owns the payments service"
             )

    on_exit(fn -> Agents.delete(peer_id) end)

    metadata = AgentMetadata.load(peer_id)
    assert is_nil(metadata.parent_id)
    refute metadata.subagent
    assert metadata.name == name
    assert metadata.description == "Owns the payments service"

    peer = Enum.find(Agents.list(), &(&1.id == peer_id))
    assert is_nil(peer.parent_id)
    refute peer.subagent
    assert peer.role == "agent"
    assert peer.name == name

    assert :sys.get_state(Agents).monitors[peer_id] == nil

    {:ok, snapshot} = Agents.snapshot(peer_id)
    assert Enum.any?(snapshot.messages, &(&1[:text] =~ "own the payments lane"))
  end

  test "spawn peer: true without name or description fails closed" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    before_ids = MapSet.new(Enum.map(Agents.list(), & &1.id))

    assert {:error, "name and description are required"} =
             Agents.spawn(parent.id, "default", "brief", 0, peer: true)

    assert {:error, "name and description are required"} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               name: "only-name-308674"
             )

    assert {:error, "name and description are required"} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               description: "only a description"
             )

    assert {:error, "name and description are required"} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               name: "   ",
               description: "blank name"
             )

    assert MapSet.new(Enum.map(Agents.list(), & &1.id)) == before_ids
  end

  test "spawn peer: true rejects a colliding name" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    name = "taken-308738"

    assert {:ok, first} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               name: name,
               description: "first owner"
             )

    on_exit(fn -> Agents.delete(first) end)

    before_ids = MapSet.new(Enum.map(Agents.list(), & &1.id))

    assert {:error, "agent name already exists"} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               name: name,
               description: "second owner"
             )

    assert MapSet.new(Enum.map(Agents.list(), & &1.id)) == before_ids
  end

  test "Brood.spawn default and peer: true wrap the same lineage rules" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, parent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    child = Brood.spawn("child brief")
    assert is_binary(child)
    on_exit(fn -> Agents.delete(child) end)
    assert AgentMetadata.load(child).parent_id == parent.id
    assert AgentMetadata.load(child).subagent == true

    name = "brood-peer-308802"
    peer = Brood.spawn("peer brief", peer: true, name: name, description: "a durable lane")
    assert is_binary(peer)
    on_exit(fn -> Agents.delete(peer) end)
    assert is_nil(AgentMetadata.load(peer).parent_id)
    refute AgentMetadata.load(peer).subagent
    assert AgentMetadata.load(peer).name == name

    assert {:error, "name and description are required"} = Brood.spawn("x", peer: true)
  end

  test "child spawn with name: sets roster identity and stays a subagent" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    name = "clear-implementer-3672-" <> Integer.to_string(System.unique_integer([:positive]))

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "implementer", "implement the scoped change", 0,
               name: name,
               description: "Implements the TUI composer"
             )

    on_exit(fn -> Agents.delete(child_id) end)

    metadata = AgentMetadata.load(child_id)
    assert metadata.parent_id == parent.id
    assert metadata.subagent == true
    assert metadata.name == name
    assert metadata.description == "Implements the TUI composer"

    child = Enum.find(Agents.list(), &(&1.id == child_id))
    assert child.parent_id == parent.id
    assert child.subagent
    assert child.role == "subagent"
    assert child.name == name

    assert %{parent: parent_id, nudged: false} = :sys.get_state(Agents).monitors[child_id]
    assert parent_id == parent.id
  end

  test "child spawn without name: keeps template identity" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, unnamed} = Agents.spawn(parent.id, "default", "unnamed child", 0, [])
    on_exit(fn -> Agents.delete(unnamed) end)

    unnamed_meta = AgentMetadata.load(unnamed)
    assert unnamed_meta.parent_id == parent.id
    assert unnamed_meta.subagent == true
    assert unnamed_meta.name == ""

    assert {:ok, templated} = Agents.spawn(parent.id, "implementer", "templated child", 0, [])
    on_exit(fn -> Agents.delete(templated) end)

    templated_meta = AgentMetadata.load(templated)
    assert templated_meta.parent_id == parent.id
    assert templated_meta.subagent == true
    assert templated_meta.name == "implementer"
  end

  test "child spawn name: without description: keeps the template description" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    name = "named-only-3672-" <> Integer.to_string(System.unique_integer([:positive]))

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "implementer", "named without description", 0, name: name)

    on_exit(fn -> Agents.delete(child_id) end)

    metadata = AgentMetadata.load(child_id)
    assert metadata.name == name
    assert metadata.description == "Implements a scoped change and verifies it with tests."
    assert metadata.parent_id == parent.id
    assert metadata.subagent == true
  end

  test "child spawn name collision fails closed" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    name = "taken-child-3672-" <> Integer.to_string(System.unique_integer([:positive]))

    assert {:ok, first} =
             Agents.spawn(parent.id, "default", "first named child", 0,
               name: name,
               description: "first child"
             )

    on_exit(fn -> Agents.delete(first) end)

    before_ids = MapSet.new(Enum.map(Agents.list(), & &1.id))

    assert {:error, "agent name already exists"} =
             Agents.spawn(parent.id, "default", "second named child", 0,
               name: name,
               description: "second child"
             )

    assert {:error, "agent name already exists"} =
             Agents.spawn(parent.id, "default", "peer colliding with child", 0,
               peer: true,
               name: name,
               description: "peer collision"
             )

    assert MapSet.new(Enum.map(Agents.list(), & &1.id)) == before_ids
  end

  test "child spawn description: without name: fails closed" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    before_ids = MapSet.new(Enum.map(Agents.list(), & &1.id))

    assert {:error, "name is required when description is set"} =
             Agents.spawn(parent.id, "default", "brief", 0, description: "orphan description")

    assert MapSet.new(Enum.map(Agents.list(), & &1.id)) == before_ids
  end

  test "Brood.spawn accepts name: without peer: true" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, parent.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    name = "brood-child-3672-" <> Integer.to_string(System.unique_integer([:positive]))

    child =
      Brood.spawn("implementer", "named implementer brief",
        name: name,
        description: "Named implementer child"
      )

    assert is_binary(child)
    on_exit(fn -> Agents.delete(child) end)

    metadata = AgentMetadata.load(child)
    assert metadata.parent_id == parent.id
    assert metadata.subagent == true
    assert metadata.name == name
    assert metadata.description == "Named implementer child"
    refute metadata[:peer]
  end

  test "create is not a public happy-path constructor" do
    refute function_exported?(Brood, :create, 3)
    refute function_exported?(Brood, :create, 4)
    refute function_exported?(Brood.Server.Agents, :create_agent, 5)
    refute function_exported?(Brood.Server.Agents, :create_agent, 6)
  end

  test "reparent adopts under a new parent and moves the report monitor" do
    {:ok, original} = Agents.create()
    {:ok, adopter} = Agents.create()
    on_exit(fn -> Agents.delete(original.id) end)
    on_exit(fn -> Agents.delete(adopter.id) end)

    assert {:ok, child_id} = Agents.spawn(original.id, "report when done")
    on_exit(fn -> Agents.delete(child_id) end)

    assert %{parent: original_id} = :sys.get_state(Agents).monitors[child_id]
    assert original_id == original.id

    assert {:ok, snapshot} = Agents.reparent(original.id, child_id, adopter.id)
    assert snapshot.id == child_id
    assert snapshot.parent_id == adopter.id
    assert snapshot.subagent == true

    metadata = AgentMetadata.load(child_id)
    assert metadata.parent_id == adopter.id
    assert metadata.subagent == true

    listed = Enum.find(Agents.list(), &(&1.id == child_id))
    assert listed.parent_id == adopter.id
    assert listed.subagent

    assert %{parent: adopter_id, nudged: false} = :sys.get_state(Agents).monitors[child_id]
    assert adopter_id == adopter.id

    :ok = Agents.send(child_id, adopter.id, "done: findings attached", 0)
    assert :sys.get_state(Agents).monitors[child_id] == nil
  end

  test "Brood.reparent/1 adopts under the caller and /2 can detach to a peer" do
    {:ok, caller} = Agents.create()
    {:ok, other} = Agents.create()
    on_exit(fn -> Agents.delete(caller.id) end)
    on_exit(fn -> Agents.delete(other.id) end)

    assert {:ok, child_id} = Agents.spawn(other.id, "will be adopted")
    on_exit(fn -> Agents.delete(child_id) end)

    previous = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, caller.id)
    on_exit(fn -> Process.put(:brood_agent_id, previous) end)

    assert {:ok, adopted} = Brood.reparent(child_id)
    assert adopted.parent_id == caller.id
    assert adopted.subagent
    assert %{parent: caller_id} = :sys.get_state(Agents).monitors[child_id]
    assert caller_id == caller.id

    assert {:ok, detached} = Brood.reparent(child_id, nil)
    assert is_nil(detached.parent_id)
    refute detached.subagent
    assert :sys.get_state(Agents).monitors[child_id] == nil
  end

  test "reparent rejects self, cycles, unknown, archived, and channel-owned agents" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_id} = Agents.spawn(parent.id, "mid")
    on_exit(fn -> Agents.delete(child_id) end)

    assert {:ok, grandchild_id} = Agents.spawn(child_id, "leaf")
    on_exit(fn -> Agents.delete(grandchild_id) end)

    assert {:error, "cannot reparent an agent to itself"} =
             Agents.reparent(parent.id, child_id, child_id)

    assert {:error, "reparent would create a cycle"} =
             Agents.reparent(parent.id, parent.id, grandchild_id)

    assert {:error, "unknown agent"} =
             Agents.reparent(parent.id, "NoSuchAgent0001", parent.id)

    {:ok, archived} = Agents.create()
    on_exit(fn -> Agents.delete(archived.id) end)
    assert {:ok, _} = Agents.update_metadata(archived.id, %{archived: true})

    assert {:error, "agent is archived"} =
             Agents.reparent(parent.id, archived.id, parent.id)

    {:ok, channel} = Agents.create(channel_owner: "telegram")
    on_exit(fn -> Agents.delete(channel.id) end)

    assert {:error, "cannot reparent a channel-owned agent"} =
             Agents.reparent(parent.id, channel.id, parent.id)

    assert {:error, "cannot parent under a channel-owned agent"} =
             Agents.reparent(parent.id, child_id, channel.id)
  end

  test "reparent refuses a cross-project move unless opted in" do
    {:ok, here} = Agents.create(project_root: "/tmp/brood-reparent-here")
    {:ok, there} = Agents.create(project_root: "/tmp/brood-reparent-there")
    on_exit(fn -> Agents.delete(here.id) end)
    on_exit(fn -> Agents.delete(there.id) end)

    assert {:ok, orphan_id} = Agents.spawn(there.id, "other project")
    on_exit(fn -> Agents.delete(orphan_id) end)

    assert {:error, {:out_of_scope, "/tmp/brood-reparent-there"}} =
             Agents.reparent(here.id, orphan_id, here.id)

    assert AgentMetadata.load(orphan_id).parent_id == there.id

    assert {:ok, moved} = Agents.reparent(here.id, orphan_id, here.id, cross_project: true)
    assert moved.parent_id == here.id
  end

  test "reparent enforces strict scope even for a daemon-root (formerly unscoped) caller" do
    # An agent created without an explicit root resolves to the daemon root, so
    # it is a concrete scope like any other - not a permissive wildcard.
    {:ok, daemon_caller} = Agents.create()
    {:ok, scoped_src} = Agents.create(project_root: "/tmp/brood-reparent-strict-a")
    on_exit(fn -> Agents.delete(daemon_caller.id) end)
    on_exit(fn -> Agents.delete(scoped_src.id) end)

    assert AgentMetadata.load(daemon_caller.id).project_root == Paths.project_root()

    assert {:ok, scoped_child} = Agents.spawn(scoped_src.id, "born scoped")
    on_exit(fn -> Agents.delete(scoped_child) end)

    # Daemon root and the /tmp scope are distinct roots, so the move is refused.
    assert {:error, {:out_of_scope, "/tmp/brood-reparent-strict-a"}} =
             Agents.reparent(daemon_caller.id, scoped_child, daemon_caller.id)

    assert AgentMetadata.load(scoped_child).parent_id == scoped_src.id

    # The explicit widen still overrides.
    assert {:ok, moved} =
             Agents.reparent(daemon_caller.id, scoped_child, daemon_caller.id,
               cross_project: true
             )

    assert moved.parent_id == daemon_caller.id
  end
end
