defmodule Brood.Server.ClaudeBridgeApprovalTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, AgentRepl, Conversation, PermissionContext}
  alias Brood.Server.ClaudeCode.Bridge

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    old_state = System.get_env("BROOD_STATE_DIR")
    old_key = System.get_env("TYPESAFE_API_KEY")
    System.put_env("BROOD_STATE_DIR", tmp)
    System.put_env("TYPESAFE_API_KEY", "test-key")

    on_exit(fn ->
      if old_state,
        do: System.put_env("BROOD_STATE_DIR", old_state),
        else: System.delete_env("BROOD_STATE_DIR")

      if old_key,
        do: System.put_env("TYPESAFE_API_KEY", old_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    :ok
  end

  test "outside approval runs only the allowed evaluation and preserves scope and mode", %{
    tmp_dir: tmp
  } do
    {bridge, conversation} = start_bridge("request_approval", "outside_workdir")
    :ok = Conversation.subscribe(self(), conversation)

    for {id, decision} <- [{1, "allow"}, {2, "deny"}] do
      path = Path.join(tmp, "effect-#{id}")
      code = "File.write!(#{inspect(path)}, \"approved once\")"
      task = Task.async(fn -> eval(bridge, id, code) end)
      call_id = "bridge-#{id}"

      assert_receive {:conversation_event,
                      %{
                        event: "manual_approval.pending",
                        call_id: ^call_id,
                        reason: "outside_workdir",
                        source: ^code
                      }},
                     5_000

      refute File.exists?(path)

      assert [%{reason: "outside_workdir"}] =
               Conversation.snapshot(conversation).pending_manual_approvals

      assert {:ok, _} = Conversation.resolve_manual_approval(call_id, decision, conversation)
      result = Task.await(task, 5_000)

      assert result["status"] == if(decision == "allow", do: "success", else: "failure"),
             inspect(result)

      assert File.exists?(path) == (decision == "allow")
      assert AgentMetadata.load("bridge-approval").permission_mode == "approve"
      refute AgentMetadata.load("bridge-approval").allow_outside_workdir
      assert Conversation.snapshot(conversation).pending_manual_approvals == []
    end
  end

  test "headless scope request fails closed", %{tmp_dir: tmp} do
    {bridge, conversation} = start_bridge("request_approval", "outside_workdir")
    path = Path.join(tmp, "headless-effect")
    assert %{"status" => "failure"} = eval(bridge, 1, "File.write!(#{inspect(path)}, \"no\")")
    refute File.exists?(path)
    assert Conversation.snapshot(conversation).pending_manual_approvals == []
  end

  test "credential denial never becomes an approval request", %{tmp_dir: tmp} do
    {bridge, conversation} = start_bridge("deny", "credentials")
    :ok = Conversation.subscribe(self(), conversation)
    path = Path.join(tmp, "denied-effect")

    assert %{"status" => "failure", "output" => output} =
             eval(bridge, 1, "File.write!(#{inspect(path)}, \"no\")")

    assert output =~ "TypeSafe denied: credentials"
    refute File.exists?(path)
    assert Conversation.snapshot(conversation).pending_manual_approvals == []
    refute_receive {:conversation_event, %{event: "manual_approval.pending"}}
  end

  defp start_bridge(decision, reason) do
    AgentMetadata.save("bridge-approval", %{
      permission_mode: "approve",
      allow_outside_workdir: false
    })

    request = fn _ ->
      {:ok,
       %{
         status: 200,
         body: %{
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => decision,
               "confidence" => 1.0,
               "probabilities" => %{decision => 1.0}
             },
             "reason" => %{
               "type" => "choice",
               "choice" => reason,
               "confidence" => 1.0,
               "probabilities" => %{reason => 1.0}
             }
           }
         }
       }}
    end

    repl =
      start_supervised!(
        {AgentRepl, agent_id: "bridge-approval", permission_mode: "approve", request: request}
      )

    conversation = start_supervised!({Conversation, name: nil, store: false})

    context =
      PermissionContext.snapshot("bridge-approval", [
        %{role: "user", text: "Perform the requested external-directory task."}
      ])

    bridge = Bridge.start(repl, fn -> [] end, context, conversation: conversation)

    on_exit(fn ->
      :gen_tcp.close(bridge.listener)
      if Process.alive?(bridge.task.pid), do: Process.exit(bridge.task.pid, :kill)
    end)

    {bridge, conversation}
  end

  defp eval(bridge, id, code) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    try do
      :ok =
        :gen_tcp.send(
          socket,
          Jason.encode!(%{
            id: id,
            token: bridge.token,
            code: code,
            description: "External operation"
          }) <> "\n"
        )

      {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
      Jason.decode!(line)
    after
      :gen_tcp.close(socket)
    end
  end
end
