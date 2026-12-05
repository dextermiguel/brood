defmodule Brood.Server.DirectoryScopeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Dispatch, Paths, WorktreeStats}

  setup do
    on_exit(fn -> Process.delete(:brood_agent_id) end)
    :ok
  end

  test "legacy metadata without a project root self-heals to the daemon root" do
    id = create_agent()

    legacy =
      AgentMetadata.load(id)
      |> Map.delete(:project_root)
      |> Map.new(fn {key, value} -> {to_string(key), value} end)

    File.write!(AgentMetadata.path(id), Jason.encode!(legacy) <> "\n")
    refute Map.has_key?(stored(id), "project_root")

    assert :ok = AgentMetadata.ensure_project_root_marker(id)
    assert stored(id)["project_root"] == Paths.project_root()
    assert AgentMetadata.load(id)[:project_root] == Paths.project_root()
  end

  test "a stored nil project root also self-heals to the daemon root" do
    id = create_agent(project_root: nil)
    assert stored(id)["project_root"] == nil

    assert :ok = AgentMetadata.ensure_project_root_marker(id)
    assert AgentMetadata.load(id)[:project_root] == Paths.project_root()
  end

  test "an existing project root survives the backfill" do
    id = create_agent(project_root: "/tmp/scoped-project")
    assert :ok = AgentMetadata.ensure_project_root_marker(id)
    assert AgentMetadata.load(id)[:project_root] == "/tmp/scoped-project"
  end

  test "normalize_root collapses spellings of the same directory" do
    root = Path.join(System.tmp_dir!(), "brood-scope-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "nested"))
    on_exit(fn -> File.rm_rf(root) end)

    normalized = Paths.normalize_root(root)

    assert Paths.normalize_root(root <> "/") == normalized
    assert Paths.normalize_root(Path.join(root, "nested/..")) == normalized
    assert Paths.normalize_root("  " <> root <> "  ") == normalized
    assert Paths.normalize_root("") == nil
    assert Paths.normalize_root(nil) == nil

    link = root <> "-link"
    File.rm(link)
    :ok = File.ln_s(root, link)
    on_exit(fn -> File.rm(link) end)
    assert Paths.normalize_root(Path.join(link, "nested")) == Path.join(normalized, "nested")
  end

  test "agent project root resolves from metadata, the process, then the daemon" do
    root = tmp_root("resolve")
    scoped = create_agent(project_root: root)
    unscoped = create_agent()

    assert Paths.agent_project_root(scoped) == root
    assert Paths.agent_project_root(unscoped) == Paths.project_root()
    assert Paths.agent_project_root(nil) == Paths.project_root()

    Process.put(:brood_agent_id, scoped)
    assert Paths.agent_project_root() == root
  end

  test "an agent whose recorded project root has vanished falls back to the daemon root" do
    root = tmp_root("vanishing")
    id = create_agent(project_root: root)
    File.rm_rf!(root)

    assert AgentMetadata.load(id)[:project_root] == root
    assert Paths.agent_project_root(id) == Paths.project_root()
  end

  test "in_scope keeps only same-root agents; nil resolves to the daemon root; a nil scope sees all" do
    daemon = Paths.project_root()

    agents = [
      %{id: "a", project_root: "/work/one"},
      %{id: "b", project_root: "/work/two"},
      %{id: "c", project_root: nil}
    ]

    # A concrete scope sees only its own root's agents. The nil-rooted "c"
    # resolves to the daemon root, so it does not leak into "/work/one".
    assert Enum.map(Agents.in_scope(agents, "/work/one"), & &1.id) == ["a"]
    assert Enum.map(Agents.in_scope(agents, "/work/two"), & &1.id) == ["b"]
    # The nil-rooted agent is visible only to the daemon-root scope.
    assert Enum.map(Agents.in_scope(agents, daemon), & &1.id) == ["c"]
    # A nil scope is the human terminal and sees the whole roster.
    assert Enum.map(Agents.in_scope(agents, nil), & &1.id) == ["a", "b", "c"]
  end

  test "two connections in different roots see different rosters unless they ask for all" do
    one = Path.join(System.tmp_dir!(), "brood-scope-one-#{System.unique_integer([:positive])}")
    two = Path.join(System.tmp_dir!(), "brood-scope-two-#{System.unique_integer([:positive])}")
    File.mkdir_p!(one)
    File.mkdir_p!(two)
    on_exit(fn -> Enum.each([one, two], &File.rm_rf/1) end)

    {:ok, first} = Agents.create(project_root: one)
    {:ok, second} = Agents.create(project_root: two)
    {:ok, legacy} = Agents.create()
    on_exit(fn -> Enum.each([first, second, legacy], &Agents.delete(&1.id)) end)

    assert AgentMetadata.load(first.id)[:project_root] == Paths.normalize_root(one)
    # An agent created without an explicit root now resolves to the daemon root.
    assert AgentMetadata.load(legacy.id)[:project_root] == Paths.project_root()

    scoped_one = list(Paths.normalize_root(one))
    assert first.id in scoped_one
    # The daemon-root agent belongs to the daemon scope, not this tmp root.
    refute legacy.id in scoped_one
    refute second.id in scoped_one

    scoped_two = list(Paths.normalize_root(two))
    assert second.id in scoped_two
    refute first.id in scoped_two

    all = list(Paths.normalize_root(one), %{"show_all" => true})
    assert first.id in all and second.id in all and legacy.id in all

    # A client that never reported a scope keeps the whole roster.
    unscoped = list(nil)
    assert first.id in unscoped and second.id in unscoped
  end

  test "agents.list answers with the scope it applied" do
    assert %{project_root: "/work/one", show_all: false} =
             Dispatch.handle(%{"id" => "l1", "method" => "agents.list"}, "/work/one")

    assert %{show_all: true} =
             Dispatch.handle(
               %{"id" => "l2", "method" => "agents.list", "params" => %{"show_all" => true}},
               "/work/one"
             )
  end

  test "terminal creation takes the connection scope and channel agents get a concrete root" do
    root =
      Path.join(System.tmp_dir!(), "brood-scope-create-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    assert %{agent: agent} =
             Dispatch.handle(
               %{"id" => "c1", "method" => "agents.create"},
               Paths.normalize_root(root)
             )

    on_exit(fn -> Agents.delete(agent.id) end)
    assert agent.project_root == Paths.normalize_root(root)
    assert AgentMetadata.load(agent.id)[:project_root] == Paths.normalize_root(root)

    {:ok, channel} = Agents.create(channel_owner: "telegram")
    on_exit(fn -> Agents.delete(channel.id) end)
    assert channel.project_root == Paths.project_root()
  end

  test "spawned subagents and created peers inherit their creator's root" do
    root = tmp_root("inherit")
    {:ok, parent} = Agents.create(project_root: root)
    on_exit(fn -> Agents.delete(parent.id) end)

    {:ok, child} = Agents.spawn(parent.id, "work on it", 4)
    on_exit(fn -> Agents.delete(child) end)
    assert AgentMetadata.load(child)[:project_root] == Paths.normalize_root(root)

    name = "peer-#{System.unique_integer([:positive])}"

    {:ok, peer} =
      Agents.spawn(parent.id, "default", "brief", 4,
        peer: true,
        name: name,
        description: "a peer"
      )

    on_exit(fn -> Agents.delete(peer) end)
    assert AgentMetadata.load(peer)[:project_root] == Paths.normalize_root(root)
  end

  test "shell, grep, and worktree capture follow the calling agent's root" do
    root = Path.join(System.tmp_dir!(), "brood-scope-repl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "sub"))
    File.write!(Path.join(root, "sub/needle.txt"), "unique-scope-token\n")
    on_exit(fn -> File.rm_rf(root) end)

    id = create_agent(project_root: Paths.normalize_root(root))
    Process.put(:brood_agent_id, id)

    {output, 0} = Brood.sh("pwd")
    assert String.trim(output) == Paths.normalize_root(root)

    {relative, 0} = Brood.sh("pwd", cd: "sub")
    assert String.trim(relative) == Path.join(Paths.normalize_root(root), "sub")

    assert {:ok, matches} = Brood.grep("unique-scope-token")
    assert Enum.any?(matches, &(&1.path =~ "needle.txt"))

    assert WorktreeStats.capture().root == Paths.normalize_root(root)

    Process.delete(:brood_agent_id)
    assert WorktreeStats.capture().root == Paths.project_root()
  end

  defp list(scope, params \\ %{}) do
    %{agents: agents} =
      Dispatch.handle(%{"id" => "list", "method" => "agents.list", "params" => params}, scope)

    Enum.map(agents, & &1.id)
  end

  defp stored(id), do: AgentMetadata.path(id) |> File.read!() |> Jason.decode!()

  defp tmp_root(label) do
    root =
      System.tmp_dir!()
      |> Path.join("brood-scope-#{label}-#{System.unique_integer([:positive])}")
      |> Paths.normalize_root()

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp create_agent(initial \\ []) do
    id = "scope-" <> Integer.to_string(System.unique_integer([:positive]))
    :ok = AgentMetadata.create(id, Map.new(initial))
    on_exit(fn -> File.rm_rf(Path.dirname(AgentMetadata.path(id))) end)
    id
  end
end
