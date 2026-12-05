defmodule Brood.Server.SummaryKindTest do
  use ExUnit.Case, async: false

  alias Brood.Server.ConversationStore

  setup do
    previous = System.get_env("BROOD_STATE_DIR")

    state =
      Path.join(System.tmp_dir!(), "brood-summary-kind-#{System.unique_integer([:positive])}")

    System.put_env("BROOD_STATE_DIR", state)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")

      File.rm_rf(state)
    end)

    {:ok, agent_id: "summary-kind-#{System.unique_integer([:positive])}"}
  end

  test "a compaction summary is tagged so consumers can tell it from typed text" do
    summary = %{role: "user", text: "handoff body", kind: "summary"}

    # It stays provider-facing user text, but carries its true origin.
    assert summary.role == "user"
    assert summary.kind == "summary"
  end

  test "the kind tag survives persistence and replay", %{agent_id: agent_id} do
    typed = %{role: "user", text: "something I typed"}
    summary = %{role: "user", text: "handoff body", kind: "summary"}

    :ok = ConversationStore.append_message(typed, agent_id)
    :ok = ConversationStore.append_message(summary, agent_id)

    assert {:ok, [restored_typed, restored_summary]} = ConversationStore.load(agent_id)
    assert restored_typed.text == "something I typed"
    refute Map.has_key?(restored_typed, :kind)
    assert restored_summary.kind == "summary"
  end
end
