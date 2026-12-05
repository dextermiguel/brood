defmodule Brood.Server.WebCancelBoundaryTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{Agents, Dispatch}

  test "conversation.cancel replies with a Jason-encodable conversation snapshot" do
    {:ok, agent} = Agents.create()
    on_exit(fn -> Agents.delete(agent.id) end)

    result =
      Dispatch.handle(%{
        "id" => "web-cancel",
        "method" => "conversation.cancel",
        "params" => %{"agent_id" => agent.id}
      })

    assert %{conversation: conversation} = result
    assert conversation.agent_id == agent.id
    assert conversation.status == "idle"

    encoded = Jason.encode!(result)
    assert {:ok, decoded} = Jason.decode(encoded)
    assert decoded["conversation"]["agent_id"] == agent.id
    assert decoded["conversation"]["status"] == "idle"
    refute Map.has_key?(decoded, "error")
  end

  test "conversation.cancel of an unknown agent replies with a Jason-encodable error" do
    result =
      Dispatch.handle(%{
        "id" => "web-cancel-missing",
        "method" => "conversation.cancel",
        "params" => %{"agent_id" => "AAAAAAAAAAAAAAAAAAAAAA"}
      })

    assert %{error: error} = result
    assert is_binary(error)

    encoded = Jason.encode!(result)
    assert {:ok, decoded} = Jason.decode(encoded)
    assert is_binary(decoded["error"])
  end
end
