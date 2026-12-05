defmodule Brood.Server.ReminderTest do
  # The one canonical harness-reminder convention: a <system-reminder> wrapper
  # every ephemeral nudge wears. These assert the wrapper's logic and that the
  # existing notices actually route through it, not any static prompt text.
  use ExUnit.Case, async: true

  alias Brood.Server.{Goal, Identity, Reminder}

  describe "wrap/1" do
    test "wraps a body in the canonical markers and trims it" do
      wrapped = Reminder.wrap("  do the thing  ")

      assert String.starts_with?(wrapped, Reminder.open())
      assert String.ends_with?(wrapped, Reminder.close())
      assert wrapped == Reminder.open() <> "\n" <> "do the thing" <> "\n" <> Reminder.close()
    end

    test "is idempotent: routing an already-wrapped body through it is a no-op" do
      once = Reminder.wrap("nudge")
      twice = Reminder.wrap(once)

      assert once == twice
      # exactly one opening marker, not a nested pair
      assert length(String.split(twice, Reminder.open())) == 2
    end

    test "wrapped?/1 recognizes the convention" do
      assert Reminder.wrapped?(Reminder.wrap("x"))
      refute Reminder.wrapped?("## Bare heading")
      refute Reminder.wrapped?("")
    end
  end

  describe "message/1" do
    test "produces a role:user payload item carrying the wrapped body" do
      msg = Reminder.message("integrate the finished job")

      assert %{role: "user", text: text} = msg
      assert Reminder.wrapped?(text)
      assert text =~ "integrate the finished job"
    end
  end

  describe "existing notices route through the wrapper" do
    test "the identity notice is wrapped and drops the per-notice boilerplate" do
      notice = Identity.notice()

      assert Reminder.wrapped?(notice)
      # The wrapper now carries "don't mention this"; the bespoke sentence is gone.
      refute notice =~ "Do not mention this notice"
      # The firing/exit content is preserved inside the wrapper.
      assert notice =~ "Identity not claimed"
      assert notice =~ "Brood.identify/2"
    end

    test "message_suffix delivers the wrapped notice only while unclaimed" do
      [%{role: "user", text: text}] = Identity.message_suffix(%{name: ""}, "abc")
      assert Reminder.wrapped?(text)

      # Predicate still self-invalidates once a name is claimed.
      assert Identity.message_suffix(%{name: "checkout-flow"}, "abc") == []
    end

    test "the goal reminder is wrapped while keeping the trailer instruction" do
      reminder = Goal.reminder("ship search")

      assert Reminder.wrapped?(reminder)
      assert reminder =~ "ship search"
      # The <goal-status> trailer is a real output artifact, not reminder
      # boilerplate, so that instruction stays.
      assert reminder =~ "<goal-status>continue</goal-status>"
      assert reminder =~ "Do not mention the trailer to the user"
    end
  end
end
