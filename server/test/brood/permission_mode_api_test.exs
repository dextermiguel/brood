defmodule Brood.Server.PermissionModeApiTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, Agents, Conversation, Dispatch}

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    previous_id = Process.get(:brood_agent_id)

    on_exit(fn ->
      Process.put(:brood_agent_id, previous_id)

      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "outside-workdir grant persists independently and is projected to live state" do
    {:ok, agent} = Agents.create()
    {:ok, peer} = Agents.create()
    refute AgentMetadata.load(agent.id).allow_outside_workdir
    _ = Agents.context(agent.id)
    conversation = :sys.get_state(Agents).agents[agent.id]
    mode = AgentMetadata.load(agent.id).permission_mode

    for value <- [true, false] do
      assert %{agent: updated} =
               Dispatch.handle(%{
                 "id" => "scope-toggle",
                 "method" => "agents.update",
                 "params" => %{
                   "agent_id" => agent.id,
                   "allow_outside_workdir" => value
                 }
               })

      assert updated.allow_outside_workdir == value
      assert AgentMetadata.load(agent.id).allow_outside_workdir == value
      assert AgentMetadata.load(agent.id).permission_mode == mode
      assert Conversation.snapshot(conversation).allow_outside_workdir == value
      refute AgentMetadata.load(peer.id).allow_outside_workdir
    end
  end

  @tag :tmp_dir
  test "outside-workdir grant rejects nonboolean updates without changing metadata" do
    {:ok, agent} = Agents.create()

    for invalid <- [nil, "true", 1, %{}] do
      result =
        Dispatch.handle(%{
          "id" => "scope-invalid",
          "method" => "agents.update",
          "params" => %{
            "agent_id" => agent.id,
            "allow_outside_workdir" => invalid
          }
        })

      refute match?(%{agent: _}, result)
      refute AgentMetadata.load(agent.id).allow_outside_workdir
    end
  end

  @tag :tmp_dir
  test "new child identities do not inherit a parent's outside-workdir grant" do
    {:ok, parent} = Agents.create()

    assert %{agent: _} =
             Dispatch.handle(%{
               "id" => "scope-parent",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => parent.id,
                 "allow_outside_workdir" => true
               }
             })

    assert {:ok, child} = Agents.create(parent_id: parent.id)
    refute AgentMetadata.load(child.id).allow_outside_workdir
    assert AgentMetadata.load(parent.id).allow_outside_workdir
  end

  @tag :tmp_dir
  test "Brood.set_permission_mode persists approve and agents.update persists allow_all" do
    {:ok, agent} = Agents.create()
    Process.put(:brood_agent_id, agent.id)

    assert Brood.permission_mode() == AgentMetadata.load(agent.id).permission_mode
    assert Brood.permission_mode() in Brood.Server.Permission.modes()

    assert {:ok, updated} = Brood.set_permission_mode("approve")
    assert updated.permission_mode == "approve"
    assert Brood.permission_mode() == "approve"
    assert AgentMetadata.load(agent.id).permission_mode == "approve"

    assert {:ok, manual} = Brood.set_permission_mode("manual")
    assert manual.permission_mode == "manual"
    assert Brood.permission_mode() == "manual"

    assert %{agent: via_slash} =
             Dispatch.handle(%{
               "id" => "perm-1",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => agent.id,
                 "permission_mode" => "allow_all"
               }
             })

    assert via_slash.permission_mode == "allow_all"
    assert Brood.permission_mode() == "allow_all"
    assert AgentMetadata.load(agent.id).permission_mode == "allow_all"
  end

  @tag :tmp_dir
  test "Brood.set_permission_mode can target a peer without changing the caller" do
    {:ok, self_agent} = Agents.create()
    Process.put(:brood_agent_id, self_agent.id)
    before = Brood.permission_mode()

    {:ok, peer} = Agents.create()
    assert peer.permission_mode != "approve"

    assert {:ok, updated} = Brood.set_permission_mode("approve", peer.id)
    assert updated.permission_mode == "approve"
    assert Brood.permission_mode(peer.id) == "approve"
    assert AgentMetadata.load(peer.id).permission_mode == "approve"

    assert Brood.permission_mode() == before
    assert AgentMetadata.load(self_agent.id).permission_mode == before
  end

  @tag :tmp_dir
  test "Brood.set_permission_mode rejects old and unknown mode names" do
    {:ok, agent} = Agents.create()
    Process.put(:brood_agent_id, agent.id)
    before = Brood.permission_mode()

    assert {:error, "invalid agent metadata"} = Brood.set_permission_mode("bogus")
    assert {:error, "invalid agent metadata"} = Brood.set_permission_mode("auto")

    assert {:error, "invalid agent metadata"} =
             Brood.set_permission_mode("dangerously_approve_all")

    assert {:error, "invalid agent metadata"} = Brood.set_permission_mode(:approve, agent.id)
    assert {:error, "invalid agent metadata"} = Brood.set_permission_mode("", agent.id)

    assert Brood.permission_mode() == before
    assert AgentMetadata.load(agent.id).permission_mode == before
  end

  @tag :tmp_dir
  test "a live REPL uses the new mode on the next eval" do
    previous_key = System.get_env("TYPESAFE_API_KEY")
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    on_exit(fn ->
      if previous_key,
        do: System.put_env("TYPESAFE_API_KEY", previous_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    Process.put(:brood_agent_id, agent.id)

    conversation = :sys.get_state(Agents).agents[agent.id]
    repl = Conversation.repl(conversation)

    path =
      Path.join(System.tmp_dir!(), "permission-mode-api-#{System.unique_integer([:positive])}")

    source = ~s{File.write!(#{inspect(path)}, "ran")}

    assert {:ok, _} = Brood.set_permission_mode("approve")
    assert Brood.permission_mode() == "approve"
    assert Conversation.snapshot(conversation).permission_mode == "approve"

    assert {:error, reason} =
             AgentRepl.eval(repl, source, fn _ -> :ok end,
               request: fn _ ->
                 {:ok,
                  %{
                    status: 200,
                    body: %{
                      "answers" => %{
                        "decision" => %{
                          "type" => "choice",
                          "choice" => "deny",
                          "confidence" => 0.9,
                          "probabilities" => %{"deny" => 0.9}
                        },
                        "reason" => %{
                          "type" => "choice",
                          "choice" => "unrelated",
                          "confidence" => 0.9,
                          "probabilities" => %{"unrelated" => 0.9}
                        }
                      }
                    }
                  }}
               end
             )

    assert reason =~ "rejected"
    refute File.exists?(path)

    assert {:ok, _} = Brood.set_permission_mode("allow_all")
    assert Brood.permission_mode() == "allow_all"
    assert Conversation.snapshot(conversation).permission_mode == "allow_all"

    assert {:ok, ":ok"} = AgentRepl.eval(repl, source)
    assert File.read!(path) == "ran"
  end
end
