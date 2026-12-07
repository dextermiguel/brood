defmodule Brood.Server.MuseCodeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Credentials, MuseCode}
  alias Brood.Server.Provider.Router

  setup do
    old_key = System.get_env("META_API_KEY")
    old_state = System.get_env("BROOD_STATE_DIR")
    old_muse_dir = System.get_env("MUSE_CONFIG_DIR")
    old_muse_exe = System.get_env("MUSE_EXECUTABLE")
    old_home = System.get_env("HOME")
    old_muse_auth = System.get_env("MUSE_AUTH_PATH")
    old_xdg = System.get_env("XDG_CONFIG_HOME")
    state = Path.join(System.tmp_dir!(), "muse-code-test-#{System.unique_integer([:positive])}")
    muse_dir = Path.join(state, "fake-muse-home")
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("HOME", state)
    System.put_env("MUSE_CONFIG_DIR", muse_dir)
    System.put_env("MUSE_EXECUTABLE", "/bin/sh")
    System.delete_env("META_API_KEY")
    System.delete_env("MUSE_AUTH_PATH")
    System.delete_env("XDG_CONFIG_HOME")
    File.mkdir_p!(state)
    File.mkdir_p!(muse_dir)
    File.mkdir_p!(Path.join([state, ".config", "muse"]))
    File.write!(Path.join([state, ".config", "muse", "auth.json"]), ~s({"accessToken":"test"}))

    on_exit(fn ->
      if old_key,
        do: System.put_env("META_API_KEY", old_key),
        else: System.delete_env("META_API_KEY")

      if old_state,
        do: System.put_env("BROOD_STATE_DIR", old_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if old_muse_dir,
        do: System.put_env("MUSE_CONFIG_DIR", old_muse_dir),
        else: System.delete_env("MUSE_CONFIG_DIR")

      if old_muse_exe,
        do: System.put_env("MUSE_EXECUTABLE", old_muse_exe),
        else: System.delete_env("MUSE_EXECUTABLE")

      if old_home,
        do: System.put_env("HOME", old_home),
        else: System.delete_env("HOME")

      if old_muse_auth,
        do: System.put_env("MUSE_AUTH_PATH", old_muse_auth),
        else: System.delete_env("MUSE_AUTH_PATH")

      if old_xdg,
        do: System.put_env("XDG_CONFIG_HOME", old_xdg),
        else: System.delete_env("XDG_CONFIG_HOME")

      File.rm_rf(state)
    end)

    %{state: state, muse_dir: muse_dir}
  end

  defp lines(events) do
    Enum.map_join(events, "\n", &Jason.encode!/1) <> "\n"
  end

  test "list_models reports catalog when executable exists" do
    assert {:ok, %{models: models, source: :muse_code}} =
             MuseCode.list_models(executable: "/bin/sh")

    assert Enum.any?(models, &(&1.model == "muse-spark-1.3"))
    assert Enum.any?(models, &(&1.model == "muse-spark-1.3-contributor"))
  end

  test "list_models fails with helpful error when executable missing" do
    assert {:error, {:credentials, reason}} =
             MuseCode.list_models(executable: nil)

    assert reason =~ "Muse Code is not installed"
  end

  test "context_limit reports 1M for muse models" do
    assert MuseCode.context_limit("muse-spark-1.3") == 1_048_576
    assert MuseCode.context_limit("muse-spark-1.3-contributor") == 1_048_576
  end

  test "Router supports muse_code and returns default model" do
    assert Router.supported?("muse_code") == true
    assert %{model: "muse-spark-1.3"} = Router.provider_default_model("muse_code")
    assert Router.context_limit("muse_code", "muse-spark-1.3") == 1_048_576
  end

  test "available_models includes muse_code in the picker catalog" do
    models = Router.available_models(executable: "/bin/sh")
    assert Enum.any?(models, &(&1.provider == "muse_code" and &1.model == "muse-spark-1.3"))

    assert Enum.any?(
             models,
             &(&1.provider == "muse_code" and &1.model == "muse-spark-1.3-contributor")
           )
  end

  test "Credentials.resolve finds ~/.config/muse/auth.json" do
    assert Credentials.muse_credentials_path() =~ ~r|\.config/muse/auth\.json$|

    System.put_env("MUSE_AUTH_PATH", "")
    assert Credentials.muse_credentials_path() =~ ~r|\.config/muse/auth\.json$|

    System.put_env("MUSE_AUTH_PATH", "rel/muse/auth.json")
    assert Path.type(Credentials.muse_credentials_path()) == :absolute
    assert String.ends_with?(Credentials.muse_credentials_path(), "/rel/muse/auth.json")
    System.delete_env("MUSE_AUTH_PATH")
  end

  test "complete without a credential names Muse Code and the sign-in command once" do
    File.rm!(Path.join([System.get_env("HOME"), ".config", "muse", "auth.json"]))
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               executable: "/bin/sh",
               brood_executable: "/bin/sh"
             )

    assert error =~ "Muse Code"
    assert error =~ "no usable credential"
    assert error =~ "META_API_KEY"
    assert error =~ "metered API billing"
    assert length(String.split(error, "muse login")) == 2
    refute error =~ "export META_API_KEY"
  end

  test "an injected Muse executable runs when discovery would miss it" do
    previous_exe = System.get_env("MUSE_EXECUTABLE")
    previous_path = System.get_env("PATH")
    System.delete_env("MUSE_EXECUTABLE")
    System.put_env("PATH", "/usr/bin:/bin")

    on_exit(fn ->
      if previous_exe,
        do: System.put_env("MUSE_EXECUTABLE", previous_exe),
        else: System.delete_env("MUSE_EXECUTABLE")

      System.put_env("PATH", previous_path)
    end)

    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "ok"},
            "stream" => %{"kind" => "session", "id" => "muse-injected"}
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "ok"}} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )
  end

  test "a missing Muse executable reports not-installed without a sign-in command" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               executable: nil,
               brood_executable: "/bin/sh"
             )

    assert error =~ "not installed"
    refute error =~ "muse login"
  end

  test "complete builds isolated invocation with settings.json and streams response" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      refute "--settings-path" in invocation.args
      assert "exec" in invocation.args
      assert "--json" in invocation.args
      assert "--yolo" in invocation.args
      assert "--disable-shell" in invocation.args
      assert "--disable-write" in invocation.args
      assert "--disable-web-tools" in invocation.args
      assert "--prompt-file" in invocation.args

      env = Map.new(invocation.env)
      assert is_binary(env["XDG_CONFIG_HOME"])
      assert env["MUSE_AUTH_PATH"] == Credentials.muse_credentials_path()
      refute File.exists?(Path.join([env["XDG_CONFIG_HOME"], "muse", "auth.json"]))
      settings_path = Path.join([env["XDG_CONFIG_HOME"], "muse", "settings.json"])
      assert File.exists?(settings_path)
      settings = File.read!(settings_path) |> Jason.decode!()
      assert %{"mcp_servers" => %{"brood" => brood_cfg}} = settings
      assert brood_cfg["transport"] == "stdio"
      assert brood_cfg["args"] |> hd() == "__mcp_stdio"

      assert File.exists?(invocation.stdin)
      prompt_content = File.read!(invocation.stdin)
      assert prompt_content =~ "ping"

      send(parent, {:invocation_checked, invocation})

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "Hello from "},
            "stream" => %{"kind" => "session", "id" => "muse-sess-123"}
          },
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "Muse Code!"}
          }
        ])
      )

      {:ok, 0}
    end

    deltas = Agent.start_link(fn -> [] end) |> elem(1)
    on_delta = fn chunk -> Agent.update(deltas, &[chunk | &1]) end

    opts = [
      agent_id: "agent-1",
      model: "muse-spark-1.2",
      effort: "medium",
      executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               on_delta,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert_received {:invocation_checked, _invocation}
    assert result.provider == "muse_code"
    assert result.model == "muse-spark-1.2"
    assert result.text == "Hello from Muse Code!"
    assert result.provider_session.session_id == "muse-sess-123"

    received_deltas = Agent.get(deltas, & &1) |> Enum.reverse() |> Enum.join()
    assert received_deltas == "Hello from Muse Code!"
  end

  test "complete points MUSE_AUTH_PATH directly at the user's file without copying" do
    custom_auth = Path.join(System.get_env("HOME"), "custom-muse-auth.json")
    File.write!(custom_auth, ~s({"accessToken":"custom"}))
    System.put_env("MUSE_AUTH_PATH", custom_auth)

    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      env = Map.new(invocation.env)
      send(parent, {:env, env})

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "ok"},
            "stream" => %{"kind" => "session", "id" => "muse-direct"}
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "ok"}} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-direct-auth",
               executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )

    assert_received {:env, env}
    assert env["MUSE_AUTH_PATH"] == custom_auth
    refute File.exists?(Path.join([env["XDG_CONFIG_HOME"], "muse", "auth.json"]))
  end

  test "complete omits MUSE_AUTH_PATH when using META_API_KEY without an auth file" do
    File.rm!(Credentials.muse_credentials_path())
    System.put_env("META_API_KEY", "test-meta-key")

    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      env = Map.new(invocation.env)
      send(parent, {:env, env})

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "ok"},
            "stream" => %{"kind" => "session", "id" => "muse-api"}
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "ok"}} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-api-key",
               executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )

    assert_received {:env, env}
    refute Map.has_key?(env, "MUSE_AUTH_PATH")
    assert env["META_API_KEY"] == "test-meta-key"
    refute File.exists?(Path.join([env["XDG_CONFIG_HOME"], "muse", "auth.json"]))
  end

  test "complete handles command failure with stderr details" do
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, _consume ->
      File.write!(invocation.stderr, "Error: authentication failed for Muse Code")
      {:ok, 1}
    end

    opts = [
      agent_id: "agent-1",
      model: "muse-spark-1.2",
      executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:error, error_msg} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert error_msg =~ "Muse Code exited with status 1"
    assert error_msg =~ "authentication failed"
  end

  test "existing provider sessions receive the full history in a fresh CLI session" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:invocation, invocation, File.read!(invocation.stdin)})

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "done"},
            "stream" => %{"kind" => "session", "id" => "real-uuid"}
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "muse-spark-1.3",
      executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner,
      provider_session: %{session_id: "real-uuid"}
    ]

    messages = [
      %{role: "user", text: "old question"},
      %{role: "assistant", text: "old answer"},
      %{role: "user", text: "new question"}
    ]

    assert {:ok, result} =
             MuseCode.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert_received {:invocation, invocation, prompt}
    refute "--no-session-log" in invocation.args
    refute "--session-id" in invocation.args

    assert prompt =~ "new question"
    assert prompt =~ "old question"
    assert prompt =~ "old answer"
    assert result.provider_session.session_id == "real-uuid"
  end

  test "run.terminal.completed supplies final text when no deltas streamed" do
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "payload_type" => "run.terminal.completed",
            "payload" => %{"text" => "final answer"},
            "stream" => %{"kind" => "session", "id" => "sess-1"}
          }
        ])
      )

      {:ok, 0}
    end

    test_pid = self()
    on_delta = fn chunk -> send(test_pid, {:delta, chunk}) end

    opts = [agent_id: "a", executable: "/bin/sh", brood_executable: "/bin/sh", run: runner]

    assert {:ok, result} =
             MuseCode.complete(
               [%{role: "user", text: "hi"}],
               repl,
               on_delta,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert result.text == "final answer"
    assert_received {:delta, "final answer"}
  end

  @muse_cli System.find_executable("muse")
  @tag skip: is_nil(@muse_cli)
  test "provider settings prevent goal and verification observer tasks in the installed CLI" do
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      env = Map.new(invocation.env)
      settings_path = Path.join([env["XDG_CONFIG_HOME"], "muse", "settings.json"])
      settings = settings_path |> File.read!() |> Jason.decode!()
      # No MCP process is needed for this offline echo-provider integration test.
      File.write!(settings_path, Jason.encode!(Map.put(settings, "mcp_servers", %{})))

      File.write!(invocation.stdin, "observer probe")
      # Echo rejects model selection; retain all production capability flags.
      args = Enum.take_while(invocation.args, &(&1 != "--model"))

      {output, status} =
        System.cmd(
          @muse_cli,
          args ++ ["--provider", "echo", "--no-session-log"],
          cd: invocation.cwd,
          env: invocation.env ++ [{"MUSE_NO_AUTO_UPDATE", "1"}],
          stderr_to_stdout: true
        )

      assert status == 0, output

      events =
        output
        |> String.split("\n")
        |> Enum.flat_map(fn line ->
          case Jason.decode(line) do
            {:ok, event} -> [event]
            _ -> []
          end
        end)

      assert Enum.any?(events, &(&1["payload_type"] == "run.terminal.completed"))

      refute Enum.any?(events, fn event ->
               get_in(event, ["payload", "event", "task_kind"]) in [
                 "reminder.agent.goal-reminder",
                 "reminder.agent.verify-reminder"
               ]
             end)

      Enum.each(events, fn event -> consume.(Jason.encode!(event) <> "\n") end)
      {:ok, status}
    end

    assert {:ok, %{text: "echo: observer probe"}} =
             MuseCode.complete(
               [%{role: "user", text: "observer probe"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )
  end

  test "complete disables the approval judge for tool authorization" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:invocation, invocation})

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "done"},
            "stream" => %{"kind" => "session", "id" => "sess-judge"}
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, _} =
             MuseCode.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )

    assert_received {:invocation, invocation}
    judge_index = Enum.find_index(invocation.args, &(&1 == "--approval-judge"))
    assert is_integer(judge_index)
    assert Enum.at(invocation.args, judge_index + 1) == "off"
  end

  test "MCP bridge emits canonical tool.started and tool.completed with code and description" do
    {:ok, repl} = AgentRepl.start_link([])
    parent = self()

    runner = fn invocation, consume ->
      env = Map.new(invocation.env)
      settings_path = Path.join([env["XDG_CONFIG_HOME"], "muse", "settings.json"])
      settings = File.read!(settings_path) |> Jason.decode!()
      args = settings["mcp_servers"]["brood"]["args"]
      [_mcp_cmd, host, port_str, token, _agent_id] = args
      port = String.to_integer(port_str)

      {:ok, socket} =
        :gen_tcp.connect(String.to_charlist(host), port, [:binary, packet: :line, active: false])

      req = %{
        id: 1,
        token: token,
        code: "ans = 21 * 2",
        description: "Calculate 21 * 2"
      }

      :ok = :gen_tcp.send(socket, Jason.encode!(req) <> "\n")
      {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
      assert %{"status" => "success", "output" => "42"} = Jason.decode!(line)
      :gen_tcp.close(socket)

      # Also feed stdout lifecycle intents and assert they do not emit spurious empty tool events
      consume.(
        lines([
          %{
            "payload_type" => "task.lifecycle.side_effect_intent",
            "payload" => %{
              "event" => %{
                "operation" => "tool:bash",
                "idempotency_key" => "tool:spurious",
                "task_id" => "task-1"
              }
            },
            "stream" => %{"kind" => "session", "id" => "sess-2"}
          },
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "done"},
            "stream" => %{"kind" => "session", "id" => "sess-2"}
          },
          %{
            "payload_type" => "tool.result",
            "payload" => %{
              "call_id" => "spurious",
              "correlation_facts" => %{"outcome" => "success", "tool_name" => "bash"},
              "text" => "spurious output"
            },
            "stream" => %{"kind" => "session", "id" => "sess-2"}
          }
        ])
      )

      {:ok, 0}
    end

    on_tool = fn event -> send(parent, {:tool, event}) end

    opts = [
      agent_id: "agent-mcp",
      executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             MuseCode.complete(
               [%{role: "user", text: "calc"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               opts
             )

    assert result.text == "done"

    # Canonical tool.started from Bridge
    assert_received {:tool,
                     %{
                       event: "tool.started",
                       tool: "elixir_repl",
                       call_id: "bridge-1",
                       code: "ans = 21 * 2",
                       description: "Calculate 21 * 2"
                     }}

    # Canonical tool.completed from Bridge
    assert_received {:tool,
                     %{
                       event: "tool.completed",
                       tool: "elixir_repl",
                       call_id: "bridge-1",
                       code: "ans = 21 * 2",
                       description: "Calculate 21 * 2",
                       status: "success",
                       output: "42"
                     }}

    # Refute spurious empty tool events from stdout
    refute_received {:tool, %{call_id: "spurious"}}
  end

  test "multi-turn execution preserves agent state directory and config across complete/6 calls",
       %{state: state} do
    {:ok, repl} = AgentRepl.start_link([])
    agent_id = "agent-persistent"
    expected_root = Path.join([state, "agents", agent_id, "muse"])

    runner = fn invocation, consume ->
      # Simulate Muse Code storing session data in its config dir
      env = Map.new(invocation.env)
      muse_dir = Path.join(env["XDG_CONFIG_HOME"], "muse")
      File.write!(Path.join(muse_dir, "session-store.db"), "fake db data")

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "turn done"},
            "stream" => %{"kind" => "session", "id" => "session-persistent-1"}
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: agent_id,
      executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    # Turn 1
    assert {:ok, res1} =
             MuseCode.complete(
               [%{role: "user", text: "first turn"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert res1.provider_session.session_id == "session-persistent-1"

    # Directory and session db must still exist after turn 1 finishes!
    assert File.dir?(expected_root)
    session_db = Path.join([expected_root, "xdg", "muse", "session-store.db"])
    assert File.exists?(session_db)
    assert File.read!(session_db) == "fake db data"
    # Prompt task file should be cleaned up
    refute File.exists?(Path.join(expected_root, "task.txt"))

    # Turn 2 resumes with session_id
    turn2_runner = fn invocation, consume ->
      # Check that invocation uses the same root and has --session-id
      assert invocation.cwd == expected_root
      refute "--session-id" in invocation.args

      # Verify the session db is still there during turn 2
      env = Map.new(invocation.env)
      assert File.exists?(Path.join([env["XDG_CONFIG_HOME"], "muse", "session-store.db"]))

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "second turn done"},
            "stream" => %{"kind" => "session", "id" => "session-persistent-1"}
          }
        ])
      )

      {:ok, 0}
    end

    opts2 =
      Keyword.merge(opts,
        run: turn2_runner,
        provider_session: %{session_id: "session-persistent-1"}
      )

    assert {:ok, res2} =
             MuseCode.complete(
               [
                 %{role: "user", text: "first turn"},
                 %{role: "assistant", text: "turn done"},
                 %{role: "user", text: "second turn"}
               ],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts2
             )

    assert res2.provider_session.session_id == "session-persistent-1"
    assert File.exists?(session_db)
    refute File.exists?(Path.join(expected_root, "task.txt"))
  end

  test "legacy synthesized session ids start fresh instead of resuming" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:invocation, invocation, File.read!(invocation.stdin)})

      consume.(
        lines([
          %{
            "payload_type" => "run.output.delta",
            "payload" => %{"text" => "ok"},
            "stream" => %{"kind" => "session", "id" => "sess-new"}
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "a",
      executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner,
      provider_session: %{session_id: "muse-session-123"}
    ]

    messages = [%{role: "user", text: "first"}, %{role: "user", text: "second"}]

    assert {:ok, _} =
             MuseCode.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert_received {:invocation, invocation, prompt}
    refute "--session-id" in invocation.args
    refute "--no-session-log" in invocation.args

    assert prompt =~ "first"
    assert prompt =~ "second"
  end
end
