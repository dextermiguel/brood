defmodule Brood.Server.PermissionContextTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, PermissionContext}

  setup do
    previous_key = System.get_env("TYPESAFE_API_KEY")
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    on_exit(fn ->
      if previous_key,
        do: System.put_env("TYPESAFE_API_KEY", previous_key),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    :ok
  end

  test "projection excludes local audit data and keeps the newest bounded transcript" do
    messages =
      Enum.map(1..21, &%{role: "user", text: "request-#{&1}"}) ++
        [
          %{
            role: "tool",
            code: "File.read!(\"mix.exs\")",
            output: "secret tool output",
            description: "Reading project manifest",
            status: "success"
          },
          %{role: "reasoning", text: "private reasoning"},
          %{role: "assistant", text: "plan"},
          %{role: "system", text: "system instruction"}
        ]

    projection = PermissionContext.project(messages)

    assert length(projection) == 20
    assert Enum.all?(projection, &(&1["role"] in ["user", "assistant", "tool"]))

    tool = Enum.find(projection, &(&1["role"] == "tool"))
    assert tool["code"] == "File.read!(\"mix.exs\")"
    assert tool["description"] == "Reading project manifest"
    assert tool["status"] == "success"
    refute Map.has_key?(tool, "output")
    refute Enum.any?(projection, &String.contains?(&1["text"] || "", "secret"))
    refute Enum.any?(projection, &String.contains?(&1["text"] || "", "reasoning"))
    refute Enum.any?(projection, &String.contains?(&1["text"] || "", "system"))
    assert List.last(projection) == %{"role" => "assistant", "text" => "plan"}

    long =
      Enum.map(1..20, fn index ->
        %{role: "user", text: String.duplicate(Integer.to_string(index), 4_096)}
      end)
      |> PermissionContext.project()

    assert Enum.all?(long, &(String.length(&1["text"]) <= 4_096))
    assert Enum.sum(Enum.map(long, &String.length(&1["text"]))) <= 24_000
  end

  test "snapshot ownership is validated before TypeSafe runs" do
    parent = self()

    request = fn request ->
      send(parent, {:typesafe_conversation, request[:json][:state].conversation})

      {:ok,
       %{
         status: 200,
         body: %{
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => "approve",
               "confidence" => 0.9,
               "probabilities" => %{"approve" => 0.9}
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

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "context-owner",
        permission_mode: "approve",
        request: request
      )

    on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)

    snapshot = PermissionContext.snapshot("context-owner", [%{role: "user", text: "inspect it"}])

    source = ~S|File.write!("/tmp/context-owner", "x")|

    assert {:ok, ":ok"} =
             AgentRepl.eval(repl, source, fn _ -> :ok end, authorization_context: snapshot)

    assert_receive {:typesafe_conversation, [%{"role" => "user", "text" => "inspect it"}]}

    other_owner =
      PermissionContext.snapshot("different-agent", [%{role: "user", text: "inspect it"}])

    assert {:error, reason} =
             AgentRepl.eval(repl, source, fn _ -> :ok end, authorization_context: other_owner)

    assert reason =~ "invalid_authorization_context"
    refute_received {:typesafe_conversation, _}
  end

  test "TypeSafe receives only the projected conversation" do
    parent = self()

    request = fn request ->
      send(parent, {:typesafe_state, request[:json][:state]})

      {:ok,
       %{
         status: 200,
         body: %{
           "answers" => %{
             "decision" => %{
               "type" => "choice",
               "choice" => "approve",
               "confidence" => 0.9,
               "probabilities" => %{"approve" => 0.9}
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

    snapshot =
      PermissionContext.snapshot("context-owner", [
        %{role: "user", text: "Inspect the project."},
        %{role: "tool", output: "secret tool output", status: "success"},
        %{role: "reasoning", text: "private reasoning"}
      ])

    assert {:allow, _} =
             Brood.Server.Permission.authorize(
               ~S|File.write!("/tmp/projected", "x")|,
               "approve",
               agent_id: "context-owner",
               authorization_context: snapshot,
               request: request
             )

    assert_receive {:typesafe_state, state}

    assert state.conversation == [
             %{"role" => "user", "text" => "Inspect the project."},
             %{"role" => "tool", "status" => "success"}
           ]

    refute inspect(state.conversation) =~ "secret tool output"
  end
end
