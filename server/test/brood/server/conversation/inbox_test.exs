defmodule Brood.Server.Conversation.InboxTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Conversation.Inbox

  test "daemon_sender? only matches the background allow-list" do
    assert Inbox.daemon_sender?("background")
    refute Inbox.daemon_sender?("user")
    refute Inbox.daemon_sender?("peer-1")
  end

  test "to_message shapes user, peer, vision, and background items" do
    assert %{role: "user", text: "hi"} = Inbox.to_message(%{sender: "user", text: "hi", hops: 0})

    peer = Inbox.to_message(%{sender: "worker", text: "report", hops: 2})
    assert peer.text =~ "[from: worker]"
    assert peer.text =~ "report"

    hop0 = Inbox.to_message(%{sender: "worker", text: "x", hops: 0})
    assert hop0.text =~ "Hop limit reached"

    vision = Inbox.to_message(%{sender: "vision", text: "cat"})
    assert vision.text == "[vision]\n\ncat"

    bg = Inbox.to_message(%{sender: "background", text: "job done"})
    assert bg.kind == "background"
    assert bg.text =~ "[background job]"
  end

  test "pending? is true when any lane has work" do
    assert Inbox.pending?([%{}], [], [])
    assert Inbox.pending?([], [%{}], [])
    assert Inbox.pending?([], [], [%{}])
    refute Inbox.pending?([], [], [])
  end
end
