defmodule Brood.Server.SubagentVisibilityTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Agents

  test "spawned agents are listed with their parent and promoted if the parent is deleted" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_id} = Agents.spawn(parent.id, "inspect this task")
    on_exit(fn -> Agents.delete(child_id) end)

    child = Enum.find(Agents.list(), &(&1.id == child_id))
    assert child.subagent
    assert child.parent_id == parent.id

    assert :ok = Agents.delete(parent.id)

    promoted = Enum.find(Agents.list(), &(&1.id == child_id))
    refute promoted.subagent
    assert is_nil(promoted.parent_id)
  end
end
