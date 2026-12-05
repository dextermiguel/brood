defmodule Brood.Server.ReplBindingsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, ReplCheckpoint}

  setup context do
    previous = System.get_env("BROOD_STATE_DIR")
    if tmp = context[:tmp_dir], do: System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)

    :ok
  end

  @tag :tmp_dir
  test "binding digest describes shape, size and restart portability" do
    {:ok, repl} = start_repl(agent_id: "digest-agent", checkpoint?: true)

    assert {:ok, _} = AgentRepl.eval(repl, "report = %{a: 1, b: 2}")
    assert {:ok, _} = AgentRepl.eval(repl, "blob = String.duplicate(\"x\", 4096)")
    assert {:ok, _} = AgentRepl.eval(repl, "stamp = ~U[2024-01-01 00:00:00Z]")

    digest = AgentRepl.binding_digest(repl)
    by_name = Map.new(digest, &{&1.name, &1})

    assert by_name["report"].shape == "map(2 keys)"
    assert by_name["report"].portable?
    assert by_name["blob"].shape == "string(4096 bytes)"
    assert by_name["blob"].bytes >= 4096

    # A struct is exactly the case names alone could not warn about: live now,
    # gone after a restart, because the checkpoint codec rejects it.
    assert by_name["stamp"].shape == "%DateTime{}"
    refute by_name["stamp"].portable?
    refute ReplCheckpoint.portable?(~U[2024-01-01 00:00:00Z])

    # binding_names stays the same projection its callers relied on.
    names = AgentRepl.binding_names(repl)
    assert names == Enum.sort(names)
    assert "report" in names and "stamp" in names
  end

  @tag :tmp_dir
  test "digest describes bindings without running them" do
    Process.register(self(), :repl_digest_probe)
    on_exit(fn -> :ok end)

    {:ok, repl} = start_repl(agent_id: "no-eval-agent", checkpoint?: true)

    assert {:ok, _} = AgentRepl.eval(repl, "trap = fn -> send(:repl_digest_probe, :ran) end")

    digest = AgentRepl.binding_digest(repl)
    entry = Enum.find(digest, &(&1.name == "trap"))

    assert entry.shape == "fun/0"
    refute entry.portable?
    # Describing a binding must never invoke it.
    refute_received :ran
  end

  @tag :tmp_dir
  test "a non-portable binding is reported at checkpoint time, once, not after the restart" do
    {:ok, repl} = start_repl(agent_id: "warn-agent", checkpoint?: true)

    assert {:ok, first} = AgentRepl.eval(repl, "stamp = ~U[2024-01-01 00:00:00Z]")
    assert first =~ "not checkpointed"
    assert first =~ Brood.Server.Reminder.open()
    assert first =~ "stamp"

    # Same binding on a later eval: one warning per name per session.
    assert {:ok, second} = AgentRepl.eval(repl, "1 + 1")
    refute second =~ "not checkpointed"

    # A newly introduced non-portable binding is still worth a warning.
    assert {:ok, third} = AgentRepl.eval(repl, "later = MapSet.new([1, 2])")
    assert third =~ "later"
    refute third =~ "stamp,"
  end

  @tag :tmp_dir
  test "checkpoint save reports which bindings the codec dropped" do
    assert {:ok, %{dropped: dropped}} =
             ReplCheckpoint.save(
               "drop-report-agent",
               [kept: %{a: 1}, stamp: ~U[2024-01-01 00:00:00Z], fun: fn -> :ok end],
               []
             )

    assert dropped == ["fun", "stamp"]

    assert {:ok, %{bindings: restored}} = ReplCheckpoint.load("drop-report-agent")
    assert Keyword.keys(restored) == [:kept]
  end

  defp start_repl(options) do
    AgentRepl.start_link(Keyword.put(options, :permission_mode, "allow_all"))
  end
end
