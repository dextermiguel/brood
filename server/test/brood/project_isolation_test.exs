defmodule Brood.Server.ProjectIsolationTest do
  # Strict project isolation: an agent sees and messages ONLY agents whose
  # project scope equals its own. Scope is a concrete project root; a legacy or
  # missing nil resolves to Paths.project_root() (the daemon root), so there is
  # no permissive "unscoped belongs to every scope" path any longer.
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Dispatch, Paths}

  setup do
    on_exit(fn -> Process.delete(:brood_agent_id) end)
    :ok
  end

  defp scoped_root(label) do
    root =
      System.tmp_dir!()
      |> Path.join("brood-iso-#{label}-#{System.unique_integer([:positive])}")
      |> Paths.normalize_root()

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  defp new_agent(opts) do
    {:ok, agent} = Agents.create(opts)
    on_exit(fn -> Agents.delete(agent.id) end)
    agent
  end

  # Simulate legacy on-disk data whose project_root is a stored nil.
  defp legacy_nil(id), do: :ok = AgentMetadata.update(id, %{project_root: nil})

  defp received?(target_id, from_id) do
    {:ok, %{messages: messages}} = Agents.snapshot(target_id)
    Enum.any?(messages, &(&1.role == "user" and &1.text =~ "[from: #{from_id}]"))
  end

  describe "Brood.agents/0 strict scope filtering" do
    test "same-root peers see each other; different roots are mutually invisible" do
      r = scoped_root("caller")
      caller = new_agent(project_root: r)
      same = new_agent(project_root: r)
      other = new_agent(project_root: scoped_root("other"))

      Process.put(:brood_agent_id, caller.id)
      ids = Enum.map(Brood.agents(), & &1.id)
      assert caller.id in ids
      assert same.id in ids
      refute other.id in ids

      Process.put(:brood_agent_id, other.id)
      other_ids = Enum.map(Brood.agents(), & &1.id)
      refute caller.id in other_ids
      refute same.id in other_ids
    end

    test "legacy nil metadata resolves to the daemon root and is visible only to a same-root caller" do
      daemon = Paths.project_root()
      caller = new_agent(project_root: daemon)
      legacy = new_agent(project_root: daemon)
      legacy_nil(legacy.id)
      assert AgentMetadata.load(legacy.id)[:project_root] == nil

      Process.put(:brood_agent_id, caller.id)
      assert legacy.id in Enum.map(Brood.agents(), & &1.id)

      other = new_agent(project_root: scoped_root("legacy-other"))
      Process.put(:brood_agent_id, other.id)
      refute legacy.id in Enum.map(Brood.agents(), & &1.id)
    end

    test "cross_project: true includes agents from other projects while still hiding archived by default" do
      r = scoped_root("xp-caller")
      caller = new_agent(project_root: r)
      other = new_agent(project_root: scoped_root("xp-other"))
      archived_other = new_agent(project_root: scoped_root("xp-archived"))
      {:ok, _} = Agents.update_metadata(archived_other.id, %{archived: true})

      Process.put(:brood_agent_id, caller.id)

      refute other.id in Enum.map(Brood.agents(), & &1.id)

      cross_ids = Enum.map(Brood.agents(cross_project: true), & &1.id)
      assert caller.id in cross_ids
      assert other.id in cross_ids
      refute archived_other.id in cross_ids

      all_ids = Enum.map(Brood.agents(cross_project: true, include_archived: true), & &1.id)
      assert archived_other.id in all_ids

      gathered = Brood.gather(all: {:agents, cross_project: true})
      assert {:ok, list} = gathered.all
      assert other.id in Enum.map(list, & &1.id)
    end
  end

  describe "Brood.send/3 strict cross-project enforcement" do
    test "same-root target delivers" do
      r = scoped_root("send-same")
      caller = new_agent(project_root: r)
      target = new_agent(project_root: r)
      Process.put(:brood_agent_id, caller.id)

      assert :ok = Brood.send(target.id, "in scope")
      assert received?(target.id, caller.id)
    end

    test "cross-project target is refused without enqueuing" do
      caller = new_agent(project_root: scoped_root("send-a"))
      target_root = scoped_root("send-b")
      target = new_agent(project_root: target_root)
      Process.put(:brood_agent_id, caller.id)

      assert {:error, {:out_of_scope, ^target_root}} = Brood.send(target.id, "blocked")
      refute received?(target.id, caller.id)
    end

    test "cross_project: true overrides the refusal and delivers" do
      caller = new_agent(project_root: scoped_root("ovr-a"))
      target = new_agent(project_root: scoped_root("ovr-b"))
      Process.put(:brood_agent_id, caller.id)

      assert :ok = Brood.send(target.id, "explicit", cross_project: true)
      assert received?(target.id, caller.id)
    end

    test "the redirect handoff path is gated by the same rule" do
      caller = new_agent(project_root: scoped_root("hand-a"))
      target_root = scoped_root("hand-b")
      target = new_agent(project_root: target_root)
      Process.put(:brood_agent_id, caller.id)

      assert {:error, {:out_of_scope, ^target_root}} =
               Brood.send(target.id, "hand off", redirect: true)
    end

    test "a daemon-root caller cannot reach a differently scoped target" do
      caller = new_agent(project_root: Paths.project_root())
      target_root = scoped_root("strict-b")
      target = new_agent(project_root: target_root)
      Process.put(:brood_agent_id, caller.id)

      assert {:error, {:out_of_scope, ^target_root}} = Brood.send(target.id, "blocked")
      refute received?(target.id, caller.id)
    end

    test "a legacy nil target resolves to the daemon root and a daemon-root caller reaches it" do
      caller = new_agent(project_root: Paths.project_root())
      target = new_agent(project_root: Paths.project_root())
      legacy_nil(target.id)
      Process.put(:brood_agent_id, caller.id)

      assert :ok = Brood.send(target.id, "same daemon root")
      assert received?(target.id, caller.id)
    end
  end

  describe "Agents.same_project?/2 and in_scope/2" do
    test "same_project? is equality on resolved roots; nil resolves to the daemon root" do
      daemon = Paths.project_root()

      assert Agents.same_project?(daemon, daemon)
      assert Agents.same_project?(nil, daemon)
      assert Agents.same_project?(nil, nil)
      refute Agents.same_project?(daemon, daemon <> "-other")
      refute Agents.same_project?(nil, daemon <> "-other")
    end

    test "in_scope keeps only same-root agents; a nil scope (human terminal) sees all" do
      root = scoped_root("exact")
      daemon = Paths.project_root()

      agents = [
        %{id: "a", project_root: root},
        %{id: "b", project_root: nil},
        %{id: "c", project_root: root <> "-other"}
      ]

      # A concrete scope different from the daemon root keeps only exact matches;
      # the nil-rooted "b" resolves to the daemon root and stays out.
      assert Enum.map(Agents.in_scope(agents, root), & &1.id) == ["a"]
      # The nil-rooted agent is visible only to the daemon-root scope.
      assert Enum.map(Agents.in_scope(agents, daemon), & &1.id) == ["b"]
      # A nil scope is the human terminal and sees the whole roster.
      assert Agents.in_scope(agents, nil) == agents
    end

    test "dispatch agents.list respects scope and show_all bypasses it" do
      root = scoped_root("dispatch")
      mine = new_agent(project_root: root)
      other = new_agent(project_root: scoped_root("dispatch-other"))

      %{agents: scoped} =
        Dispatch.handle(%{"type" => "request", "id" => 1, "method" => "agents.list"}, root)

      scoped_ids = Enum.map(scoped, & &1.id)
      assert mine.id in scoped_ids
      refute other.id in scoped_ids

      %{agents: all} =
        Dispatch.handle(
          %{
            "type" => "request",
            "id" => 2,
            "method" => "agents.list",
            "params" => %{"show_all" => true}
          },
          root
        )

      all_ids = Enum.map(all, & &1.id)
      assert mine.id in all_ids
      assert other.id in all_ids
    end
  end

  describe "creation persists a concrete root (no nil recurrence)" do
    test "a freshly created channel-owner agent has a concrete project_root" do
      {:ok, channel} = Agents.create(channel_owner: "telegram")
      on_exit(fn -> Agents.delete(channel.id) end)

      assert is_binary(channel.project_root)
      assert channel.project_root == Paths.project_root()
      assert AgentMetadata.load(channel.id)[:project_root] == Paths.project_root()
    end

    test "legacy nil metadata self-heals to the daemon root on ensure_project_root_marker" do
      agent = new_agent(project_root: Paths.project_root())
      legacy_nil(agent.id)
      assert AgentMetadata.load(agent.id)[:project_root] == nil

      assert :ok = AgentMetadata.ensure_project_root_marker(agent.id)
      assert AgentMetadata.load(agent.id)[:project_root] == Paths.project_root()
    end
  end
end
