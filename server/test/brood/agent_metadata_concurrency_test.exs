defmodule Brood.Server.AgentMetadataConcurrencyTest do
  # Not async: swaps BROOD_STATE_DIR, which is process-global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Brood.Server.{
    AgentMetadata,
    AgentWorker,
    Agents,
    Conversation,
    ConversationStore,
    Dispatch,
    Paths
  }

  alias Brood.Server.AgentMetadata.Lock
  alias Brood.Server.Gateway.Session

  defp cleanup_agent(id) do
    on_exit(fn ->
      meta_path = AgentMetadata.path(id)

      if File.dir?(meta_path) do
        File.rm_rf!(meta_path)
      end

      :ok = AgentMetadata.create(id)
      _ = Agents.delete(id)
    end)
  end

  defp isolate_state(tmp) do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )
    end)
  end

  defmodule TestLockSupervisor do
    use Supervisor

    def start_link(opts) do
      Supervisor.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      table = Keyword.fetch!(opts, :table)
      lock_name = Keyword.fetch!(opts, :lock_name)
      :ok = Brood.Server.AgentMetadata.Lock.ensure_table(table)

      Supervisor.init([{Brood.Server.AgentMetadata.Lock, name: lock_name, table: table}],
        strategy: :one_for_one
      )
    end
  end

  defp temp_files_in(agent_id) do
    dir = Path.dirname(AgentMetadata.path(agent_id))

    case File.ls(dir) do
      {:ok, entries} -> Enum.filter(entries, &String.starts_with?(&1, "metadata.json.tmp."))
      _ -> []
    end
  end

  defp assert_eventually(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_assert_eventually(fun, deadline)
  end

  defp do_assert_eventually(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition not met before timeout")
      else
        Process.sleep(5)
        do_assert_eventually(fun, deadline)
      end
    end
  end

  @tag :tmp_dir
  test "concurrent updates, pins, and roster appends preserve all fields with zero lost counts",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "concurrent-coordinator"

    :ok =
      AgentMetadata.create(id, %{
        name: "spellcraft-coordinator",
        description: "Coordinates release prep",
        project_root: "/tmp/spellcraft-project",
        work_root: "/tmp/spellcraft-worktree",
        orchestrator: true,
        pinned: true,
        protected: true
      })

    {:ok, initial} = AgentMetadata.load_strict(id)
    created_at = initial.created_at
    assert is_binary(created_at) and created_at != ""

    # 12 tasks x 10 messages = 120 messages appended concurrently alongside
    # unread toggles, metadata field updates, function updates, and model pins.
    roster_tasks =
      for worker <- 1..12 do
        Task.async(fn ->
          for seq <- 1..10 do
            role = if rem(seq, 2) == 0, do: "assistant", else: "user"

            :ok =
              ConversationStore.append_message(
                %{role: role, text: "worker-#{worker}-msg-#{seq}"},
                id
              )
          end
        end)
      end

    unread_tasks =
      for idx <- 1..6 do
        Task.async(fn ->
          for step <- 1..15 do
            if rem(idx + step, 2) == 0 do
              :ok = AgentMetadata.update(id, %{unread: true})
            else
              :ok = AgentMetadata.mark_read(id)
            end
          end
        end)
      end

    mutation_tasks =
      for worker <- 1..4 do
        Task.async(fn ->
          for step <- 1..10 do
            :ok =
              AgentMetadata.update(id, %{
                goal_turns: worker * 10 + step,
                last_received_at:
                  "2026-12-13T12:00:#{String.pad_leading(Integer.to_string(step), 2, "0")}Z"
              })

            :ok = AgentMetadata.pin_model(id, %{effort: "high"})
          end
        end)
      end

    callback_tasks =
      for _ <- 1..4 do
        Task.async(fn ->
          for _ <- 1..10 do
            :ok =
              AgentMetadata.update(id, fn current ->
                %{read_count: (current[:read_count] || 0) + 1}
              end)
          end
        end)
      end

    Task.await_many(roster_tasks ++ unread_tasks ++ mutation_tasks ++ callback_tasks, 30_000)

    assert {:ok, final} = AgentMetadata.load_strict(id)
    assert final.id == id
    assert final.name == "spellcraft-coordinator"
    assert final.description == "Coordinates release prep"
    assert final.project_root == "/tmp/spellcraft-project"
    assert final.work_root == "/tmp/spellcraft-worktree"
    assert final.orchestrator == true
    assert final.pinned == true
    assert final.protected == true
    assert final.created_at == created_at
    assert final.effort == "high"
    assert final.message_count == 120
    assert final.read_count == 40
    assert temp_files_in(id) == []
  end

  @tag :tmp_dir
  test "concurrent readers during heavy save/2 and update/2 never observe truncated JSON or fallback defaults",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "atomic-read-agent"

    :ok =
      AgentMetadata.create(id, %{
        name: "atomic-lane",
        project_root: "/tmp/atomic-root",
        orchestrator: true,
        description: "Heavy write target"
      })

    {:ok, baseline} = AgentMetadata.load_strict(id)
    created_at = baseline.created_at
    stop_flag = :atomics.new(1, [])

    readers =
      for _ <- 1..6 do
        Task.async(fn ->
          Stream.repeatedly(fn -> :atomics.get(stop_flag, 1) end)
          |> Enum.reduce_while(0, fn
            1, count ->
              {:halt, count}

            0, count ->
              {:ok, strict} = AgentMetadata.load_strict(id)
              assert strict.name == "atomic-lane"
              assert strict.project_root == "/tmp/atomic-root"
              assert strict.orchestrator == true
              assert strict.created_at == created_at

              loaded = AgentMetadata.load(id)
              assert loaded.name == "atomic-lane"
              assert loaded.project_root == "/tmp/atomic-root"
              assert loaded.orchestrator == true
              assert loaded.created_at == created_at

              {:cont, count + 1}
          end)
        end)
      end

    writers =
      for worker <- 1..4 do
        Task.async(fn ->
          for step <- 1..60 do
            if rem(step, 3) == 0 do
              :ok =
                AgentMetadata.save(
                  id,
                  Map.merge(baseline, %{
                    goal: "goal-#{worker}-#{step}",
                    goal_turns: step
                  })
                )
            else
              :ok =
                AgentMetadata.update(id, %{
                  goal: "goal-#{worker}-#{step}",
                  unread: rem(step, 2) == 0
                })
            end
          end
        end)
      end

    Task.await_many(writers, 30_000)
    :atomics.put(stop_flag, 1, 1)
    read_counts = Task.await_many(readers, 30_000)

    assert Enum.sum(read_counts) > 0
    assert {:ok, final} = AgentMetadata.load_strict(id)
    assert final.name == "atomic-lane"
    assert final.project_root == "/tmp/atomic-root"
    assert final.orchestrator == true
    assert final.created_at == created_at
    assert temp_files_in(id) == []
  end

  @tag :tmp_dir
  test "malformed, truncated, or non-object metadata.json is never overwritten by update, pin, migration, or roster append",
       %{tmp_dir: tmp} do
    isolate_state(tmp)

    corrupt_cases = [
      {"truncated-json", "{\"id\":\"truncated-json\",\"name\":\"coord\",\"project_root\":"},
      {"empty-file", ""},
      {"json-array", "[1, 2, 3]\n"},
      {"json-null", "null\n"}
    ]

    for {id, raw_bytes} <- corrupt_cases do
      meta_path = AgentMetadata.path(id)
      File.mkdir_p!(Path.dirname(meta_path))
      File.write!(meta_path, raw_bytes)

      assert {:error, {:corrupt, _}} = AgentMetadata.load_strict(id)

      log =
        capture_log(fn ->
          # Presentation load returns synthetic fallback without touching disk.
          fallback = AgentMetadata.load(id)
          assert fallback.id == id
          assert fallback.name == id
          assert File.read!(meta_path) == raw_bytes

          # Map and callback updates refuse to overwrite.
          assert {:error, {:corrupt, _}} = AgentMetadata.update(id, %{unread: true})
          assert File.read!(meta_path) == raw_bytes

          assert {:error, {:corrupt, _}} =
                   AgentMetadata.update(id, fn m -> %{message_count: m.message_count + 1} end)

          assert File.read!(meta_path) == raw_bytes

          # Model pinning (both clauses) refuses to overwrite.
          assert {:error, {:corrupt, _}} =
                   AgentMetadata.pin_model(id, %{provider: "codex", model: "gpt-5.6-luna"})

          assert File.read!(meta_path) == raw_bytes

          assert {:error, {:corrupt, _}} = AgentMetadata.pin_model(id, %{effort: "high"})
          assert File.read!(meta_path) == raw_bytes

          # Legacy migration helpers distinguish damage from omitted legacy keys.
          assert {:error, {:corrupt, _}} = AgentMetadata.ensure_project_root_marker(id)
          assert File.read!(meta_path) == raw_bytes

          assert {:error, {:corrupt, _}} = AgentMetadata.ensure_read_marker(id)
          assert File.read!(meta_path) == raw_bytes

          # Journal append still records the transcript line without destroying metadata.json.
          assert :ok =
                   ConversationStore.append_message(
                     %{role: "user", text: "still journaled"},
                     id
                   )

          assert File.read!(meta_path) == raw_bytes
        end)

      assert log =~ "refused to overwrite"
      assert {:ok, [%{role: "user", text: "still journaled"}]} = ConversationStore.load(id)
      assert temp_files_in(id) == []
    end
  end

  @tag :tmp_dir
  test "unreadable metadata path is never overwritten and atomic_write cleans up temp files on rename failure",
       %{tmp_dir: tmp} do
    isolate_state(tmp)

    # A directory at metadata.json reliably yields :eisdir regardless of user privileges.
    dir_id = "eisdir-agent"
    dir_meta_path = AgentMetadata.path(dir_id)
    File.mkdir_p!(dir_meta_path)

    assert {:error, :eisdir} = AgentMetadata.load_strict(dir_id)

    capture_log(fn ->
      assert {:error, :eisdir} = AgentMetadata.update(dir_id, %{unread: true})
      assert {:error, :eisdir} = AgentMetadata.pin_model(dir_id, %{effort: "low"})
      assert {:error, :eisdir} = AgentMetadata.ensure_project_root_marker(dir_id)
      assert {:error, :eisdir} = AgentMetadata.ensure_read_marker(dir_id)
      assert {:error, _reason} = AgentMetadata.save(dir_id, %{id: dir_id, name: "x"})
    end)

    assert File.dir?(dir_meta_path)
    assert temp_files_in(dir_id) == []

    # Also test chmod 000 (:eacces) when not running as root.
    if System.get_env("USER") != "root" do
      eacces_id = "eacces-agent"
      :ok = AgentMetadata.create(eacces_id, %{name: "locked", project_root: "/tmp/locked"})
      meta_path = AgentMetadata.path(eacces_id)
      File.chmod!(meta_path, 0o000)

      on_exit(fn ->
        if File.exists?(meta_path), do: File.chmod(meta_path, 0o644)
      end)

      case File.read(meta_path) do
        {:error, :eacces} ->
          assert {:error, :eacces} = AgentMetadata.load_strict(eacces_id)

          capture_log(fn ->
            assert {:error, :eacces} = AgentMetadata.update(eacces_id, %{unread: true})
            assert {:error, :eacces} = AgentMetadata.pin_model(eacces_id, %{effort: "high"})
            assert {:error, :eacces} = AgentMetadata.ensure_project_root_marker(eacces_id)
            assert {:error, :eacces} = AgentMetadata.ensure_read_marker(eacces_id)
          end)

          File.chmod!(meta_path, 0o644)
          assert {:ok, restored} = AgentMetadata.load_strict(eacces_id)
          assert restored.name == "locked"
          assert restored.project_root == "/tmp/locked"
          assert restored.unread == false

        _ ->
          :ok
      end
    end
  end

  @tag :tmp_dir
  test "normal creation, identify update, compaction count reset, enoent creation, and legacy omitted-field migration",
       %{tmp_dir: tmp} do
    isolate_state(tmp)

    # 1. Normal creation, identify-style update, messages, and compaction reset.
    id = "normal-lifecycle"

    :ok =
      AgentMetadata.create(id, %{
        project_root: "/tmp/normal-proj",
        orchestrator: true
      })

    {:ok, created} = AgentMetadata.load_strict(id)
    assert created.name == ""
    assert is_binary(created.created_at)

    :ok =
      AgentMetadata.update(id, %{
        name: "release-coordinator",
        description: "Handles releases"
      })

    :ok = ConversationStore.append_message(%{role: "user", text: "first prompt"}, id)
    :ok = ConversationStore.append_message(%{role: "assistant", text: "first reply"}, id)

    assert {:ok, active} = AgentMetadata.load_strict(id)
    assert active.message_count == 2
    assert active.preview == "first reply"
    assert active.name == "release-coordinator"
    assert active.project_root == "/tmp/normal-proj"
    assert active.orchestrator == true
    assert active.created_at == created.created_at

    :ok = ConversationStore.append_compact(id)

    assert {:ok, compacted} = AgentMetadata.load_strict(id)
    assert compacted.message_count == 0
    assert compacted.preview == "New agent"
    assert compacted.name == "release-coordinator"
    assert compacted.project_root == "/tmp/normal-proj"
    assert compacted.orchestrator == true
    assert compacted.created_at == created.created_at

    # 2. Genuinely missing (:enoent) agent creates a valid record on update/2.
    missing_id = "genuinely-missing"
    assert {:error, :enoent} = AgentMetadata.load_strict(missing_id)
    assert :ok = AgentMetadata.update(missing_id, %{name: "fresh", project_root: "/tmp/fresh"})
    assert {:ok, fresh} = AgentMetadata.load_strict(missing_id)
    assert fresh.id == missing_id
    assert fresh.name == "fresh"
    assert fresh.project_root == "/tmp/fresh"
    assert is_binary(fresh.created_at)

    # 3. Legacy file with omitted project_root/unread and old permission_mode/restrictive_repl migrates cleanly.
    legacy_id = "legacy-agent"
    legacy_path = AgentMetadata.path(legacy_id)
    File.mkdir_p!(Path.dirname(legacy_path))

    legacy_json = %{
      "id" => legacy_id,
      "name" => "veteran",
      "created_at" => "2025-06-01T00:00:00Z",
      "orchestrator" => true,
      "permission_mode" => "auto",
      "restrictive_repl" => true
    }

    File.write!(legacy_path, Jason.encode!(legacy_json) <> "\n")

    loaded = AgentMetadata.load(legacy_id)
    assert loaded.permission_mode == "manual"
    assert loaded.name == "veteran"
    assert loaded.created_at == "2025-06-01T00:00:00Z"
    assert loaded.orchestrator == true
    refute Map.has_key?(Jason.decode!(File.read!(legacy_path)), "restrictive_repl")

    # Strip unread and project_root again to test both ensure_*_marker helpers on genuinely omitted keys.
    raw_without_markers =
      legacy_path
      |> File.read!()
      |> Jason.decode!()
      |> Map.drop(["unread", "project_root"])

    File.write!(legacy_path, Jason.encode!(raw_without_markers) <> "\n")

    assert :ok = AgentMetadata.ensure_read_marker(legacy_id)
    after_read = Jason.decode!(File.read!(legacy_path))
    assert after_read["unread"] == false
    assert after_read["created_at"] == "2025-06-01T00:00:00Z"
    assert after_read["orchestrator"] == true

    assert :ok = AgentMetadata.ensure_project_root_marker(legacy_id)
    after_root = Jason.decode!(File.read!(legacy_path))
    assert after_root["project_root"] == Paths.project_root()
    assert after_root["name"] == "veteran"
    assert after_root["created_at"] == "2025-06-01T00:00:00Z"
    assert after_root["orchestrator"] == true
  end

  @tag :tmp_dir
  test "corrupt metadata never crashes Agents, refuses wake under fallback defaults, and returns Jason-safe errors",
       %{tmp_dir: tmp} do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    id = agent.id
    cleanup_agent(id)
    {:ok, _} = Agents.close(id)

    meta_path = AgentMetadata.path(id)
    corrupt_bytes = "{\"id\":\"#{id}\",\"name\":\"coord\",\"project_root\":"
    File.write!(meta_path, corrupt_bytes)

    agents_pid = Process.whereis(Agents)
    assert is_pid(agents_pid)

    capture_log(fn ->
      # Agents.update_metadata returns a clean string error without crashing or overwriting.
      assert {:error, update_err} = Agents.update_metadata(id, %{pinned: true})
      assert is_binary(update_err)
      assert is_binary(Jason.encode!(%{error: update_err}))
      assert File.read!(meta_path) == corrupt_bytes

      # Agents.mark_read returns a clean string error without crashing or overwriting.
      assert {:error, mark_err} = Agents.mark_read(id)
      assert is_binary(mark_err)
      assert is_binary(Jason.encode!(%{error: mark_err}))
      assert File.read!(meta_path) == corrupt_bytes

      # Opening a conversation (snapshot_and_mark_read and Dispatch conversation.get) degrades
      # mark_read gracefully so the transcript stays viewable without crashing or overwriting.
      assert {:ok, _snapshot} = Agents.snapshot_and_mark_read(id)
      assert File.read!(meta_path) == corrupt_bytes

      get_resp =
        Dispatch.handle(%{
          "id" => "open-corrupt",
          "method" => "conversation.get",
          "params" => %{"agent_id" => id}
        })

      assert is_binary(Jason.encode!(get_resp))
      refute Map.has_key?(get_resp, :error)
      assert File.read!(meta_path) == corrupt_bytes

      # Waking the damaged agent via submit MUST be refused (no AgentWorker started under fallback).
      assert {:error, wake_err} = Agents.submit(id, "wake up")
      assert is_binary(wake_err)
      assert wake_err =~ "corrupt"
      assert is_binary(Jason.encode!(%{error: wake_err}))
      assert Registry.lookup(Brood.Server.AgentRegistry, id) == []
      assert File.read!(meta_path) == corrupt_bytes

      # Dispatch agents.update and agents.delete return Jason-encodable error strings.
      upd_resp =
        Dispatch.handle(%{
          "id" => "upd-corrupt",
          "method" => "agents.update",
          "params" => %{"agent_id" => id, "pinned" => true}
        })

      assert %{error: upd_err} = upd_resp
      assert is_binary(upd_err)
      assert is_binary(Jason.encode!(upd_resp))
      assert File.read!(meta_path) == corrupt_bytes

      del_resp =
        Dispatch.handle(%{
          "id" => "del-corrupt",
          "method" => "agents.delete",
          "params" => %{"agent_id" => id}
        })

      assert %{error: del_err} = del_resp
      assert is_binary(del_err)
      assert is_binary(Jason.encode!(del_resp))
      assert File.read!(meta_path) == corrupt_bytes

      # Gateway.Session defensively encodes non-binary tuple errors without raising.
      assert {:push, {:text, encoded_frame}, %{}} =
               Session.handle_info(
                 {:response, "gw-1", %{error: {:corrupt, :not_a_map}}},
                 %{}
               )

      assert %{"type" => "response", "id" => "gw-1", "result" => %{"error" => gw_err}} =
               Jason.decode!(encoded_frame)

      assert is_binary(gw_err)
      assert gw_err =~ "corrupt"
    end)

    # Agents GenServer survived every corrupt operation without restarting.
    assert Process.whereis(Agents) == agents_pid
    assert Process.alive?(agents_pid)
  end

  @tag :tmp_dir
  test "concurrent message appends and compactions keep conversation.jsonl and message_count in exact agreement",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "compact-order-agent"
    :ok = AgentMetadata.create(id, %{name: "compact-order", project_root: "/tmp/compact"})

    for round <- 1..15 do
      msg_tasks =
        for n <- 1..4 do
          Task.async(fn ->
            :ok =
              ConversationStore.append_message(
                %{role: "user", text: "round-#{round}-msg-#{n}"},
                id
              )
          end)
        end

      compact_task =
        Task.async(fn ->
          :ok = ConversationStore.append_compact(id)
        end)

      Task.await_many([compact_task | msg_tasks], 15_000)

      replayed_count =
        ConversationStore.path(id)
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)
        |> Enum.reduce(0, fn
          %{"event" => event}, _acc
          when event in ["conversation.compact", "conversation.reset"] ->
            0

          %{"event" => "message"}, acc ->
            acc + 1

          _other, acc ->
            acc
        end)

      assert {:ok, meta} = AgentMetadata.load_strict(id)
      assert meta.message_count == replayed_count
      assert meta.name == "compact-order"
      assert meta.project_root == "/tmp/compact"
    end
  end

  @tag :tmp_dir
  test "corrupt defaults.json is never overwritten and context-limit-only updates propagate the error cleanly",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "defaults-err-agent"
    :ok = AgentMetadata.create(id, %{name: "ctx-agent", project_root: "/tmp/ctx"})

    defaults_path = Path.join(tmp, "defaults.json")
    corrupt_defaults = "{broken defaults json"
    File.write!(defaults_path, corrupt_defaults)

    capture_log(fn ->
      assert {:error, {:corrupt, _}} = AgentMetadata.update(id, %{context_limit: 128_000})
      assert File.read!(defaults_path) == corrupt_defaults

      assert {:error, {:corrupt, _}} = AgentMetadata.update_defaults(%{compact_ratio: 0.8})
      assert File.read!(defaults_path) == corrupt_defaults

      resp =
        Dispatch.handle(%{
          "id" => "def-corrupt",
          "method" => "defaults.update",
          "params" => %{"compact_ratio" => 0.8}
        })

      assert %{error: err_msg} = resp
      assert is_binary(err_msg)
      assert err_msg =~ "corrupt"
      assert is_binary(Jason.encode!(resp))
      assert File.read!(defaults_path) == corrupt_defaults
    end)

    assert {:ok, meta} = AgentMetadata.load_strict(id)
    assert meta.name == "ctx-agent"
    assert meta.project_root == "/tmp/ctx"
  end

  @tag :tmp_dir
  test "FIFO lock serves waiters in order, recovers immediately on holder crash, and keeps mark_read responsive under contention",
       %{tmp_dir: tmp} do
    isolate_state(tmp)

    # 1. Strict FIFO ordering and crash-safe handoff on AgentMetadata.Lock
    # synchronized deterministically via waiter_count/1 (no sleep races).
    key = {:fifo_test, System.unique_integer([:positive])}
    parent = self()

    holder =
      spawn(fn ->
        Lock.with_lock(key, fn ->
          send(parent, {:lock_step, :holder_acquired})

          receive do
            :release -> :ok
          end
        end)
      end)

    on_exit(fn -> if Process.alive?(holder), do: Process.exit(holder, :kill) end)
    assert_receive {:lock_step, :holder_acquired}, 1_000

    for idx <- 1..3 do
      spawn_link(fn ->
        Lock.with_lock(key, fn ->
          send(parent, {:lock_step, {:acquired, idx}})
        end)
      end)

      assert_eventually(fn -> Lock.waiter_count(key) == idx end)
    end

    # Kill the holder brutally: waiter 1 must acquire immediately via :DOWN handoff,
    # followed strictly by waiters 2 and 3 in FIFO order.
    Process.exit(holder, :kill)

    order =
      for _ <- 1..3 do
        assert_receive {:lock_step, {:acquired, idx}}, 1_000
        idx
      end

    assert order == [1, 2, 3]

    # 2. mark_read stays fast under heavy concurrent appends (zero :global.trans backoff).
    id = "fifo-responsive-agent"
    :ok = AgentMetadata.create(id, %{name: "responsive", project_root: "/tmp/resp"})

    appenders =
      for w <- 1..6 do
        Task.async(fn ->
          for seq <- 1..15 do
            :ok = ConversationStore.append_message(%{role: "user", text: "w#{w}-#{seq}"}, id)
          end
        end)
      end

    mark_latencies_ms =
      for _ <- 1..5 do
        {us, :ok} = :timer.tc(fn -> AgentMetadata.mark_read(id) end)
        div(us, 1_000)
      end

    Task.await_many(appenders, 15_000)

    # Each mark_read should complete well under a second (no multi-second random backoff).
    assert Enum.max(mark_latencies_ms) < 2_000
    assert {:ok, meta} = AgentMetadata.load_strict(id)
    assert meta.message_count == 90
  end

  @tag :tmp_dir
  test "atomic_write preserves existing file permissions and create_if_missing never overwrites existing or corrupt files",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "mode-preserve-agent"
    :ok = AgentMetadata.create(id, %{name: "original", project_root: "/tmp/priv"})
    meta_path = AgentMetadata.path(id)

    File.chmod!(meta_path, 0o600)
    assert Bitwise.band(File.stat!(meta_path).mode, 0o777) == 0o600

    :ok = AgentMetadata.update(id, %{name: "updated-secret"})
    assert Bitwise.band(File.stat!(meta_path).mode, 0o777) == 0o600

    {:ok, current} = AgentMetadata.load_strict(id)
    :ok = AgentMetadata.save(id, Map.put(current, :pinned, true))
    assert Bitwise.band(File.stat!(meta_path).mode, 0o777) == 0o600

    # create_if_missing preserves existing valid metadata.
    assert :ok = AgentMetadata.create_if_missing(id, %{name: "should-not-overwrite"})
    assert {:ok, preserved} = AgentMetadata.load_strict(id)
    assert preserved.name == "updated-secret"
    assert preserved.pinned == true

    # create_if_missing creates on genuine :enoent.
    fresh_id = "fresh-create-if-missing"
    assert :ok = AgentMetadata.create_if_missing(fresh_id, %{name: "fresh"})
    assert {:ok, fresh} = AgentMetadata.load_strict(fresh_id)
    assert fresh.name == "fresh"

    # create_if_missing refuses to overwrite corrupt metadata.
    corrupt_id = "corrupt-create-if-missing"
    corrupt_path = AgentMetadata.path(corrupt_id)
    File.mkdir_p!(Path.dirname(corrupt_path))
    File.write!(corrupt_path, "{broken")

    capture_log(fn ->
      assert {:error, {:corrupt, _}} = AgentMetadata.create_if_missing(corrupt_id)
    end)

    assert File.read!(corrupt_path) == "{broken"
  end

  @tag :tmp_dir
  test "hollow {} JSON object and mismatched id are rejected by load_strict/wake without crashing Agents.list",
       %{tmp_dir: tmp} do
    isolate_state(tmp)

    {:ok, agent} = Agents.create()
    id = agent.id
    cleanup_agent(id)
    {:ok, _} = Agents.close(id)

    meta_path = AgentMetadata.path(id)

    for raw <- ["{}\n", ~s({"id":"different-agent","name":"wrong"}\n)] do
      File.write!(meta_path, raw)

      assert {:error, {:corrupt, {:invalid_id, _}}} = AgentMetadata.load_strict(id)

      capture_log(fn ->
        # Presentation load always includes :id and :name; Agents.list/summary never raises KeyError.
        loaded = AgentMetadata.load(id)
        assert loaded.id == id
        assert is_binary(loaded.name)
        assert Enum.any?(Agents.list(), &(&1.id == id))

        # Mutations and wake refuse to touch or boot hollow/mismatched metadata.
        assert {:error, {:corrupt, {:invalid_id, _}}} = AgentMetadata.update(id, %{pinned: true})
        assert File.read!(meta_path) == raw

        assert {:error, wake_err} = Agents.submit(id, "wake hollow")
        assert is_binary(wake_err)
        assert wake_err =~ "corrupt"
        assert Registry.lookup(Brood.Server.AgentRegistry, id) == []
        assert File.read!(meta_path) == raw
      end)
    end
  end

  @tag :tmp_dir
  test "preference write failure on corrupt defaults.json aborts before modifying metadata.json (no half-commit)",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "atomic-pref-agent"

    :ok =
      AgentMetadata.create(id, %{
        name: "pref-test",
        provider: "codex",
        model: "gpt-5.6-luna",
        effort: "medium",
        project_root: "/tmp/pref-proj"
      })

    defaults_path = Path.join(tmp, "defaults.json")
    corrupt_defaults = "{corrupt defaults"
    File.write!(defaults_path, corrupt_defaults)

    capture_log(fn ->
      assert {:error, {:corrupt, _}} =
               AgentMetadata.update(id, %{
                 provider: "codex",
                 model: "gpt-5.6-terra",
                 effort: "high"
               })
    end)

    # Neither defaults.json nor metadata.json was modified.
    assert File.read!(defaults_path) == corrupt_defaults
    assert {:ok, after_fail} = AgentMetadata.load_strict(id)
    assert after_fail.model == "gpt-5.6-luna"
    assert after_fail.effort == "medium"
    assert after_fail.name == "pref-test"
    assert after_fail.project_root == "/tmp/pref-proj"
  end

  @tag :tmp_dir
  test "execution-time settings reload fails closed on live Conversation and AgentWorker boot",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "fail-closed-live"

    :ok =
      AgentMetadata.create(id, %{
        name: "guarded-agent",
        project_root: "/tmp/guarded-proj",
        orchestrator: true
      })

    parent = self()

    inference = fn _messages, settings ->
      send(parent, {:inference_ran, settings})
      {:ok, %{text: "ran"}}
    end

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        agent_id: id,
        inference: inference
      )

    on_exit(fn -> if Process.alive?(conv), do: GenServer.stop(conv) end)

    # Corrupt metadata.json while the Conversation is live.
    meta_path = AgentMetadata.path(id)
    corrupt_bytes = "{\"id\":\"#{id}\",\"name\":"
    File.write!(meta_path, corrupt_bytes)

    capture_log(fn ->
      # Submitting a turn fails closed: error returned, inference never executes,
      # and in-memory settings are never overwritten with synthetic fallback defaults.
      assert {:error, err} = Conversation.submit("do work", conv)
      assert is_binary(err)
      assert err =~ "corrupt"
      refute_receive {:inference_ran, _}, 150

      snap = Conversation.snapshot(conv)
      assert snap.status == "idle"
      assert snap.orchestrator == true
      assert File.read!(meta_path) == corrupt_bytes

      # Independent AgentWorker boot refuses to start under synthetic fallback defaults.
      assert :ignore = AgentWorker.init(agent_id: id, store: true)

      # Independent Conversation boot refuses to start on corrupt existing metadata.
      Process.flag(:trap_exit, true)

      assert {:error, {:metadata_error, ^id, {:corrupt, _}}} =
               Conversation.start_link(name: nil, agent_id: id, inference: inference)

      Process.flag(:trap_exit, false)
    end)
  end

  @tag :tmp_dir
  test "failed goal clear/resume preserves goal_child_monitors and goal_delivery_monitors",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "goal-monitor-agent"
    :ok = AgentMetadata.create(id, %{name: "goal-keeper", project_root: "/tmp/goal-proj"})

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        agent_id: id,
        inference: fn _messages, _settings -> {:ok, %{text: "ok"}} end
      )

    on_exit(fn -> if Process.alive?(conv), do: GenServer.stop(conv) end)

    # Seed an active goal and attach real child + delivery monitors onto the parked state.
    :ok = AgentMetadata.update(id, %{goal: "ship release", goal_status: "paused", goal_turns: 1})
    :ok = Conversation.reload_settings(conv)

    child_proc = spawn_link(fn -> Process.sleep(:infinity) end)
    delivery_proc = spawn_link(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      if Process.alive?(child_proc), do: Process.exit(child_proc, :normal)
      if Process.alive?(delivery_proc), do: Process.exit(delivery_proc, :normal)
    end)

    :sys.replace_state(conv, fn state ->
      child_ref = Process.monitor(child_proc)
      delivery_ref = Process.monitor(delivery_proc)

      state
      |> Map.put(:goal_waiting_children?, true)
      |> Map.put(:goal_child_monitors, %{child_ref => {"child-1", child_proc}})
      |> Map.put(:goal_delivery_monitors, %{delivery_ref => delivery_proc})
    end)

    # Corrupt metadata so clear_goal and resume_goal fail persistence.
    File.write!(AgentMetadata.path(id), "{broken goal meta")

    capture_log(fn ->
      assert {:error, clear_err} = Conversation.clear_goal(conv)
      assert clear_err =~ "corrupt"

      after_clear = :sys.get_state(conv)
      assert after_clear.goal_waiting_children? == true
      assert map_size(after_clear.goal_child_monitors) == 1
      assert map_size(after_clear.goal_delivery_monitors) == 1

      assert {:error, resume_err} = Conversation.resume_goal(conv)
      assert resume_err =~ "corrupt"

      after_resume = :sys.get_state(conv)
      assert after_resume.goal_waiting_children? == true
      assert map_size(after_resume.goal_child_monitors) == 1
      assert map_size(after_resume.goal_delivery_monitors) == 1
    end)
  end

  test "Lock preserves mutual exclusion across server restart, skips dead waiters, and degrades safely when unavailable" do
    assert :ets.info(Lock.table_name(), :owner) == Process.whereis(Brood.Server.Supervisor)

    uniq = System.unique_integer([:positive])
    table_name = :"brood_lock_test_table_#{uniq}"
    lock_name = :"brood_lock_test_srv_#{uniq}"

    _sup =
      start_supervised!(
        {TestLockSupervisor, table: table_name, lock_name: lock_name},
        id: {:lock_test_sup, uniq}
      )

    key = {:restart_key, uniq}
    parent = self()

    # 1. Holder A acquires the lock and stays inside its critical section.
    holder_a =
      spawn_link(fn ->
        Lock.with_lock(
          key,
          fn ->
            send(parent, {:step, :a_entered})

            receive do
              :release_a -> :ok
            end

            send(parent, {:step, :a_exiting})
          end,
          lock_name,
          table: table_name
        )
      end)

    assert_receive {:step, :a_entered}, 1_000

    # 2. Kill the Lock GenServer while Holder A is still inside its critical section.
    old_lock_pid = Process.whereis(lock_name)
    assert is_pid(old_lock_pid)
    Process.exit(old_lock_pid, :kill)

    assert_eventually(fn ->
      pid = Process.whereis(lock_name)
      is_pid(pid) and pid != old_lock_pid
    end)

    # 3. Waiter B tries to acquire key on the restarted Lock server.
    # Because ETS preserved Holder A's ownership, Waiter B MUST queue (zero overlap!).
    waiter_b =
      spawn(fn ->
        Lock.with_lock(
          key,
          fn -> send(parent, {:step, :b_entered}) end,
          lock_name,
          table: table_name
        )
      end)

    on_exit(fn -> if Process.alive?(waiter_b), do: Process.exit(waiter_b, :kill) end)
    assert_eventually(fn -> Lock.waiter_count(key, lock_name) == 1 end)
    refute_receive {:step, :b_entered}, 50

    # 4. Waiter C queues behind B; then Waiter B dies while queued.
    spawn_link(fn ->
      Lock.with_lock(
        key,
        fn -> send(parent, {:step, :c_entered}) end,
        lock_name,
        table: table_name
      )
    end)

    assert_eventually(fn -> Lock.waiter_count(key, lock_name) == 2 end)
    Process.exit(waiter_b, :kill)
    assert_eventually(fn -> Lock.waiter_count(key, lock_name) == 1 end)

    # 5. Release Holder A -> Waiter C acquires strictly after A exits.
    send(holder_a, :release_a)
    assert_receive {:step, :a_exiting}, 1_000
    assert_receive {:step, :c_entered}, 1_000
    refute_receive {:step, :b_entered}, 50

    # 6. Unavailable lock server returns {:error, :lock_unavailable} cleanly without crashing.
    dead_pid = spawn(fn -> :ok end)
    assert_eventually(fn -> not Process.alive?(dead_pid) end)
    assert {:error, :lock_unavailable} = Lock.with_lock(key, fn -> :never end, dead_pid)
  end

  @tag :tmp_dir
  test "new metadata files default to 0600, custom modes survive atomic_write, and non-corrupt wake errors are not mislabeled corrupt",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "mode-default-agent"
    :ok = AgentMetadata.create(id, %{name: "restricted", project_root: "/tmp/priv"})
    meta_path = AgentMetadata.path(id)

    # Newly created metadata.json starts with restrictive 0600 permissions.
    assert Bitwise.band(File.stat!(meta_path).mode, 0o777) == 0o600

    # Custom existing mode (0640) is preserved across update/2 and save/2.
    File.chmod!(meta_path, 0o640)
    :ok = AgentMetadata.update(id, %{name: "restricted-v2"})
    assert Bitwise.band(File.stat!(meta_path).mode, 0o777) == 0o640

    # Non-corrupt wake failure (:eisdir) reports metadata error, NOT corrupt metadata.
    {:ok, agent} = Agents.create()
    dir_id = agent.id
    cleanup_agent(dir_id)
    {:ok, _} = Agents.close(dir_id)

    dir_meta_path = AgentMetadata.path(dir_id)
    File.rm!(dir_meta_path)
    File.mkdir_p!(dir_meta_path)

    capture_log(fn ->
      assert {:error, wake_err} = Agents.submit(dir_id, "wake eisdir")
      assert is_binary(wake_err)
      assert wake_err =~ "metadata error"
      refute wake_err =~ "corrupt metadata"
      assert Registry.lookup(Brood.Server.AgentRegistry, dir_id) == []
    end)
  end

  test "Lock acquire retry with the same caller token is idempotent after a crash-before-reply" do
    uniq = System.unique_integer([:positive])
    table_name = :"brood_lock_idemp_table_#{uniq}"
    lock_name = :"brood_lock_idemp_srv_#{uniq}"

    _sup =
      start_supervised!(
        {TestLockSupervisor, table: table_name, lock_name: lock_name},
        id: {:lock_idemp_sup, uniq}
      )

    key = {:idemp_key, uniq}
    token = make_ref()

    # Simulate Lock having inserted ownership into ETS just before crashing prior to reply.
    :ets.insert(table_name, {key, self(), token})
    old_pid = Process.whereis(lock_name)
    Process.exit(old_pid, :kill)

    assert_eventually(fn ->
      pid = Process.whereis(lock_name)
      is_pid(pid) and pid != old_pid
    end)

    # Retrying with the exact same caller token succeeds immediately (no self-deadlock).
    assert :ok = GenServer.call(lock_name, {:acquire, key, token}, 1_000)

    # Another process still blocks until self() releases the token.
    parent = self()

    spawn_link(fn ->
      Lock.with_lock(
        key,
        fn -> send(parent, :peer_acquired) end,
        lock_name,
        table: table_name
      )
    end)

    assert_eventually(fn -> Lock.waiter_count(key, lock_name) == 1 end)
    refute_receive :peer_acquired, 50

    assert :ok = GenServer.call(lock_name, {:release, key, token}, 1_000)
    assert_receive :peer_acquired, 1_000
  end

  @tag :tmp_dir
  test "rejected submit on corrupt metadata leaves no inbox.enqueued in journal, preserves pending question, and manual compact fails closed",
       %{tmp_dir: tmp} do
    isolate_state(tmp)
    id = "no-ghost-enqueue"

    :ok =
      AgentMetadata.create(id, %{
        name: "clean-reject",
        project_root: "/tmp/clean-reject"
      })

    # Seed enough transcript messages so Compaction.needed?/1 is true.
    for n <- 1..8 do
      role = if rem(n, 2) == 1, do: "user", else: "assistant"
      :ok = ConversationStore.append_message(%{role: role, text: "turn #{n}"}, id)
    end

    parent = self()

    {:ok, conv} =
      Conversation.start_link(
        name: nil,
        agent_id: id,
        inference: fn _messages, _settings ->
          send(parent, :unexpected_inference)
          {:ok, %{text: "should not run"}}
        end
      )

    on_exit(fn -> if Process.alive?(conv), do: GenServer.stop(conv) end)

    # Attach a pending question before corrupting metadata.
    {:ok, question} =
      Brood.Server.Question.normalize(%{
        question: "Continue?",
        options: [%{label: "Yes"}, %{label: "No"}]
      })

    :ok = GenServer.call(conv, {:ask, question})
    assert Conversation.snapshot(conv).pending_question != nil

    journal_before = File.read!(ConversationStore.path(id))

    # Corrupt metadata.json on disk.
    File.write!(AgentMetadata.path(id), "{broken")

    capture_log(fn ->
      # Submit fails closed BEFORE clearing pending_question or journaling inbox.enqueued.
      assert {:error, err} = Conversation.submit("Yes", conv)
      assert err =~ "corrupt"
      refute_receive :unexpected_inference, 100

      assert File.read!(ConversationStore.path(id)) == journal_before
      assert ConversationStore.journaled_inbox(id) == []
      assert Conversation.snapshot(conv).pending_question != nil

      # Manual compaction also fails closed on corrupt metadata.
      assert {:error, compact_err} = Conversation.compact(nil, conv)
      assert compact_err =~ "corrupt"
      assert {:error, agent_compact_err} = Conversation.request_agent_compact(nil, conv)
      assert agent_compact_err =~ "corrupt"
      refute_receive :unexpected_inference, 100
    end)

    # AgentMetadata.save/2 always forces the persisted id to match the target agent id.
    forced_id = "forced-id-agent"
    assert :ok = AgentMetadata.save(forced_id, %{id: "wrong-id", name: "forced"})
    assert {:ok, loaded} = AgentMetadata.load_strict(forced_id)
    assert loaded.id == forced_id
    assert loaded.name == "forced"
  end
end
