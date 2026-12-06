defmodule Brood.Server.OrchestratorModeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{
    AgentMetadata,
    AgentRepl,
    Agents,
    Conversation,
    ConversationRead,
    Dispatch,
    Prompt
  }

  alias Brood.Server.Provider.Router
  alias Brood.Server.Prompt.Files

  setup %{tmp_dir: tmp} do
    System.put_env("BROOD_STATE_DIR", tmp)
    previous_id = Process.get(:brood_agent_id)
    previous_inference = Application.get_env(:brood_server, :default_inference)

    on_exit(fn ->
      Process.put(:brood_agent_id, previous_id)

      if is_nil(previous_inference) do
        Application.delete_env(:brood_server, :default_inference)
      else
        Application.put_env(:brood_server, :default_inference, previous_inference)
      end

      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    :ok
  end

  @tag :tmp_dir
  test "orchestrator flag persists per conversation, projects to live and dormant snapshots, and isolates peers" do
    {:ok, agent} = Agents.create()
    {:ok, peer} = Agents.create()
    refute AgentMetadata.load(agent.id).orchestrator

    # Dormant toggle before conversation wakes
    assert %{agent: dormant_on} =
             Dispatch.handle(%{
               "id" => "orch-dormant-on",
               "method" => "agents.update",
               "params" => %{"agent_id" => agent.id, "orchestrator" => true}
             })

    assert dormant_on.orchestrator == true
    assert AgentMetadata.load(agent.id).orchestrator == true
    assert ConversationRead.dormant(agent.id).orchestrator == true
    refute AgentMetadata.load(peer.id).orchestrator

    # Wake the live conversation and toggle off then on again
    _ = Agents.context(agent.id)
    conversation = :sys.get_state(Agents).agents[agent.id]
    assert Conversation.snapshot(conversation).orchestrator == true

    for value <- [false, true] do
      assert %{agent: updated} =
               Dispatch.handle(%{
                 "id" => "orch-toggle",
                 "method" => "agents.update",
                 "params" => %{"agent_id" => agent.id, "orchestrator" => value}
               })

      assert updated.orchestrator == value
      assert AgentMetadata.load(agent.id).orchestrator == value
      assert Conversation.snapshot(conversation).orchestrator == value
      assert ConversationRead.dormant(agent.id).orchestrator == value
      refute AgentMetadata.load(peer.id).orchestrator
    end
  end

  @tag :tmp_dir
  test "orchestrator flag rejects non-boolean values on update and create" do
    {:ok, agent} = Agents.create()

    for invalid <- [nil, "true", 1, %{}] do
      result =
        Dispatch.handle(%{
          "id" => "orch-invalid",
          "method" => "agents.update",
          "params" => %{"agent_id" => agent.id, "orchestrator" => invalid}
        })

      refute match?(%{agent: _}, result)
      refute AgentMetadata.load(agent.id).orchestrator
    end

    for invalid <- ["true", 1, %{}] do
      result =
        Dispatch.handle(%{
          "id" => "orch-create-invalid",
          "method" => "agents.create",
          "params" => %{"orchestrator" => invalid}
        })

      assert %{error: _} = result
    end
  end

  @tag :tmp_dir
  test "agents.create accepts orchestrator: true for a blank terminal toggle" do
    assert %{agent: agent, conversation: conversation} =
             Dispatch.handle(%{
               "id" => "orch-create",
               "method" => "agents.create",
               "params" => %{"orchestrator" => true}
             })

    assert agent.orchestrator == true
    assert conversation.orchestrator == true
    assert AgentMetadata.load(agent.id).orchestrator == true

    # A subsequent plain agents.create must not inherit orchestrator mode.
    assert %{agent: plain, conversation: plain_conv} =
             Dispatch.handle(%{
               "id" => "plain-create",
               "method" => "agents.create"
             })

    refute plain.orchestrator
    refute plain_conv.orchestrator
    refute AgentMetadata.load(plain.id).orchestrator
  end

  @tag :tmp_dir
  test "spawned subagents do not inherit orchestrator mode from an orchestrator parent" do
    Application.put_env(:brood_server, :default_inference, fn _messages, _settings ->
      {:ok, %{text: "done"}}
    end)

    :ok = Brood.Server.Template.ensure_builtins()
    {:ok, parent} = Agents.create(orchestrator: true)
    assert AgentMetadata.load(parent.id).orchestrator == true

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "researcher", "inspect files", 0, name: "sub-r")

    on_exit(fn -> Agents.delete(child_id) end)

    refute AgentMetadata.load(child_id).orchestrator
    child_summary = Enum.find(Agents.list(), &(&1.id == child_id))
    refute child_summary.orchestrator
    assert AgentMetadata.load(parent.id).orchestrator == true
  end

  @tag :tmp_dir
  test "toggling orchestrator mode updates live Conversation inference settings immediately" do
    test_pid = self()

    Application.put_env(:brood_server, :default_inference, fn _messages, settings ->
      send(test_pid, {:inferred, settings.orchestrator})
      {:ok, %{text: "ok"}}
    end)

    {:ok, agent} = Agents.create()
    _ = Agents.context(agent.id)
    conv = :sys.get_state(Agents).agents[agent.id]

    {:ok, _} = Conversation.submit("first", conv)
    assert_receive {:inferred, false}, 2_000
    assert_until_idle(conv)

    assert %{agent: %{orchestrator: true}} =
             Dispatch.handle(%{
               "id" => "orch-live-on",
               "method" => "agents.update",
               "params" => %{"agent_id" => agent.id, "orchestrator" => true}
             })

    {:ok, _} = Conversation.submit("second", conv)
    assert_receive {:inferred, true}, 2_000
    assert_until_idle(conv)

    assert %{agent: %{orchestrator: false}} =
             Dispatch.handle(%{
               "id" => "orch-live-off",
               "method" => "agents.update",
               "params" => %{"agent_id" => agent.id, "orchestrator" => false}
             })

    {:ok, _} = Conversation.submit("third", conv)
    assert_receive {:inferred, false}, 2_000
  end

  @tag :tmp_dir
  test "runtime_context reflects agent metadata orchestrator state when toggled" do
    {:ok, agent} = Agents.create()
    guidance = String.trim(Files.read("orchestrator.md"))

    refute Prompt.runtime_context(agent_id: agent.id, agents: [], todos: []) =~ guidance

    assert %{agent: _} =
             Dispatch.handle(%{
               "id" => "orch-prompt-on",
               "method" => "agents.update",
               "params" => %{"agent_id" => agent.id, "orchestrator" => true}
             })

    assert Prompt.runtime_context(agent_id: agent.id, agents: [], todos: []) =~ guidance

    assert %{agent: _} =
             Dispatch.handle(%{
               "id" => "orch-prompt-off",
               "method" => "agents.update",
               "params" => %{"agent_id" => agent.id, "orchestrator" => false}
             })

    refute Prompt.runtime_context(agent_id: agent.id, agents: [], todos: []) =~ guidance
  end

  @tag :tmp_dir
  test "peer spawn and default template spawn do not inherit orchestrator mode, while fork preserves it" do
    Application.put_env(:brood_server, :default_inference, fn _messages, _settings ->
      {:ok, %{text: "done"}}
    end)

    {:ok, parent} = Agents.create(orchestrator: true)
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, peer_id} =
             Agents.spawn(parent.id, "default", "own a lane", 0,
               peer: true,
               name: "orch-peer-#{System.unique_integer([:positive])}",
               description: "Owns the test lane"
             )

    on_exit(fn -> Agents.delete(peer_id) end)
    refute AgentMetadata.load(peer_id).orchestrator

    assert {:ok, default_child_id} = Agents.spawn(parent.id, "default", "do work", 0, [])
    on_exit(fn -> Agents.delete(default_child_id) end)
    refute AgentMetadata.load(default_child_id).orchestrator

    assert {:ok, %{agent: forked, conversation: forked_conv}} = Agents.fork(parent.id, 0)
    on_exit(fn -> Agents.delete(forked.id) end)
    assert forked.orchestrator == true
    assert forked_conv.orchestrator == true
    assert AgentMetadata.load(forked.id).orchestrator == true
  end

  @tag :tmp_dir
  test "Router.complete delivers orchestrator runtime guidance to the provider only when enabled" do
    previous_key = System.get_env("ANTHROPIC_API_KEY")
    System.put_env("ANTHROPIC_API_KEY", "test-key")

    on_exit(fn ->
      if previous_key,
        do: System.put_env("ANTHROPIC_API_KEY", previous_key),
        else: System.delete_env("ANTHROPIC_API_KEY")
    end)

    parent = self()
    guidance = String.trim(Files.read("orchestrator.md"))

    sse =
      Enum.join(
        [
          "event: message_start\ndata: " <>
            Jason.encode!(%{type: "message_start", message: %{usage: %{input_tokens: 10}}}),
          "event: content_block_start\ndata: " <>
            Jason.encode!(%{
              type: "content_block_start",
              index: 0,
              content_block: %{type: "text", text: ""}
            }),
          "event: content_block_delta\ndata: " <>
            Jason.encode!(%{
              type: "content_block_delta",
              index: 0,
              delta: %{type: "text_delta", text: "ok"}
            }),
          "event: content_block_stop\ndata: " <>
            Jason.encode!(%{type: "content_block_stop", index: 0}),
          "event: message_delta\ndata: " <>
            Jason.encode!(%{
              type: "message_delta",
              delta: %{stop_reason: "end_turn"},
              usage: %{output_tokens: 1}
            }),
          "event: message_stop\ndata: " <> Jason.encode!(%{type: "message_stop"})
        ],
        "\n\n"
      ) <> "\n\n"

    transport = fn request ->
      send(parent, {:provider_request, request})
      request[:into].({:data, sse}, {nil, nil})
      {:ok, %{status: 200}}
    end

    {:ok, repl} = AgentRepl.start_link([])
    on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)

    call_router = fn enabled ->
      assert {:ok, %{text: "ok"}} =
               Router.complete(
                 "anthropic",
                 [%{role: "user", text: "refactor the parser"}],
                 repl,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 request: transport,
                 provider: "anthropic",
                 model: "claude-sonnet-5",
                 inject_runtime_context: true,
                 orchestrator: enabled,
                 agents: [],
                 todos: []
               )

      assert_receive {:provider_request, req}, 2_000
      req
    end

    req_off = call_router.(false)
    req_on = call_router.(true)

    # Provider system prompt stays identical when toggling orchestrator mode.
    assert req_off[:json][:system] == req_on[:json][:system]

    extract_texts = fn req ->
      req[:json][:messages]
      |> Enum.flat_map(fn msg ->
        case msg[:content] || msg["content"] do
          blocks when is_list(blocks) -> Enum.map(blocks, &(&1[:text] || &1["text"] || ""))
          text when is_binary(text) -> [text]
          _ -> []
        end
      end)
    end

    off_texts = extract_texts.(req_off)
    on_texts = extract_texts.(req_on)
    off_joined = Enum.join(off_texts, "\n")
    on_joined = Enum.join(on_texts, "\n")

    refute off_joined =~ "Mode: orchestrator"
    refute off_joined =~ guidance
    assert Enum.at(on_texts, -2) =~ "Mode: orchestrator"
    assert Enum.at(on_texts, -2) =~ guidance
    assert List.last(on_texts) == "refactor the parser"
    assert on_joined =~ guidance
  end

  defp assert_until_idle(conv, attempts \\ 50)

  defp assert_until_idle(_conv, 0), do: flunk("conversation did not return to idle")

  defp assert_until_idle(conv, attempts) do
    if Conversation.snapshot(conv).status == "idle" do
      :ok
    else
      Process.sleep(20)
      assert_until_idle(conv, attempts - 1)
    end
  end
end
