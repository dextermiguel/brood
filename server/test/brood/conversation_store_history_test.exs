defmodule Brood.Server.ConversationStoreHistoryTest do
  use ExUnit.Case, async: false
  alias Brood.Server.ConversationStore, as: Store

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    prior = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if prior,
        do: System.put_env("BROOD_STATE_DIR", prior),
        else: System.delete_env("BROOD_STATE_DIR")
    end)

    :ok
  end

  @id "history"
  defp write(rows), do: Enum.each(rows, fn row -> :ok = Store.append_message(row, @id) end)
  defp row(at), do: %{role: "user", text: "again", at: at}

  defp boundary(n) do
    [
      %{role: "user", kind: "summary", text: "summary", at: n},
      %{role: "system", kind: "compaction", text: "compacted", at: n}
    ]
  end

  test "counted compactions move only retained rows and keep live changes out of provider replay" do
    first = row("1")
    tool = %{role: "tool", tool: "elixir_repl", call_id: "id", output: "result"}
    write([first, tool, first, first])
    :ok = Store.append_compact(@id, 2)
    write(boundary("2") ++ [first, first, first])
    :ok = Store.append_compact(@id, 0)
    active = boundary("3") ++ [first]
    write(active)
    live = active ++ [row("live")]

    assert [^first, %{role: "tool", output: "result", call_id: "id"} | rest] =
             Store.with_history(@id, live)

    assert rest == boundary("2") ++ [first, first, first] ++ live
    assert {:ok, ^active} = Store.load(@id)
    assert {:ok, %{messages: ^active}} = Store.load_with_context(@id)
  end

  test "a stale snapshot excludes its own archived segment and subsequent compactions" do
    write([row("old"), row("kept")])
    :ok = Store.append_compact(@id, 1)
    write(boundary("1") ++ [row("kept")])
    live = boundary("live") ++ [row("kept"), row("pending")]
    expected = [row("old") | live]

    :ok = Store.append_compact(@id, 1)
    assert Store.with_history(@id, live) == expected
    [summary, marker] = boundary("2")
    second = [summary, %{marker | text: "another compact"}, row("kept")]
    write(second)
    assert Store.with_history(@id, live) == expected

    :ok = Store.append_compact(@id, 1)
    third = [%{summary | text: "new summary"}, marker, row("kept")]
    write(third)
    assert Store.with_history(@id, live) == expected

    assert Store.with_history(@id, third) ==
             [row("old")] ++ boundary("1") ++ Enum.take(second, 2) ++ third
  end

  test "only a legacy header at a journal boundary becomes a summary on display" do
    typed = %{role: "user", text: Brood.Server.Compaction.summary_marker(), at: "1"}
    write([typed])
    :ok = Store.append_compact(@id)
    legacy = [%{typed | at: "2"}, List.last(boundary("2"))]
    write(legacy)
    display = Brood.Server.ConversationRead.for_display(%{agent_id: @id, messages: legacy})
    assert [^typed, %{kind: "summary"}, %{kind: "compaction"}] = display.messages
    assert {:ok, ^legacy} = Store.load(@id)
  end

  test "legacy overlap is contiguous, preserving identical text from distinct turns" do
    write([row("1"), row("2"), row("3")])
    :ok = Store.append_compact(@id)
    active = boundary("4") ++ [row("2"), row("3"), row("4")]
    write(active)
    assert Store.with_history(@id, active) == [row("1") | active]
    :ok = Store.append_compact(@id)
    next = boundary("5") ++ [row("6")]
    write(next)
    assert Store.with_history(@id, next) == [row("1") | active] ++ next
  end

  test "legacy marker distinguishes a re-stamped tail from a subsequent identical turn" do
    write([row("1"), row("2")])
    :ok = Store.append_compact(@id)
    [summary, marker] = boundary("3")

    active = [
      summary,
      %{marker | text: "✂ Context compacted · summarized 1 messages"},
      row("4"),
      row("5")
    ]

    write(active)
    assert Store.with_history(@id, active) == [row("1") | active]
  end

  test "real reset clears archived segments; missing and uncompact journals return live rows" do
    assert Store.with_history(@id, [row("live")]) == [row("live")]
    write([row("old")])
    :ok = Store.append_compact(@id, 0)
    write(boundary("1"))
    File.write!(Store.path(@id), "{\"event\":\"conversation.reset\"}\ninvalid\n", [:append])
    write([row("new")])
    assert Store.with_history(@id, [row("live")]) == [row("live")]
    :ok = Store.append_compact(@id, 0)
    write(boundary("2"))
    assert Store.with_history(@id, boundary("2")) == [row("new") | boundary("2")]
  end
end
