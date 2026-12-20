defmodule Brood.Server.DispatchTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Dispatch

  test "returns the current auth report through the transport-neutral handler" do
    assert %{auth: auth} = Dispatch.handle(%{"id" => "auth-1", "method" => "auth.status"})
    assert is_map(auth)
  end

  test "auth.import refuses every provider with a clear error" do
    for provider <- ["claude_code", "muse_code", "codex", "xai", "anthropic"] do
      assert %{error: reason} =
               Dispatch.handle(%{
                 "id" => "import-#{provider}",
                 "method" => "auth.import",
                 "params" => %{"provider" => provider, "contents" => ~s({"token":"x"})}
               })

      assert reason == "#{provider} has no importable login"
    end
  end

  test "auth.set stores a TypeSafe key without selecting a conversation model" do
    dir =
      Path.join(System.tmp_dir!(), "brood-auth-set-#{System.unique_integer([:positive])}")

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_key = System.get_env("TYPESAFE_API_KEY")
    File.mkdir_p!(dir)
    System.put_env("BROOD_STATE_DIR", dir)
    System.delete_env("TYPESAFE_API_KEY")

    on_exit(fn ->
      if previous_state,
        do: System.put_env("BROOD_STATE_DIR", previous_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if previous_key,
        do: System.put_env("TYPESAFE_API_KEY", previous_key),
        else: System.delete_env("TYPESAFE_API_KEY")

      File.rm_rf(dir)
    end)

    result =
      Dispatch.handle(%{
        "id" => "auth-ts",
        "method" => "auth.set",
        "params" => %{"provider" => "typesafe", "key" => "ts-secret"}
      })

    refute Map.has_key?(result, :error)
    assert result.provider == "typesafe"
    refute match?(%{provider: _, model: _}, result[:default_model])

    assert {:ok, %{key: "ts-secret", source: :stored}} =
             Brood.Server.Credentials.resolve("typesafe")
  end

  test "reports the running server version" do
    assert %{version: "v" <> _rest} =
             Dispatch.handle(%{"id" => "version-1", "method" => "server.version"})
  end

  test "returns protocol errors without a transport process" do
    assert %{error: "unknown_request"} =
             Dispatch.handle(%{"id" => "bad", "method" => "not.a.method"})

    assert %{error: "unknown_request"} = Dispatch.handle(%{})
  end

  test "routes queue steering and editing requests" do
    missing_agent = "AAAAAAAAAAAAAAAAAAAAAA"

    for {id, method} <- [
          {"steer-1", "conversation.steer"},
          {"unqueue-1", "conversation.unqueue"},
          {"unsteer-1", "conversation.unsteer"}
        ] do
      assert %{error: "unknown agent"} =
               Dispatch.handle(%{
                 "id" => id,
                 "method" => method,
                 "params" => %{"agent_id" => missing_agent}
               })
    end
  end

  test "accepts terminal sends into channel-owned conversations" do
    # The owning channel (e.g. Telegram) mirrors the agent's reply through its
    # own event subscription regardless of what triggered the turn, so a
    # terminal send is an additional surface rather than a fork.
    {:ok, agent} = Brood.Server.Agents.create(channel_owner: "telegram")
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "send-chan",
               "method" => "conversation.send",
               "params" => %{"agent_id" => agent.id, "text" => "hi"}
             })

    assert Enum.any?(conversation.messages, &(&1.role == "user" and &1.text == "hi"))
  end

  test "agents.stop_all answers with the stop counts and a fresh scoped roster" do
    root = Path.join(System.tmp_dir!(), "stop-all-fresh-#{System.unique_integer([:positive])}")
    {:ok, agent} = Brood.Server.Agents.create(project_root: root)
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    assert %{stopped_runs: runs, stopped_jobs: jobs, agents: agents} =
             Dispatch.handle(%{"id" => "stop-all-1", "method" => "agents.stop_all"}, root)

    assert is_integer(runs) and runs >= 0
    assert is_integer(jobs) and jobs >= 0
    assert Enum.map(agents, & &1.id) == [agent.id]
    refute Enum.any?(agents, &(&1.status == "running"))
  end

  # The reply's roster replaces the asking terminal's list outright, so a stop
  # issued from one worktree must not hand it another worktree's agents.
  test "agents.stop_all answers with this connection's project only" do
    mine = Path.join(System.tmp_dir!(), "stop-all-mine-#{System.unique_integer([:positive])}")
    theirs = Path.join(System.tmp_dir!(), "stop-all-theirs-#{System.unique_integer([:positive])}")
    {:ok, here} = Brood.Server.Agents.create(project_root: mine)
    {:ok, elsewhere} = Brood.Server.Agents.create(project_root: theirs)

    on_exit(fn ->
      Brood.Server.Agents.delete(here.id)
      Brood.Server.Agents.delete(elsewhere.id)
    end)

    assert %{agents: agents} =
             Dispatch.handle(%{"id" => "stop-all-scope", "method" => "agents.stop_all"}, mine)

    ids = Enum.map(agents, & &1.id)
    assert here.id in ids
    refute elsewhere.id in ids
  end

  test "shares ready payload independently of a connection" do
    assert %{auth: auth, onboarded: onboarded} = Dispatch.ready_payload()
    assert is_map(auth)
    assert is_boolean(onboarded)
  end

  test "defaults.get and defaults.update edit install defaults only" do
    state_dir =
      Path.join(
        System.tmp_dir!(),
        "brood-dispatch-defaults-#{System.unique_integer([:positive])}"
      )

    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", state_dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
    end)

    assert %{defaults: defaults} =
             Brood.Server.Dispatch.handle(%{"id" => "d1", "method" => "defaults.get"})

    assert is_binary(defaults.provider)
    refute Map.has_key?(defaults, :permission_classifier)

    assert %{defaults: updated} =
             Brood.Server.Dispatch.handle(%{
               "id" => "d2",
               "method" => "defaults.update",
               "params" => %{
                 "fast_mode" => true,
                 "permission_mode" => "approve",
                 "classifier_provider" => "conversation",
                 "classifier_model" => "conversation"
               }
             })

    assert updated.fast_mode
    assert updated.permission_mode == "approve"
    refute Map.has_key?(updated, :permission_classifier)
    refute Map.has_key?(updated, :classifier_provider)

    assert %{defaults: again} =
             Brood.Server.Dispatch.handle(%{"id" => "d3", "method" => "defaults.get"})

    assert again.fast_mode
    assert again.permission_mode == "approve"

    {:ok, future} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(future.id) end)
    assert Brood.Server.AgentMetadata.load(future.id).fast_mode
  end

  @tag :tmp_dir
  test "agents.update can persist an accepted TUI model switch as the global default", %{
    tmp_dir: tmp
  } do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")
    end)

    {:ok, current} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(current.id) end)

    assert %{agent: switched, defaults: defaults} =
             Dispatch.handle(%{
               "id" => "global-model-1",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => current.id,
                 "provider" => "codex",
                 "model" => "gpt-5.6-terra",
                 "set_default" => true
               }
             })

    assert %{provider: "codex", model: "gpt-5.6-terra"} = switched
    assert %{provider: "codex", model: "gpt-5.6-terra"} = defaults

    # Cross the persistence boundary: a later conversation must load the
    # serialized install default instead of inheriting client-local state.
    {:ok, future} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(future.id) end)

    assert %{provider: "codex", model: "gpt-5.6-terra"} =
             Brood.Server.AgentMetadata.load(future.id)
  end

  test "agents.update pins a fresh agent and unpins it" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    refute Brood.Server.AgentMetadata.load(agent.id).pinned

    Dispatch.handle(%{
      "id" => "pin-1",
      "method" => "agents.update",
      "params" => %{"agent_id" => agent.id, "pinned" => true}
    })

    assert Brood.Server.AgentMetadata.load(agent.id).pinned

    Dispatch.handle(%{
      "id" => "pin-2",
      "method" => "agents.update",
      "params" => %{"agent_id" => agent.id, "pinned" => false}
    })

    refute Brood.Server.AgentMetadata.load(agent.id).pinned
  end

  test "agents.archive hides an agent from the roster and can restore it" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    assert %{ok: true} =
             Dispatch.handle(%{
               "id" => "archive-1",
               "method" => "agents.archive",
               "params" => %{"agent_id" => agent.id}
             })

    assert Brood.Server.AgentMetadata.load(agent.id).archived

    assert %{ok: true} =
             Dispatch.handle(%{
               "id" => "archive-2",
               "method" => "agents.archive",
               "params" => %{"agent_id" => agent.id, "archived" => false}
             })

    refute Brood.Server.AgentMetadata.load(agent.id).archived
  end

  test "window_conversation returns the newest limit and reports omitted history" do
    conversation = %{
      messages: Enum.map(1..10, fn n -> %{role: "user", text: Integer.to_string(n)} end)
    }

    windowed = Dispatch.window_conversation(conversation, %{"limit" => 3})
    assert Enum.map(windowed.messages, & &1.text) == ["8", "9", "10"]
    assert windowed.history_total == 10
    assert windowed.history_omitted == 7
    assert windowed.has_more
  end

  test "window_conversation before walks older pages without dropping totals" do
    conversation = %{
      messages: Enum.map(1..10, fn n -> %{role: "user", text: Integer.to_string(n)} end)
    }

    page = Dispatch.window_conversation(conversation, %{"limit" => 3, "before" => 3})
    assert Enum.map(page.messages, & &1.text) == ["5", "6", "7"]
    assert page.history_total == 10
    assert page.history_omitted == 4
    assert page.has_more

    oldest = Dispatch.window_conversation(conversation, %{"limit" => 3, "before" => 9})
    assert Enum.map(oldest.messages, & &1.text) == ["1"]
    assert oldest.history_omitted == 0
    refute oldest.has_more
  end

  test "large snapshots page by encoded size even with no explicit row limit" do
    row = %{role: "user", text: String.duplicate("x", 4_500_000)}
    snapshot = %{messages: [row, row, row]}
    page = Dispatch.window_conversation(snapshot, %{})
    assert page.history_total == 3
    assert page.history_omitted > 0
    assert page.messages != []

    older =
      Dispatch.window_conversation(snapshot, %{"before" => length(page.messages), "limit" => 10})

    assert older.messages ++ page.messages == snapshot.messages
    assert older.history_omitted == 0
  end

  test "window_conversation without a limit keeps the full transcript" do
    conversation = %{messages: [%{role: "user", text: "only"}]}
    full = Dispatch.window_conversation(conversation, %{})
    assert full.messages == conversation.messages
    assert full.history_total == 1
    assert full.history_omitted == 0
    refute full.has_more
  end

  test "conversation.get honors limit on the wire" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    {:ok, snapshot} = Brood.Server.Agents.snapshot(agent.id)
    # A brand-new agent is empty; the window fields must still be present so
    # the terminal can treat "no history" as a finished tail, not a missing key.
    assert %{conversation: conversation} =
             Dispatch.handle(%{
               "id" => "get-tail",
               "method" => "conversation.get",
               "params" => %{"agent_id" => agent.id, "limit" => 50}
             })

    assert conversation.history_total == length(snapshot.messages)
    assert conversation.history_omitted == 0
    assert conversation.has_more == false
    assert conversation.messages == snapshot.messages
  end

  test "secret.submit stores the value and never echoes it" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    {:ok, payload} =
      Brood.Server.SecretRequest.normalize(%{name: "EXA_API_KEY", prompt: "Exa"})

    assert :ok = Brood.Server.Agents.post_secret(agent.id, payload)

    result =
      Dispatch.handle(%{
        "id" => "sec-1",
        "method" => "secret.submit",
        "params" => %{
          "agent_id" => agent.id,
          "name" => "EXA_API_KEY",
          "value" => "sk-dispatch-secret"
        }
      })

    assert result.stored == true
    assert result.name == "EXA_API_KEY"
    refute inspect(result) =~ "sk-dispatch-secret"
    assert {:ok, "sk-dispatch-secret"} = Brood.Server.Secrets.fetch("EXA_API_KEY")
  end

  test "secret.submit rejects a stale or mismatched name" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    result =
      Dispatch.handle(%{
        "id" => "sec-2",
        "method" => "secret.submit",
        "params" => %{"agent_id" => agent.id, "name" => "EXA_API_KEY", "value" => "nope"}
      })

    assert result.error =~ "no secret request pending"
    refute inspect(result) =~ "nope"
  end

  test "worktree.list includes a pull request when gh resolves the branch" do
    repo = worktree_repo!()
    previous = Application.get_env(:brood_server, :gh_runner)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:brood_server, :gh_runner, previous),
        else: Application.delete_env(:brood_server, :gh_runner)
    end)

    {branch_out, 0} = System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"], cd: repo)
    branch = String.trim(branch_out)

    Application.put_env(:brood_server, :gh_runner, fn args, _cd ->
      assert "list" in args

      {:ok,
       Jason.encode!([
         %{
           number: 42,
           title: "From list",
           url: "https://github.com/o/r/pull/42",
           state: "OPEN",
           headRefName: branch
         }
       ])}
    end)

    assert %{worktrees: [tree | _]} =
             Dispatch.handle(%{"id" => "wt-pr-1", "method" => "worktree.list"}, repo)

    assert tree.branch == branch
    assert tree.pr.number == 42
    assert tree.pr.url == "https://github.com/o/r/pull/42"
  end

  test "worktree.list leaves pr nil when gh is unavailable" do
    repo = worktree_repo!()
    previous_exec = Application.get_env(:brood_server, :gh_executable)
    previous_runner = Application.get_env(:brood_server, :gh_runner)

    on_exit(fn ->
      if previous_exec,
        do: Application.put_env(:brood_server, :gh_executable, previous_exec),
        else: Application.delete_env(:brood_server, :gh_executable)

      if previous_runner,
        do: Application.put_env(:brood_server, :gh_runner, previous_runner),
        else: Application.delete_env(:brood_server, :gh_runner)
    end)

    Application.delete_env(:brood_server, :gh_runner)
    Application.put_env(:brood_server, :gh_executable, fn _name -> nil end)

    assert %{worktrees: [tree | _]} =
             Dispatch.handle(%{"id" => "wt-pr-2", "method" => "worktree.list"}, repo)

    assert tree.pr == nil
  end

  test "processes.list includes a job started through BackgroundJobs" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    {:ok, job} =
      Brood.Server.BackgroundJobs.start(agent.id, "suite", fn -> Process.sleep(:infinity) end)

    on_exit(fn -> Brood.Server.BackgroundJobs.cancel(agent.id, job.id) end)

    assert %{jobs: jobs} = Dispatch.handle(%{"id" => "proc-list", "method" => "processes.list"})
    listed = Enum.find(jobs, &(&1.id == job.id))
    assert listed.label == "suite"
    assert listed.agent_id == agent.id
    assert listed.status == "running"
  end

  test "mcp.set then mcp.list includes the server and mcp.delete removes it" do
    id = "echo-dispatch-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      Brood.Server.MCP.Manager.delete(id)
    end)

    assert %{servers: servers} =
             Dispatch.handle(%{
               "id" => "mcp-set",
               "method" => "mcp.set",
               "params" => %{"id" => id, "config" => %{"command" => "echo", "args" => []}}
             })

    assert Enum.any?(servers, &(&1.id == id))

    assert %{servers: listed, status: status} =
             Dispatch.handle(%{"id" => "mcp-list", "method" => "mcp.list"})

    assert Enum.any?(listed, &(&1.id == id))
    assert is_list(status)

    assert %{servers: remaining} =
             Dispatch.handle(%{
               "id" => "mcp-delete",
               "method" => "mcp.delete",
               "params" => %{"id" => id}
             })

    refute Enum.any?(remaining, &(&1.id == id))

    listed = Dispatch.handle(%{"id" => "mcp-list-2", "method" => "mcp.list"})
    refute Enum.any?(listed.servers, &(&1.id == id))
  end

  test "mcp.set with an invalid config returns an error and does not persist" do
    id = "bad-dispatch-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      Brood.Server.MCP.Manager.delete(id)
    end)

    assert %{error: reason} =
             Dispatch.handle(%{
               "id" => "mcp-bad",
               "method" => "mcp.set",
               "params" => %{"id" => id, "config" => %{}}
             })

    assert reason

    listed = Dispatch.handle(%{"id" => "mcp-bad-list", "method" => "mcp.list"})
    refute Enum.any?(listed.servers, &(&1.id == id))
  end

  test "processes.stop cancels the named background job" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    {:ok, job} =
      Brood.Server.BackgroundJobs.start(agent.id, "one-shot", fn -> Process.sleep(:infinity) end)

    on_exit(fn -> Brood.Server.BackgroundJobs.cancel(agent.id, job.id) end)

    assert :ok =
             Dispatch.handle(%{
               "id" => "proc-stop",
               "method" => "processes.stop",
               "params" => %{"agent_id" => agent.id, "job_id" => job.id}
             })

    stopped = Enum.find(Brood.Server.BackgroundJobs.list(agent.id), &(&1.id == job.id))
    assert stopped.status == "cancelled"
  end

  test "schedules.list returns JSON-encodable watches and schedules.cancel removes them" do
    {:ok, agent} = Brood.Server.Agents.create()
    on_exit(fn -> Brood.Server.Agents.delete(agent.id) end)

    name = "dispatch-watch-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Scheduler.watch(name, "echo ok",
        agent_id: agent.id,
        interval: 60_000,
        on: {:match, "^completed:"}
      )

    on_exit(fn -> Scheduler.cancel(name, agent_id: agent.id) end)

    result = Dispatch.handle(%{"id" => "sched-list", "method" => "schedules.list"})
    assert is_list(result.schedules)
    assert encoded = Jason.encode!(result)
    assert encoded =~ name

    entry = Enum.find(result.schedules, &(&1.name == name and &1.agent_id == agent.id))
    assert entry
    assert entry.kind == "watch"
    assert entry.on == "match:^completed:"

    assert :ok =
             Dispatch.handle(%{
               "id" => "sched-cancel",
               "method" => "schedules.cancel",
               "params" => %{"name" => name, "agent_id" => agent.id}
             })

    after_cancel = Dispatch.handle(%{"id" => "sched-list-2", "method" => "schedules.list"})
    refute Enum.any?(after_cancel.schedules, &(&1.name == name and &1.agent_id == agent.id))
  end

  test "auth.delete runs CLI logout for codex and returns actionable CLI guidance for other CLI providers" do
    dir =
      Path.join(System.tmp_dir!(), "brood-dispatch-logout-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    fake_codex = Path.join(dir, "codex")
    File.write!(fake_codex, "#!/bin/sh\nexit 0\n")
    File.chmod!(fake_codex, 0o700)

    prev_exec = System.get_env("CODEX_EXECUTABLE")
    prev_logout = Application.get_env(:brood_server, :codex_logout_runner)
    prev_probe = Application.get_env(:brood_server, :codex_auth_probe)

    on_exit(fn ->
      if prev_exec,
        do: System.put_env("CODEX_EXECUTABLE", prev_exec),
        else: System.delete_env("CODEX_EXECUTABLE")

      if prev_logout,
        do: Application.put_env(:brood_server, :codex_logout_runner, prev_logout),
        else: Application.delete_env(:brood_server, :codex_logout_runner)

      if prev_probe,
        do: Application.put_env(:brood_server, :codex_auth_probe, prev_probe),
        else: Application.delete_env(:brood_server, :codex_auth_probe)

      File.rm_rf(dir)
    end)

    System.put_env("CODEX_EXECUTABLE", fake_codex)
    Application.put_env(:brood_server, :codex_auth_probe, fn _ -> {:error, :not_logged_in} end)
    Application.put_env(:brood_server, :codex_logout_runner, fn _ -> :ok end)

    assert %{provider: "codex", auth: %{}} =
             Dispatch.handle(%{
               "id" => "logout-codex-ok",
               "method" => "auth.delete",
               "params" => %{"provider" => "codex"}
             })

    Application.put_env(:brood_server, :codex_logout_runner, fn _ ->
      {:error, "logout refused"}
    end)

    assert %{error: "logout refused"} =
             Dispatch.handle(%{
               "id" => "logout-codex-err",
               "method" => "auth.delete",
               "params" => %{"provider" => "codex"}
             })

    assert %{error: claude_err} =
             Dispatch.handle(%{
               "id" => "logout-claude",
               "method" => "auth.delete",
               "params" => %{"provider" => "claude_code"}
             })

    assert claude_err =~ "claude auth logout"

    assert %{error: muse_err} =
             Dispatch.handle(%{
               "id" => "logout-muse",
               "method" => "auth.delete",
               "params" => %{"provider" => "muse_code"}
             })

    assert muse_err =~ "muse logout"
  end

  @tag :tmp_dir
  test "ready_payload exposes terminal_installed auto_restart flag from disk", %{tmp_dir: tmp} do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")
    end)

    installed_at = DateTime.utc_now() |> DateTime.to_iso8601()

    File.write!(
      Brood.Server.Update.installed_record_path(tmp),
      Jason.encode!(%{
        terminal_version: "v9.9.9",
        terminal_paths: ["/usr/local/bin/brood"],
        auto_restart: true,
        installed_at: installed_at
      })
    )

    assert %{
             terminal_installed: %{
               terminal_version: "v9.9.9",
               terminal_paths: ["/usr/local/bin/brood"],
               auto_restart: true,
               installed_at: ^installed_at
             }
           } = Dispatch.ready_payload()
  end

  @tag :tmp_dir
  test "daemon.restart_terminals broadcasts terminal_restart only for local state_dir/terminal-dev",
       %{tmp_dir: tmp} do
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")
    end)

    target = Path.join(tmp, "terminal-dev")
    expected_target = Path.join(Brood.Server.Paths.normalize_root(tmp), "terminal-dev")
    File.write!(target, "#!/bin/sh
")
    File.chmod!(target, 0o755)
    :ok = Brood.Server.Agents.subscribe(self())

    # Drain the initial roster snapshot sent on subscribe.
    receive do
      {:conversation_event, %{event: "agents.updated"}} -> :ok
    after
      500 -> :ok
    end

    assert %{broadcasted: true, target: ^expected_target} =
             Dispatch.handle(
               %{
                 "id" => "restart-all",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => target},
                 :local_transport => true
               },
               nil,
               "conn-initiator"
             )

    assert_receive {:conversation_event,
                    %{
                      event: "terminal_restart",
                      target: ^expected_target,
                      source_connection_id: "conn-initiator"
                    }},
                   500

    # Non-local callers are rejected and broadcast nothing.
    assert %{error: "local connection required"} =
             Dispatch.handle(
               %{
                 "id" => "restart-remote",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => target},
                 :local_transport => false
               },
               nil,
               "conn-remote"
             )

    refute_receive {:conversation_event, %{event: "terminal_restart"}}, 50

    # Relative, missing, arbitrary, and symlinked targets fail closed.
    assert %{error: "target must be an absolute path"} =
             Dispatch.handle(
               %{
                 "id" => "restart-rel",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => "./terminal-dev"},
                 :local_transport => true
               },
               nil,
               "conn-initiator"
             )

    assert %{error: "target binary not found"} =
             Dispatch.handle(
               %{
                 "id" => "restart-missing",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => Path.join(tmp, "missing-bin")},
                 :local_transport => true
               },
               nil,
               "conn-initiator"
             )

    evil_dir = Path.join(tmp, "tmp")
    File.mkdir_p!(evil_dir)
    evil = Path.join(evil_dir, "evil.sh")
    File.write!(evil, "#!/bin/sh
")
    File.chmod!(evil, 0o755)

    assert %{error: "target must be state_dir/terminal-dev"} =
             Dispatch.handle(
               %{
                 "id" => "restart-arbitrary",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => evil},
                 :local_transport => true
               },
               nil,
               "conn-initiator"
             )

    link_to_target = Path.join(tmp, "link-terminal-dev")
    File.ln_s!(target, link_to_target)

    assert %{error: "target must not be a symlink"} =
             Dispatch.handle(
               %{
                 "id" => "restart-symlink-alias",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => link_to_target},
                 :local_transport => true
               },
               nil,
               "conn-initiator"
             )

    File.rm!(target)
    File.ln_s!(evil, target)

    assert %{error: "target must not be a symlink"} =
             Dispatch.handle(
               %{
                 "id" => "restart-symlink-target",
                 "method" => "daemon.restart_terminals",
                 "params" => %{"target" => target},
                 :local_transport => true
               },
               nil,
               "conn-initiator"
             )

    refute_receive {:conversation_event, %{event: "terminal_restart"}}, 50
  end

  defp worktree_repo! do
    tmp = Path.join(System.tmp_dir!(), "brood-dispatch-wt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: tmp, stderr_to_stdout: true)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@brood.local"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "user.name", "Dispatch Test"], cd: tmp)
    {_, 0} = System.cmd("git", ["config", "commit.gpgsign", "false"], cd: tmp)
    File.write!(Path.join(tmp, "README.txt"), "baseline\n")
    {_, 0} = System.cmd("git", ["add", "-A"], cd: tmp)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "baseline"], cd: tmp)
    tmp
  end

  test "agents.update and defaults.update validate persistent effort eligibility" do
    alias Brood.Server.Codex
    previous_probe = Application.get_env(:brood_server, :codex_auth_probe)

    Application.put_env(:brood_server, :codex_auth_probe, fn _path ->
      {:ok, "Logged in using ChatGPT\n"}
    end)

    defaults_path = Path.join(System.fetch_env!("BROOD_STATE_DIR"), "defaults.json")
    previous_defaults = if File.exists?(defaults_path), do: File.read!(defaults_path), else: nil

    Codex.clear_discovered_models()

    on_exit(fn ->
      Codex.clear_discovered_models()

      if previous_defaults do
        File.write!(defaults_path, previous_defaults)
      else
        File.rm(defaults_path)
      end

      if previous_probe,
        do: Application.put_env(:brood_server, :codex_auth_probe, previous_probe),
        else: Application.delete_env(:brood_server, :codex_auth_probe)
    end)

    catalog_json =
      Jason.encode!(%{
        "models" => [
          %{
            "slug" => "gpt-6.2-sol",
            "visibility" => "list",
            "context_window" => 272_000,
            "supported_reasoning_levels" => [%{"effort" => "medium"}, %{"effort" => "persistent"}]
          },
          %{
            "slug" => "gpt-6.2-luna",
            "visibility" => "list",
            "context_window" => 272_000,
            "supported_reasoning_levels" => [%{"effort" => "medium"}]
          }
        ]
      })

    assert {:ok, _} =
             Codex.list_models(
               codex_executable: "/fake/codex",
               models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
               remember_discovered: true
             )

    {:ok, agent} = Brood.Server.Agents.create()

    assert %{error: err1} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pu1",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => agent.id,
                 "provider" => "codex",
                 "model" => "gpt-6.2-luna",
                 "effort" => "persistent"
               }
             })

    assert err1 =~ "does not advertise persistent"

    assert %{agent: updated_agent} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pu2",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => agent.id,
                 "provider" => "codex",
                 "model" => "gpt-6.2-sol",
                 "effort" => "persistent"
               }
             })

    assert updated_agent.effort == "persistent"

    assert %{error: err2} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pd1",
               "method" => "defaults.update",
               "params" => %{
                 "provider" => "anthropic",
                 "model" => "claude-sonnet-4-6",
                 "effort" => "persistent"
               }
             })

    assert err2 =~ "per-agent only"

    assert %{error: err3} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pd2",
               "method" => "defaults.update",
               "params" => %{
                 "provider" => "codex",
                 "model" => "gpt-6.2-sol",
                 "effort" => "persistent"
               }
             })

    assert err3 =~ "per-agent only"

    # B1: /model (agents.update with set_default: true) away from a persistent Codex agent
    # to a non-persistent Codex model AND to Anthropic succeeds cleanly and updates both agent and defaults.
    assert %{agent: moved_codex} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pd3",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => agent.id,
                 "provider" => "codex",
                 "model" => "gpt-6.2-luna",
                 "set_default" => true
               }
             })

    assert moved_codex.model == "gpt-6.2-luna"
    refute moved_codex.effort == "persistent"

    assert %{defaults: luna_defaults} =
             Brood.Server.Dispatch.handle(%{"id" => "pd4", "method" => "defaults.get"})

    assert luna_defaults.model == "gpt-6.2-luna"
    refute luna_defaults.effort == "persistent"

    # Re-enable persistent on agent, then switch away to Anthropic with set_default: true
    assert %{agent: persisted_again} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pd5",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => agent.id,
                 "provider" => "codex",
                 "model" => "gpt-6.2-sol",
                 "effort" => "persistent"
               }
             })

    assert persisted_again.effort == "persistent"

    assert %{agent: moved_claude} =
             Brood.Server.Dispatch.handle(%{
               "id" => "pd6",
               "method" => "agents.update",
               "params" => %{
                 "agent_id" => agent.id,
                 "provider" => "anthropic",
                 "model" => "claude-sonnet-4-6",
                 "set_default" => true
               }
             })

    assert moved_claude.provider == "anthropic"
    refute moved_claude.effort == "persistent"

    assert %{defaults: claude_defaults} =
             Brood.Server.Dispatch.handle(%{"id" => "pd7", "method" => "defaults.get"})

    assert claude_defaults.provider == "anthropic"
    assert claude_defaults.model == "claude-sonnet-4-6"
    refute claude_defaults.effort == "persistent"
  end
end
