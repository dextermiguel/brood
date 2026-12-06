defmodule Brood.Server.ReplCheckpointTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, ReplCheckpoint}

  defmodule MacroFixture do
    defmacro tripled(value), do: quote(do: unquote(value) * 3)
  end

  setup %{tmp_dir: tmp} do
    previous = System.get_env("BROOD_STATE_DIR")
    previous_root = System.get_env("BROOD_PROJECT_ROOT")

    project_root =
      Path.join(
        System.tmp_dir!(),
        "brood-repl-checkpoint-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(project_root)
    System.put_env("BROOD_STATE_DIR", tmp)
    System.put_env("BROOD_PROJECT_ROOT", project_root)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_root,
        do: System.put_env("BROOD_PROJECT_ROOT", previous_root),
        else: System.delete_env("BROOD_PROJECT_ROOT")

      File.rm_rf(project_root)
    end)

    :ok
  end

  @tag :tmp_dir
  test "portable bindings and compiler declarations survive a REPL replacement" do
    agent_id = "durable-repl"
    {:ok, first} = start_repl(agent_id: agent_id, checkpoint?: true)

    assert {:ok, _} = AgentRepl.eval(first, "alias String, as: SavedString")
    assert {:ok, _} = AgentRepl.eval(first, "import Enum, only: [map: 2]")

    assert {:ok, _} =
             AgentRepl.eval(
               first,
               "alias Brood.Server.ReplCheckpointTest.MacroFixture, as: SavedMacro; " <>
                 "require SavedMacro"
             )

    assert {:ok, _} =
             AgentRepl.eval(first, "saved = %{answer: 42, nested: [1, 2, {:ok, \"yes\"}]}")

    assert {:ok, _} = AgentRepl.eval(first, "ephemeral = self()")
    :ok = GenServer.stop(first)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)

    # `ephemeral` held a pid, which no checkpoint can carry: the session says
    # so once on its first reply rather than letting it vanish silently.
    assert {:ok, kept} = AgentRepl.eval(restored, ~S|SavedString.upcase("kept")|)
    assert kept =~ "did not survive"
    assert kept =~ "ephemeral"
    assert String.ends_with?(kept, ~S|"KEPT"|)
    assert {:ok, "[3, 6]"} = AgentRepl.eval(restored, "map([1, 2], &(&1 * 3))")
    assert {:ok, "12"} = AgentRepl.eval(restored, "SavedMacro.tripled(4)")

    assert {:ok, inspected} = AgentRepl.eval(restored, "saved")
    assert inspected =~ "answer: 42"
    assert inspected =~ ~S|{:ok, "yes"}|
    refute "ephemeral" in AgentRepl.binding_names(restored)
  end

  @tag :tmp_dir
  test "a struct binding is dropped while the rest of the checkpoint survives" do
    # Regression: encoding a struct binding (e.g. a %Task{} left by an eval)
    # raised Protocol.UndefinedError and aborted the entire checkpoint, so
    # every later portable binding was silently lost across restarts.
    agent_id = "struct-binding-repl"
    {:ok, first} = start_repl(agent_id: agent_id, checkpoint?: true)

    assert {:ok, _} = AgentRepl.eval(first, "stuck = Task.async(fn -> Process.sleep(5) end)")
    assert {:ok, _} = AgentRepl.eval(first, "kept = %{answer: 42}")
    :ok = GenServer.stop(first)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)

    assert {:ok, inspected} = AgentRepl.eval(restored, "kept")
    assert inspected =~ "answer: 42"
    refute "stuck" in AgentRepl.binding_names(restored)
  end

  @tag :tmp_dir
  test "failed and timed-out evaluations do not alter the last checkpoint" do
    agent_id = "transactional-repl"

    {:ok, first} =
      start_repl(agent_id: agent_id, checkpoint?: true, eval_timeout: 300)

    assert {:ok, "1"} = AgentRepl.eval(first, "committed = 1")
    assert {:error, _} = AgentRepl.eval(first, "committed = 2; raise \"rollback\"")
    # A timed-out eval now detaches into a background job; its bindings are
    # discarded, so it must not alter the checkpoint either.
    assert {:ok, notice} = AgentRepl.eval(first, "committed = 3; Process.sleep(:infinity)")
    assert notice =~ "detached to background job"
    :ok = GenServer.stop(first)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "1"} = AgentRepl.eval(restored, "committed")
  end

  @tag :tmp_dir
  test "restoration replays declarations but never evaluation side effects", %{tmp_dir: tmp} do
    agent_id = "no-side-effect-replay"
    marker = Path.join(tmp, "marker")
    {:ok, first} = start_repl(agent_id: agent_id, checkpoint?: true)

    source =
      "current = case File.read(#{inspect(marker)}) do {:ok, value} -> value; _ -> \"\" end; " <>
        "File.write!(#{inspect(marker)}, current <> \"x\"); " <>
        "alias String, as: ReplayAlias"

    assert {:ok, _} = AgentRepl.eval(first, source)
    assert File.read!(marker) == "x"
    :ok = GenServer.stop(first)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, ~S|"SAFE"|} = AgentRepl.eval(restored, ~S|ReplayAlias.upcase("safe")|)
    assert File.read!(marker) == "x"
  end

  @tag :tmp_dir
  test "ephemeral REPLs cannot overwrite an agent checkpoint" do
    agent_id = "checkpoint-owner"
    {:ok, owner} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "1"} = AgentRepl.eval(owner, "owner_value = 1")
    :ok = GenServer.stop(owner)

    {:ok, ephemeral} = start_repl(agent_id: agent_id)
    assert {:ok, "2"} = AgentRepl.eval(ephemeral, "owner_value = 2")
    :ok = GenServer.stop(ephemeral)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "1"} = AgentRepl.eval(restored, "owner_value")
  end

  @tag :tmp_dir
  test "a fresh checkpoint ignores corrupt state and can replace it" do
    agent_id = "corrupt-repl"
    destination = ReplCheckpoint.path(agent_id)
    File.mkdir_p!(Path.dirname(destination))
    File.write!(destination, "not an external term")

    {:ok, repl} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "7"} = AgentRepl.eval(repl, "restored_after_corruption = 7")
    :ok = GenServer.stop(repl)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "7"} = AgentRepl.eval(restored, "restored_after_corruption")
  end

  @tag :tmp_dir
  test "a session whose bindings did not survive says so once, and attributes the failure" do
    agent_id = "lost-bindings-repl"
    {:ok, first} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "1"} = AgentRepl.eval(first, "obp = 1")
    assert {:ok, "2"} = AgentRepl.eval(first, "other = 2")
    :ok = GenServer.stop(first)

    # The daemon restarted onto a state dir whose checkpoint is unreadable:
    # exactly the incident shape (bindings existed, none came back).
    File.write!(ReplCheckpoint.path(agent_id), "not a checkpoint")

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)

    assert {:ok, first_output} = AgentRepl.eval(restored, "1 + 1")
    assert first_output =~ "did not survive"
    assert first_output =~ "obp"
    assert first_output =~ "other"
    assert String.ends_with?(first_output, "2")

    # Once per session, not per eval.
    assert {:ok, second_output} = AgentRepl.eval(restored, "2 + 2")
    refute second_output =~ "did not survive"

    # Best-effort attribution on the failure itself.
    assert {:error, reason} = AgentRepl.eval(restored, "obp + 1")
    assert reason =~ "undefined variable"
    assert reason =~ "rebind and retry"

    # Attributed once, then silent for that name.
    assert {:error, again} = AgentRepl.eval(restored, "obp + 2")
    refute again =~ "rebind and retry"

    :ok = GenServer.stop(restored)
  end

  @tag :tmp_dir
  test "a cleanly restored session and a first-ever session stay silent" do
    agent_id = "intact-bindings-repl"
    {:ok, fresh} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "5"} = AgentRepl.eval(fresh, "kept = 5")
    :ok = GenServer.stop(fresh)

    {:ok, restored} = start_repl(agent_id: agent_id, checkpoint?: true)
    assert {:ok, "5"} = AgentRepl.eval(restored, "kept")
    assert {:error, reason} = AgentRepl.eval(restored, "never_bound + 1")
    refute reason =~ "did not survive"
    refute reason =~ "rebind and retry"
    :ok = GenServer.stop(restored)

    {:ok, virgin} = start_repl(agent_id: "never-checkpointed-repl", checkpoint?: true)
    assert {:ok, "3"} = AgentRepl.eval(virgin, "1 + 2")
    :ok = GenServer.stop(virgin)
  end

  defp start_repl(options) do
    AgentRepl.start_link(Keyword.put(options, :permission_mode, "allow_all"))
  end
end
