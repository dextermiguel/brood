defmodule Brood.Server.AntigravityTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Antigravity}

  setup do
    old_state = System.get_env("BROOD_STATE_DIR")
    old_agy = System.get_env("AGY_EXECUTABLE")
    old_home = System.get_env("ANTIGRAVITY_HOME")
    state = Path.join(System.tmp_dir!(), "antigravity-#{System.unique_integer([:positive])}")
    gemini = Path.join(state, "gemini")
    token = Path.join(gemini, "antigravity-oauth-token")
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("AGY_EXECUTABLE", "/bin/sh")
    System.put_env("ANTIGRAVITY_HOME", gemini)
    File.mkdir_p!(state)
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, "test-token")

    on_exit(fn ->
      if old_state,
        do: System.put_env("BROOD_STATE_DIR", old_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      if old_agy,
        do: System.put_env("AGY_EXECUTABLE", old_agy),
        else: System.delete_env("AGY_EXECUTABLE")

      if old_home,
        do: System.put_env("ANTIGRAVITY_HOME", old_home),
        else: System.delete_env("ANTIGRAVITY_HOME")

      File.rm_rf(state)
    end)

    :ok
  end

  defp lines(events) do
    Enum.map_join(events, "\n", &Jason.encode!/1) <> "\n"
  end

  test "list_models parses agy models tab-separated output and falls back on failure" do
    runner = fn _agy ->
      output =
        """
        Fetching available models...
        gemini-4-neon-high\tGemini 4 Neon (High)
        gemini-4-neon-medium\tGemini 4 Neon (Medium)
        claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)
        """

      {output, 0}
    end

    assert {:ok, %{models: models, source: :antigravity}} =
             Antigravity.list_models(agy_executable: "/bin/sh", models_runner: runner)

    assert Enum.map(models, &{&1.model, &1.hint}) == [
             {"gemini-4-neon", "Gemini 4 Neon"},
             {"claude-opus-5-5", "Claude Opus 5.5"}
           ]

    assert {:ok, %{models: fallback, source: :antigravity}} =
             Antigravity.list_models(
               agy_executable: "/bin/sh",
               models_runner: fn _ -> {"error", 1} end
             )

    assert Enum.any?(fallback, &(&1.model == "gemini-4-neon"))
    assert Enum.any?(fallback, &(&1.model == "claude-opus-5-5"))
  end

  test "list_models dynamically discovers per-model effort levels from agy models output" do
    on_exit(&Antigravity.clear_discovered_efforts/0)

    runner = fn _agy ->
      output =
        """
        gemini-5-argon-max	Gemini 5 Argon (Max)
        gemini-5-argon-low	Gemini 5 Argon (Low)
        gemini-5-argon-high	Gemini 5 Argon (High)
        gemini-5-router	Gemini 5 Router
        """

      {output, 0}
    end

    assert {:ok, %{models: models, source: :antigravity}} =
             Antigravity.list_models(
               agy_executable: "/bin/sh",
               models_runner: runner,
               remember_discovered: true
             )

    argon = Enum.find(models, &(&1.model == "gemini-5-argon"))
    assert argon.effort_levels == ["low", "high", "max"]
    assert argon.pinned == true
    assert Antigravity.supported_efforts("gemini-5-argon") == ["low", "high", "max"]

    assert Antigravity.resolve_cli_model_and_effort("gemini-5-argon", "max") ==
             {"gemini-5-argon", "max"}

    router = Enum.find(models, &(&1.model == "gemini-5-router"))
    assert router.effort_levels == []
    assert router.pinned == false
    assert Antigravity.supported_efforts("gemini-5-router") == []

    assert Antigravity.resolve_cli_model_and_effort("gemini-5-router", "high") ==
             {"gemini-5-router", nil}
  end

  test "list_models fails with helpful error when executable missing" do
    assert {:error, {:credentials, reason}} =
             Antigravity.list_models(agy_executable: nil)

    assert reason =~ "Antigravity CLI is not installed"
  end

  test "an injected Antigravity executable runs when discovery would miss it" do
    previous_agy = System.get_env("AGY_EXECUTABLE")
    previous_path = System.get_env("PATH")
    System.delete_env("AGY_EXECUTABLE")
    System.put_env("PATH", "/usr/bin:/bin")

    on_exit(fn ->
      if previous_agy,
        do: System.put_env("AGY_EXECUTABLE", previous_agy),
        else: System.delete_env("AGY_EXECUTABLE")

      System.put_env("PATH", previous_path)
    end)

    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "agy-injected",
              "response" => "ok"
            }
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "ok"}} =
             Antigravity.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agy_executable: "/bin/sh",
               brood_executable: "/bin/sh",
               agent_id: "agent-1",
               run: runner
             )
  end

  test "an injected Antigravity executable that is not signed in names the provider and sign-in command" do
    Enum.each(Brood.Server.Credentials.antigravity_token_paths(), &File.rm/1)
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Antigravity.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agy_executable: "/bin/sh",
               brood_executable: "/bin/sh"
             )

    assert error =~ "Antigravity"
    assert error =~ "not authenticated"
    assert length(String.split(error, "`agy`")) == 2
    refute error =~ "not installed"
  end

  test "a missing Antigravity executable reports not-installed without a sign-in command" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             Antigravity.complete(
               [%{role: "user", text: "ping"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agy_executable: nil,
               brood_executable: "/bin/sh"
             )

    assert error =~ "not installed"
    refute error =~ "Run `agy`"
  end

  test "complete builds isolated invocation with fake HOME, mcp config, and streams response" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])
    real_hooks = Path.expand("~/.gemini/config/hooks.json")
    real_hooks_before = File.read(real_hooks)

    runner = fn invocation, consume ->
      # Read the generated mcp_config.json from fake HOME inside invocation
      home = invocation.cwd
      mcp_cfg_path = Path.join([home, ".gemini", "config", "mcp_config.json"])
      mcp_cfg = File.read!(mcp_cfg_path)

      hooks_path = Path.join([home, ".gemini", "config", "hooks.json"])
      hooks = File.read!(hooks_path)
      agent_md = File.read!(Path.join([home, ".gemini", "config", "agents", "brood", "agent.md"]))
      script = File.read!(Path.join(home, "restrict-tools.sh"))
      {:ok, hooks_stat} = File.lstat(hooks_path)

      send(
        parent,
        {:invocation, invocation, File.read!(invocation.stdin), mcp_cfg, hooks, agent_md, script,
         hooks_stat.type}
      )

      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "agy-conv-123",
            "init" => %{
              "model" => "gemini-4-neon-medium",
              "tools" => ["call_mcp_tool"]
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_type" => "agent_response",
              "text_delta" => "Hello from "
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_type" => "agent_response",
              "text_delta" => "Antigravity!"
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "agy-conv-123",
              "response" => "Hello from Antigravity!",
              "usage" => %{
                "input_tokens" => 150,
                "output_tokens" => 12,
                "cache_read_tokens" => 30,
                "thinking_tokens" => 0
              }
            }
          }
        ])
      )

      {:ok, 0}
    end

    deltas = Agent.start_link(fn -> [] end) |> elem(1)
    on_delta = fn chunk -> Agent.update(deltas, &[chunk | &1]) end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      effort: "medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "ping"}],
               repl,
               on_delta,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert result.provider == "antigravity"
    assert result.model == "gemini-4-neon"
    assert result.text == "Hello from Antigravity!"
    assert result.input_tokens == 180
    assert result.output_tokens == 12
    assert result.cached_input_tokens == 30
    assert result.provider_session.session_id == "agy-conv-123"

    assert Agent.get(deltas, &Enum.reverse/1) == ["Hello from ", "Antigravity!"]

    assert_receive {:invocation, invocation, task_content, mcp_cfg, hooks_json, agent_md, script,
                    hooks_type}

    assert task_content =~ "ping"
    assert agent_md =~ "name: brood"
    assert agent_md =~ "mainAgent: true"
    assert agent_md =~ "tools: [view_file]"

    assert invocation.args == [
             "--agent",
             "brood",
             "--model",
             "gemini-4-neon-medium",
             "--effort",
             "medium",
             "--output-format",
             "stream-json",
             "--print-timeout",
             "24h",
             "--dangerously-skip-permissions",
             "--disable-slash-commands"
           ]

    parsed_mcp = Jason.decode!(mcp_cfg)
    assert %{"mcpServers" => %{"brood" => %{"type" => "stdio"}}} = parsed_mcp

    assert hooks_type == :regular

    hooks = Jason.decode!(hooks_json)
    assert %{"brood-elixir-repl-only" => %{"PreToolUse" => [hook]}} = hooks
    assert hook["matcher"] == "*"
    [command] = hook["hooks"]
    assert command["type"] == "command"
    assert command["command"] == Path.join(invocation.cwd, "restrict-tools.sh")

    assert script =~ "call_mcp_tool"
    assert script =~ ~s("decision":"allow")
    assert script =~ ~s("decision":"deny")
    assert File.read(real_hooks) == real_hooks_before
  end

  test "complete omits MCP and denies every tool when tools are disabled" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      home = invocation.cwd
      mcp_cfg = File.read!(Path.join([home, ".gemini", "config", "mcp_config.json"]))
      hooks = File.read!(Path.join([home, ".gemini", "config", "hooks.json"]))
      script = File.read!(Path.join(home, "restrict-tools.sh"))
      send(parent, {:disabled_tools, Jason.decode!(mcp_cfg), Jason.decode!(hooks), script})

      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "agy-compact",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "agy-compact",
              "response" => "compacted",
              "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      tools: [],
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "compact"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert result.text == "compacted"
    assert_receive {:disabled_tools, parsed_mcp, hooks, script}
    assert parsed_mcp == %{"mcpServers" => %{}}
    assert get_in(hooks, ["brood-elixir-repl-only", "PreToolUse", Access.at(0), "matcher"]) == "*"
    refute script =~ ~s("decision":"allow")
    assert script =~ ~s("decision":"deny")
  end

  test "complete resumes existing conversation via --conversation" do
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      assert "--conversation" in invocation.args
      assert "session-xyz" in invocation.args

      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "session-xyz",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "session-xyz",
              "response" => "resumed response",
              "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      provider_session: %{
        provider: "antigravity",
        model: "gemini-4-neon-medium",
        session_id: "session-xyz",
        version: Antigravity.session_version()
      },
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "continue"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert result.text == "resumed response"
    assert result.provider_session.session_id == "session-xyz"
  end

  test "forwards MCP tool events to on_tool callback" do
    {:ok, repl} = AgentRepl.start_link([])
    tools_agent = Agent.start_link(fn -> [] end) |> elem(1)

    on_tool = fn
      %{event: "provider.session"} -> :ok
      event -> Agent.update(tools_agent, &[event | &1])
    end

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "conv-tool",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "parameters" => %{
                  "ServerName" => "brood",
                  "ToolName" => "elixir_repl",
                  "Arguments" => %{"code" => "1 + 1", "description" => "Add numbers"}
                }
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "DONE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "output" => "2"
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "conv-tool",
              "response" => "The result is 2.",
              "usage" => %{"input_tokens" => 50, "output_tokens" => 10}
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "evaluate"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               opts
             )

    assert result.text == "The result is 2."
    tool_events = Agent.get(tools_agent, &Enum.reverse/1)

    assert [
             %{
               event: "tool.started",
               tool: "elixir_repl",
               call_id: "agy-tool-1",
               code: "1 + 1",
               description: "Add numbers"
             },
             %{
               event: "tool.completed",
               tool: "elixir_repl",
               call_id: "agy-tool-1",
               status: "success",
               output: "2"
             }
           ] = tool_events
  end

  test "emits failure tool.completed for terminal ERROR/FAILED/DENIED tool steps and error fields" do
    {:ok, repl} = AgentRepl.start_link([])
    tools_agent = Agent.start_link(fn -> [] end) |> elem(1)

    on_tool = fn
      %{event: "provider.session"} -> :ok
      event -> Agent.update(tools_agent, &[event | &1])
    end

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "conv-tool-err",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "parameters" => %{
                  "ServerName" => "brood",
                  "ToolName" => "elixir_repl",
                  "Arguments" => %{"code" => "raise :boom", "description" => "Raise error"}
                }
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "ERROR",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "error" => "REPL error: boom"
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 2,
              "step_type" => "tool",
              "state" => "DENIED",
              "tool_info" => %{
                "name" => "run_command",
                "parameters" => %{"CommandLine" => "echo forbidden"},
                "error" => "Brood Agent only allows elixir_repl."
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "conv-tool-err",
              "response" => "Recovered after tool errors.",
              "usage" => %{"input_tokens" => 40, "output_tokens" => 12}
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "try tools"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               opts
             )

    assert result.text == "Recovered after tool errors."
    tool_events = Agent.get(tools_agent, &Enum.reverse/1)

    assert [
             %{event: "tool.started", tool: "elixir_repl", call_id: "agy-tool-1"},
             %{
               event: "tool.completed",
               tool: "elixir_repl",
               call_id: "agy-tool-1",
               status: "failure",
               output: "REPL error: boom"
             },
             %{
               event: "tool.started",
               tool: "run_command",
               call_id: "agy-tool-2",
               description: "echo forbidden"
             },
             %{
               event: "tool.completed",
               tool: "run_command",
               call_id: "agy-tool-2",
               status: "failure",
               output: "Brood Agent only allows elixir_repl."
             }
           ] = tool_events
  end

  test "marks DONE tool steps as failure when MCP or tool_info reports an error" do
    {:ok, repl} = AgentRepl.start_link([])
    tools_agent = Agent.start_link(fn -> [] end) |> elem(1)

    on_tool = fn
      %{event: "provider.session"} -> :ok
      event -> Agent.update(tools_agent, &[event | &1])
    end

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "conv-done-err",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "parameters" => %{
                  "ServerName" => "brood",
                  "ToolName" => "elixir_repl",
                  "Arguments" => %{"code" => "1 / 0", "description" => "Divide by zero"}
                }
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "DONE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "output" =>
                  "Encountered error in tool execution: REPL error: bad argument in arithmetic expression"
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 2,
              "step_type" => "tool",
              "state" => "DONE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "is_error" => true,
                "output" => "invalid arguments"
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "conv-done-err",
              "response" => "Handled errors.",
              "usage" => %{"input_tokens" => 30, "output_tokens" => 8}
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, _} =
             Antigravity.complete(
               [%{role: "user", text: "divide"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               opts
             )

    tool_events = Agent.get(tools_agent, &Enum.reverse/1)

    assert [
             %{event: "tool.started", call_id: "agy-tool-1"},
             %{
               event: "tool.completed",
               call_id: "agy-tool-1",
               status: "failure",
               output:
                 "Encountered error in tool execution: REPL error: bad argument in arithmetic expression"
             },
             %{event: "tool.started", call_id: "agy-tool-2"},
             %{
               event: "tool.completed",
               call_id: "agy-tool-2",
               status: "failure",
               output: "invalid arguments"
             }
           ] = tool_events
  end

  test "handles malformed tool parameters, duplicate ACTIVE updates, and unclosed tools without crashing" do
    {:ok, repl} = AgentRepl.start_link([])
    tools_agent = Agent.start_link(fn -> [] end) |> elem(1)

    on_tool = fn
      %{event: "provider.session"} -> :ok
      event -> Agent.update(tools_agent, &[event | &1])
    end

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "conv-malformed",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "parameters" => %{
                  "ToolName" => "elixir_repl",
                  "Arguments" => %{"code" => 42, "description" => 99}
                }
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "parameters" => %{"ToolName" => "elixir_repl", "Arguments" => %{"code" => 42}}
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 1,
              "step_type" => "tool",
              "state" => "DONE",
              "tool_info" => %{"name" => "call_mcp_tool", "output" => "42"}
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 2,
              "step_type" => "tool",
              "state" => "DONE",
              "tool_info" => %{
                "name" => "broken_tool",
                "parameters" => "raw-non-map-params",
                "error" => "malformed parameters"
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 3,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_info" => %{
                "name" => "call_mcp_tool",
                "parameters" => %{
                  "ToolName" => "elixir_repl",
                  "Arguments" => %{"code" => "hang()"}
                }
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "conv-malformed",
              "response" => "Done.",
              "usage" => %{"input_tokens" => 20, "output_tokens" => 5}
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "test malformed"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               opts
             )

    assert result.text == "Done."
    tool_events = Agent.get(tools_agent, &Enum.reverse/1)

    assert [
             %{event: "tool.started", tool: "elixir_repl", call_id: "agy-tool-1", code: "42"},
             %{
               event: "tool.completed",
               tool: "elixir_repl",
               call_id: "agy-tool-1",
               status: "success",
               output: "42"
             },
             %{
               event: "tool.started",
               tool: "broken_tool",
               call_id: "agy-tool-2",
               code: "raw-non-map-params",
               description: "broken_tool"
             },
             %{
               event: "tool.completed",
               tool: "broken_tool",
               call_id: "agy-tool-2",
               status: "failure",
               output: "malformed parameters"
             },
             %{event: "tool.started", tool: "elixir_repl", call_id: "agy-tool-3", code: "hang()"},
             %{
               event: "tool.completed",
               tool: "elixir_repl",
               call_id: "agy-tool-3",
               status: "failure",
               output: "tool call did not complete"
             }
           ] = tool_events
  end

  test "returns descriptive error on CLI failure or error result" do
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "result",
            "result" => %{
              "status" => "ERROR",
              "error" => "quota exceeded for model gemini-4-neon-medium"
            }
          }
        ])
      )

      {:ok, 0}
    end

    opts = [
      agent_id: "agent-1",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:error, reason} =
             Antigravity.complete(
               [%{role: "user", text: "calc"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert reason =~ "quota exceeded"
  end

  test "resumed --conversation turns send only the latest user turn without replaying instructions or history" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      agent_md =
        File.read!(
          Path.join([invocation.cwd, ".gemini", "config", "agents", "brood", "agent.md"])
        )

      send(parent, {:task_content, File.read!(invocation.stdin), invocation.args, agent_md})

      consume.(
        lines([
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "session-resume-1",
              "response" => "ok"
            }
          }
        ])
      )

      {:ok, 0}
    end

    messages = [
      %{role: "user", text: "first turn question"},
      %{role: "assistant", text: "first turn answer"},
      %{role: "user", text: "latest turn question"}
    ]

    fresh_opts = [
      agent_id: "agent-resume",
      model: "gemini-4-neon-medium",
      instructions: "SYSTEM_INSTRUCTIONS_MARKER",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, _} =
             Antigravity.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               fresh_opts
             )

    assert_receive {:task_content, fresh_task, fresh_args, fresh_agent_md}
    assert ["--agent", "brood" | _] = fresh_args
    refute "--conversation" in fresh_args
    assert fresh_agent_md =~ "mainAgent: true"
    assert fresh_agent_md =~ "tools: [view_file]"
    assert fresh_agent_md =~ "SYSTEM_INSTRUCTIONS_MARKER"
    refute fresh_task =~ "SYSTEM_INSTRUCTIONS_MARKER"
    assert fresh_task =~ "first turn question"
    assert fresh_task =~ "first turn answer"
    assert fresh_task =~ "latest turn question"

    resume_opts =
      Keyword.put(fresh_opts, :provider_session, %{
        provider: "antigravity",
        model: "gemini-4-neon-medium",
        session_id: "session-resume-1",
        version: Antigravity.session_version()
      })

    assert {:ok, _} =
             Antigravity.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               resume_opts
             )

    assert_receive {:task_content, resumed_task, resumed_args, _resumed_agent_md}
    assert ["--agent", "brood" | _] = resumed_args
    assert "--conversation" in resumed_args
    refute resumed_task =~ "SYSTEM_INSTRUCTIONS_MARKER"
    refute resumed_task =~ "first turn question"
    refute resumed_task =~ "first turn answer"
    assert resumed_task =~ "latest turn question"
  end

  test "recorded agy multi-step and resumed-turn streams use per-step context occupancy and turn-only telemetry" do
    {:ok, repl} = AgentRepl.start_link([])
    parent = self()
    handler_id = "agy-telemetry-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:brood, :provider, :turn],
      fn _event, measurements, metadata, _config ->
        send(parent, {:telemetry, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # Recorded wire shape from a real 2-step agy tool turn:
    # step 1: 20,328 uncached + 0 cached = 20,328 context, 328 output
    # step 3: 2,587 uncached + 18,271 cached = 20,858 context, 45 output
    # result.usage is cumulative across both steps (22,915 uncached, 18,271 cached, 373 output).
    turn1_runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "agy-replay-1",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "conversation_id" => "agy-replay-1",
              "step_index" => 1,
              "step_type" => "agent_response",
              "state" => "DONE",
              "usage" => %{
                "input_tokens" => 20_328,
                "cache_read_tokens" => 0,
                "output_tokens" => 328,
                "thinking_tokens" => 271,
                "total_tokens" => 20_656
              }
            }
          },
          # Duplicate DONE for step_index 1 must be deduplicated.
          %{
            "event" => "step_update",
            "step_update" => %{
              "conversation_id" => "agy-replay-1",
              "step_index" => 1,
              "step_type" => "agent_response",
              "state" => "DONE",
              "usage" => %{
                "input_tokens" => 20_328,
                "cache_read_tokens" => 0,
                "output_tokens" => 328,
                "thinking_tokens" => 271,
                "total_tokens" => 20_656
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "conversation_id" => "agy-replay-1",
              "step_index" => 3,
              "step_type" => "agent_response",
              "state" => "DONE",
              "text_delta" => "ok",
              "usage" => %{
                "input_tokens" => 2_587,
                "cache_read_tokens" => 18_271,
                "output_tokens" => 45,
                "thinking_tokens" => 42,
                "total_tokens" => 2_632
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "agy-replay-1",
              "num_turns" => 1,
              "response" => "ok",
              "usage" => %{
                "input_tokens" => 22_915,
                "cache_read_tokens" => 18_271,
                "output_tokens" => 373,
                "thinking_tokens" => 313,
                "total_tokens" => 23_288
              }
            }
          }
        ])
      )

      {:ok, 0}
    end

    on_tool = fn ev -> send(parent, {:tool_event, ev}) end

    opts = [
      agent_id: "agent-usage",
      model: "gemini-4-neon-medium",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: turn1_runner
    ]

    assert {:ok, res1} =
             Antigravity.complete(
               [%{role: "user", text: "hi"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               opts
             )

    # Context occupancy is the LAST step (2,587 + 18,271 = 20,858), not cumulative result.usage.
    assert res1.input_tokens == 20_858
    assert res1.cached_input_tokens == 18_271
    assert res1.output_tokens == 45

    # Live metadata.updated emitted once per unique step_index (2 steps, duplicate ignored).
    assert_receive {:tool_event,
                    %{
                      event: "metadata.updated",
                      metadata: %{
                        input_tokens: 20_328,
                        cached_input_tokens: 0,
                        output_tokens: 328
                      }
                    }}

    assert_receive {:tool_event,
                    %{
                      event: "metadata.updated",
                      metadata: %{
                        input_tokens: 20_858,
                        cached_input_tokens: 18_271,
                        output_tokens: 45
                      }
                    }}

    refute_receive {:tool_event, %{event: "metadata.updated"}}, 0

    # Turn 1 telemetry sums both steps of turn 1.
    assert_receive {:telemetry, m1, %{provider: "antigravity"}}
    assert m1.input_tokens == 22_915
    assert m1.cache_read_tokens == 18_271
    assert m1.output_tokens == 373

    # Turn 2 (--conversation resumed): agy result.usage is lifetime-cumulative
    # (here simulating 283,211 input / 1,462,713 cache that used to trigger false handoff),
    # while step_update.usage is the actual 21,288-token context window.
    turn2_runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "agy-replay-1",
            "init" => %{"model" => "gemini-4-neon-medium"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "conversation_id" => "agy-replay-1",
              "step_index" => 4,
              "step_type" => "agent_response",
              "state" => "DONE",
              "text_delta" => "ok2",
              "usage" => %{
                "input_tokens" => 2_292,
                "cache_read_tokens" => 18_996,
                "output_tokens" => 27,
                "thinking_tokens" => 24,
                "total_tokens" => 2_319
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "agy-replay-1",
              "num_turns" => 5,
              "response" => "ok2",
              "usage" => %{
                "input_tokens" => 283_211,
                "cache_read_tokens" => 1_462_713,
                "output_tokens" => 35_867,
                "thinking_tokens" => 30_000,
                "total_tokens" => 319_078
              }
            }
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, res2} =
             Antigravity.complete(
               [%{role: "user", text: "follow up"}],
               repl,
               fn _ -> :ok end,
               on_tool,
               fn -> [] end,
               Keyword.put(opts, :run, turn2_runner)
             )

    assert res2.input_tokens == 21_288
    assert res2.cached_input_tokens == 18_996
    assert res2.output_tokens == 27

    assert_receive {:tool_event,
                    %{
                      event: "metadata.updated",
                      metadata: %{
                        input_tokens: 21_288,
                        cached_input_tokens: 18_996,
                        output_tokens: 27
                      }
                    }}

    # Turn 2 telemetry reports ONLY turn 2's step delta, never prior resumed turns.
    assert_receive {:telemetry, m2, %{provider: "antigravity"}}
    assert m2.input_tokens == 2_292
    assert m2.cache_read_tokens == 18_996
    assert m2.output_tokens == 27
  end

  test "Credentials detects agy 1.5.20 auth files under ANTIGRAVITY_HOME" do
    agy_home = System.get_env("ANTIGRAVITY_HOME")
    File.rm_rf!(agy_home)
    File.mkdir_p!(agy_home)

    assert {:error, "Antigravity CLI is not authenticated"} =
             Brood.Server.Credentials.resolve_cli("antigravity", "/bin/sh")

    for filename <- ["antigravity-oauth-token", "oauth_creds.json", "antigravity_state.pbtxt"] do
      path = Path.join(agy_home, filename)
      File.write!(path, "non-empty")

      assert {:ok, %{provider: "antigravity", source: :ambient}} =
               Brood.Server.Credentials.resolve_cli("antigravity", "/bin/sh")

      File.rm!(path)
    end
  end

  test "complete runs real Port with environment and stream-json output" do
    {:ok, repl} = AgentRepl.start_link([])

    script_path =
      Path.join(System.tmp_dir!(), "mock-agy-#{System.unique_integer([:positive])}.sh")

    script = """
    #!/bin/sh
    echo '{"event":"init","conversation_id":"mock-1","init":{"model":"gemini-4-neon-medium"}}'
    echo '{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"port ok"}}'
    echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"mock-1","response":"port ok","usage":{"input_tokens":10,"output_tokens":5,"cache_read_tokens":0,"thinking_tokens":0}}}'
    exit 0
    """

    File.write!(script_path, script)
    File.chmod!(script_path, 0o755)
    on_exit(fn -> File.rm(script_path) end)

    opts = [
      agent_id: "agent-port-test",
      model: "gemini-4-neon-medium",
      agy_executable: script_path,
      brood_executable: "/bin/sh"
    ]

    deltas = Agent.start_link(fn -> [] end) |> elem(1)
    on_delta = fn chunk -> Agent.update(deltas, &[chunk | &1]) end

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "test port"}],
               repl,
               on_delta,
               fn _ -> :ok end,
               fn -> [] end,
               opts
             )

    assert result.text == "port ok"
    assert Agent.get(deltas, &Enum.reverse/1) == ["port ok"]
  end

  test "replayed input_text and output_text items render as plain text without raw map syntax" do
    {:ok, repl} = AgentRepl.start_link([])

    captured_stdin =
      Path.join(System.tmp_dir!(), "agy-stdin-#{System.unique_integer([:positive])}.txt")

    script_path =
      Path.join(System.tmp_dir!(), "mock-agy-stdin-#{System.unique_integer([:positive])}.sh")

    script = """
    #!/bin/sh
    cat > "#{captured_stdin}"
    echo '{"event":"init","conversation_id":"mock-render-1","init":{"model":"gemini-4-neon-medium"}}'
    echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"mock-render-1","response":"ok","usage":{"input_tokens":10,"output_tokens":5,"cache_read_tokens":0,"thinking_tokens":0}}}'
    exit 0
    """

    File.write!(script_path, script)
    File.chmod!(script_path, 0o755)

    on_exit(fn ->
      File.rm(script_path)
      File.rm(captured_stdin)
    end)

    messages = [
      %{type: "message", role: "user", content: [%{type: "input_text", text: "First question"}]},
      %{
        type: "message",
        role: "assistant",
        content: [%{type: "output_text", text: "First answer"}]
      },
      %{type: "message", role: "user", content: [%{type: "input_text", text: "Latest follow-up"}]}
    ]

    assert {:ok, _} =
             Antigravity.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-render-test",
               model: "gemini-4-neon-medium",
               agy_executable: script_path,
               brood_executable: "/bin/sh"
             )

    stdin_text = File.read!(captured_stdin)
    assert stdin_text =~ "[user]\nFirst question"
    assert stdin_text =~ "[assistant]\nFirst answer"
    assert stdin_text =~ "[user]\nLatest follow-up"
    refute stdin_text =~ ~s(type: "input_text")
    refute stdin_text =~ ~s(type: "output_text")
  end

  test "oversized replay keeps the most recent messages and omits older ones from the front" do
    {:ok, repl} = AgentRepl.start_link([])

    captured_stdin =
      Path.join(System.tmp_dir!(), "agy-budget-#{System.unique_integer([:positive])}.txt")

    script_path =
      Path.join(System.tmp_dir!(), "mock-agy-budget-#{System.unique_integer([:positive])}.sh")

    script = """
    #!/bin/sh
    cat > "#{captured_stdin}"
    echo '{"event":"init","conversation_id":"mock-budget-1","init":{"model":"gemini-4-neon-medium"}}'
    echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"mock-budget-1","response":"ok","usage":{"input_tokens":10,"output_tokens":5,"cache_read_tokens":0,"thinking_tokens":0}}}'
    exit 0
    """

    File.write!(script_path, script)
    File.chmod!(script_path, 0o755)

    on_exit(fn ->
      File.rm(script_path)
      File.rm(captured_stdin)
    end)

    # First verify a ~120 KB history is preserved intact under the default budget
    # (regression guard against the old 48 KB cap dropping recent history).
    medium_chunk = String.duplicate("m", 20_000)

    medium_messages =
      [
        %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "EARLIER_KEPT " <> medium_chunk}]
        }
        | Enum.map(1..5, fn i ->
            %{
              type: "message",
              role: "assistant",
              content: [%{type: "output_text", text: "MID_KEPT_#{i} " <> medium_chunk}]
            }
          end)
      ] ++
        [
          %{
            type: "message",
            role: "user",
            content: [%{type: "input_text", text: "LATEST_USER_TURN"}]
          }
        ]

    assert {:ok, _} =
             Antigravity.complete(
               medium_messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-budget-keep-test",
               model: "gemini-4-neon-medium",
               agy_executable: script_path,
               brood_executable: "/bin/sh"
             )

    kept_stdin = File.read!(captured_stdin)
    assert kept_stdin =~ "EARLIER_KEPT"
    assert kept_stdin =~ "LATEST_USER_TURN"
    refute kept_stdin =~ "earlier messages omitted"
    assert byte_size(kept_stdin) > 100_000

    # Then verify truly oversized (>400 KB) histories trim from the front while
    # keeping the latest turns within budget.
    chunk = String.duplicate("x", 100_000)

    messages =
      [
        %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "ANCIENT_MSG " <> chunk}]
        }
        | Enum.map(1..5, fn i ->
            %{
              type: "message",
              role: "assistant",
              content: [%{type: "output_text", text: "MID_#{i} " <> chunk}]
            }
          end)
      ] ++
        [
          %{
            type: "message",
            role: "user",
            content: [%{type: "input_text", text: "LATEST_USER_TURN"}]
          }
        ]

    assert {:ok, _} =
             Antigravity.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-budget-test",
               model: "gemini-4-neon-medium",
               agy_executable: script_path,
               brood_executable: "/bin/sh"
             )

    stdin_text = File.read!(captured_stdin)
    assert stdin_text =~ "LATEST_USER_TURN"
    assert stdin_text =~ "earlier messages omitted"
    refute stdin_text =~ "ANCIENT_MSG"
    assert byte_size(stdin_text) <= 160_000
  end

  test "seeded replay compacts giant historical tool outputs and caps oversized latest prompts under agy's tail truncation limit" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "agent-replay-compact-test")

    captured_stdin =
      Path.join(System.tmp_dir!(), "agy-compact-#{System.unique_integer([:positive])}.txt")

    script_path =
      Path.join(System.tmp_dir!(), "mock-agy-compact-#{System.unique_integer([:positive])}.sh")

    script = """
    #!/bin/sh
    cat > "#{captured_stdin}"
    echo '{"event":"init","conversation_id":"mock-compact-1","init":{"model":"gemini-4-neon"}}'
    echo '{"event":"result","result":{"status":"SUCCESS","conversation_id":"mock-compact-1","response":"ok","usage":{"input_tokens":10,"output_tokens":5,"cache_read_tokens":0,"thinking_tokens":0}}}'
    exit 0
    """

    File.write!(script_path, script)
    File.chmod!(script_path, 0o755)

    on_exit(fn ->
      File.rm(script_path)
      File.rm(captured_stdin)
    end)

    # A giant historical tool result with multi-byte UTF-8 right before the latest
    # handoff request must be compacted instead of halting replay and dropping the
    # recent user/assistant conversation right before it.
    giant_tool_output =
      "TOOL_HEAD_MARKER " <> String.duplicate("λ", 100_000) <> " TOOL_TAIL_MARKER"

    messages = [
      %{
        type: "message",
        role: "user",
        content: [%{type: "input_text", text: "RECENT_USER_ASK: Why does Herdr beep?"}]
      },
      %{
        type: "message",
        role: "assistant",
        content: [%{type: "output_text", text: "RECENT_ASSISTANT_ANSWER: OSC 7501 flicker."}]
      },
      %{
        type: "function_call",
        call_id: "giant-call-1",
        name: "elixir_repl",
        arguments: ~s({"code":"dump"})
      },
      %{
        type: "function_call_output",
        call_id: "giant-call-1",
        output: giant_tool_output
      },
      %{
        type: "message",
        role: "user",
        content: [%{type: "input_text", text: "Focus:\nFix the Herdr beep flicker."}]
      }
    ]

    assert {:ok, _} =
             Antigravity.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-replay-compact-test",
               model: "gemini-4-neon",
               agy_executable: script_path,
               brood_executable: "/bin/sh"
             )

    stdin_text = File.read!(captured_stdin)
    assert String.valid?(stdin_text)
    assert byte_size(stdin_text) <= 160_000
    assert stdin_text =~ "RECENT_USER_ASK: Why does Herdr beep?"
    assert stdin_text =~ "RECENT_ASSISTANT_ANSWER: OSC 7501 flicker."
    assert stdin_text =~ "TOOL_HEAD_MARKER"
    assert stdin_text =~ "TOOL_TAIL_MARKER"
    assert stdin_text =~ "bytes truncated"
    assert stdin_text =~ "Focus:\nFix the Herdr beep flicker."

    # Even when a single latest message alone exceeds max_replay_bytes, the prompt
    # stays strictly within budget and preserves the tail (e.g. Focus instructions).
    oversized_latest = [
      %{
        type: "message",
        role: "user",
        content: [
          %{
            type: "input_text",
            text:
              "LATEST_HEAD " <>
                String.duplicate("é", 120_000) <>
                "\nFocus:\nPreserve this exact tail."
          }
        ]
      }
    ]

    assert {:ok, _} =
             Antigravity.complete(
               oversized_latest,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agent-replay-oversized-latest",
               model: "gemini-4-neon",
               agy_executable: script_path,
               brood_executable: "/bin/sh"
             )

    latest_stdin = File.read!(captured_stdin)
    assert String.valid?(latest_stdin)
    assert byte_size(latest_stdin) <= 160_000
    assert latest_stdin =~ "LATEST_HEAD"
    assert latest_stdin =~ "Focus:\nPreserve this exact tail."
  end

  test "Conversation.Messages handles antigravity provider_session resumption and fallback replay" do
    alias Brood.Server.Conversation.Messages

    messages = [
      %{role: "user", text: "Turn 1"},
      %{role: "assistant", text: "Reply 1"},
      %{role: "user", text: "Turn 2"}
    ]

    with_session = %{
      settings: %{provider: "antigravity", model: "gemini-4-neon-medium"},
      provider_session: %{
        provider: "antigravity",
        model: "gemini-4-neon-medium",
        session_id: "agy-sess-123",
        cursor: 2,
        version: Antigravity.session_version()
      },
      context_provider: "antigravity",
      context_model: "gemini-4-neon-medium",
      input: [],
      metadata: %{},
      messages: messages
    }

    assert Messages.compatible_provider_session?(with_session)

    assert [%{role: "user", content: [%{type: "input_text", text: "Turn 2"}]}] =
             Messages.provider_input(with_session)

    without_session = %{with_session | provider_session: nil}
    refute Messages.compatible_provider_session?(without_session)
    rebuilt = Messages.provider_input(without_session)
    assert length(rebuilt) == 3
    assert Enum.map(rebuilt, & &1.role) == ["user", "assistant", "user"]
  end

  test "restrict-tools.sh allows view_file/read_file for images only and denies non-image files" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      script_path = Path.join(invocation.cwd, "restrict-tools.sh")

      run_hook = fn payload ->
        {out, 0} =
          System.cmd("sh", ["-c", ~s(printf '%s' "$1" | "$2"), "--", payload, script_path])

        Jason.decode!(String.trim(out))
      end

      send(
        parent,
        {:hook_results,
         %{
           mcp:
             run_hook.(
               Jason.encode!(%{
                 "toolCall" => %{"name" => "call_mcp_tool", "args" => %{"code" => "1"}}
               })
             ),
           png:
             run_hook.(
               Jason.encode!(%{
                 "toolCall" => %{"name" => "read_file", "args" => %{"Path" => "/tmp/render.png"}}
               })
             ),
           jpg_upper:
             run_hook.(
               Jason.encode!(%{
                 "toolCall" => %{"name" => "view_file", "args" => %{"Path" => "/tmp/Shot.JPEG"}}
               })
             ),
           elixir_file:
             run_hook.(
               Jason.encode!(%{
                 "toolCall" => %{"name" => "read_file", "args" => %{"Path" => "/tmp/secret.ex"}}
               })
             ),
           spoofed_ext:
             run_hook.(
               Jason.encode!(%{
                 "toolCall" => %{
                   "name" => "read_file",
                   "args" => %{"Path" => "/tmp/image.png.txt"}
                 }
               })
             ),
           shell_cmd:
             run_hook.(
               Jason.encode!(%{
                 "toolCall" => %{
                   "name" => "run_command",
                   "args" => %{"CommandLine" => "ls /tmp/a.png"}
                 }
               })
             )
         }}
      )

      consume.(
        ~s({"event":"result","result":{"conversation_id":"s1","status":"SUCCESS","response":"ok"}}\n)
      )

      {:ok, 0}
    end

    assert {:ok, _} =
             Antigravity.complete(
               [%{role: "user", text: "check"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agy-vision-hook-test",
               agy_executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )

    assert_receive {:hook_results, results}
    assert results.mcp["decision"] == "allow"
    assert results.png["decision"] == "allow"
    assert results.jpg_upper["decision"] == "allow"
    assert results.elixir_file["decision"] == "deny"
    assert results.spoofed_ext["decision"] == "deny"
    assert results.shell_cmd["decision"] == "deny"
  end

  test "renders user-attached image paths in fresh and resumed task prompts" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:task, File.read!(invocation.stdin)})

      consume.(
        ~s({"event":"result","result":{"conversation_id":"s-img","status":"SUCCESS","response":"seen"}}\n)
      )

      {:ok, 0}
    end

    att = %{path: "/tmp/clipboard.png", media_type: "image/png", sha256: "abc123"}

    assert {:ok, _} =
             Antigravity.complete(
               [
                 %{
                   type: "message",
                   role: "user",
                   content: [%{type: "input_text", text: "You think this looks good?"}],
                   attachments: [att]
                 }
               ],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agy-vision-render-test",
               agy_executable: "/bin/sh",
               brood_executable: "/bin/sh",
               provider_session: %{
                 provider: "antigravity",
                 model: "gemini-4-neon-medium",
                 session_id: "s-img",
                 version: Antigravity.session_version()
               },
               run: runner
             )

    assert_receive {:task, task}
    assert task =~ "You think this looks good?"
    assert task =~ "[attached image: /tmp/clipboard.png"
    assert task =~ "read_file"
  end

  test "legacy unversioned antigravity provider_session rotates to a fresh session with full replay" do
    messages = [
      %{role: "user", text: "first"},
      %{role: "assistant", text: "second"},
      %{role: "user", text: "third"}
    ]

    legacy_state = %{
      settings: %{provider: "antigravity", model: "gemini-4-neon-medium"},
      provider_session: %{
        provider: "antigravity",
        model: "gemini-4-neon-medium",
        session_id: "legacy-no-vision-sess",
        cursor: 2
      },
      context_provider: "antigravity",
      context_model: "gemini-4-neon-medium",
      input: [],
      metadata: %{},
      messages: messages
    }

    alias Brood.Server.Conversation.Messages

    refute Messages.compatible_provider_session?(legacy_state)
    refute Messages.stored_provider_session_valid?(legacy_state)
    assert length(Messages.provider_input(legacy_state)) == 3

    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:args, invocation.args})

      consume.(
        Jason.encode!(%{
          "event" => "result",
          "result" => %{"conversation_id" => "fresh-v2-sess", "response" => "ok"}
        }) <> "\n"
      )

      {:ok, 0}
    end

    assert {:ok, result} =
             Antigravity.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               agent_id: "agy-legacy-rotate-test",
               agy_executable: "/bin/sh",
               brood_executable: "/bin/sh",
               provider_session: legacy_state.provider_session,
               run: runner
             )

    assert_receive {:args, args}
    refute "--conversation" in args

    assert result.provider_session == %{
             session_id: "fresh-v2-sess",
             version: Antigravity.session_version()
           }
  end

  test "strips conflicting effort suffix from model when a different effort is requested and omits --effort for orchestrator models" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    run_case = fn model, effort ->
      runner = fn invocation, consume ->
        send(parent, {:args, invocation.args})

        consume.(
          Jason.encode!(%{
            "event" => "result",
            "result" => %{"conversation_id" => "eff-sess", "response" => "ok"}
          }) <> "\n"
        )

        {:ok, 0}
      end

      opts =
        [
          agent_id: "agent-eff",
          model: model,
          agy_executable: "/bin/sh",
          brood_executable: "/bin/sh",
          run: runner
        ] ++ if(effort, do: [effort: effort], else: [])

      assert {:ok, _} =
               Antigravity.complete(
                 [%{role: "user", text: "hi"}],
                 repl,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 opts
               )

      assert_receive {:args, args}
      args
    end

    # Conflicting suffix + effort strips suffix so agy does not reject --model/-effort conflict.
    high_args = run_case.("gemini-4-neon-medium", "high")
    assert ["--model", "gemini-4-neon", "--effort", "high"] == Enum.slice(high_args, 2, 4)

    # Unsupported "max" clamps down to "xhigh" on gemini-4-neon and "high" on claude-opus-5-5.
    max_neon = run_case.("gemini-4-neon-medium", "max")
    assert ["--model", "gemini-4-neon", "--effort", "xhigh"] == Enum.slice(max_neon, 2, 4)

    xhigh_opus = run_case.("claude-opus-5-5-medium", "xhigh")
    assert ["--model", "claude-opus-5-5", "--effort", "high"] == Enum.slice(xhigh_opus, 2, 4)

    # Omitting :effort on a suffixed model honors the suffix instead of forcing "medium".
    default_high = run_case.("gemini-4-neon-high", nil)
    assert ["--model", "gemini-4-neon-high", "--effort", "high"] == Enum.slice(default_high, 2, 4)

    # Unsupported "minimal"/"none" clamp up to "low".
    minimal_neon = run_case.("gemini-4-neon-medium", "minimal")
    assert ["--model", "gemini-4-neon", "--effort", "low"] == Enum.slice(minimal_neon, 2, 4)

    # Orchestrator models do not support --effort at all.
    orch_args = run_case.("gemini-pro-orchestrator-neon", "high")
    assert ["--model", "gemini-pro-orchestrator-neon"] == Enum.slice(orch_args, 2, 2)
    refute "--effort" in orch_args
  end

  test "checkpoints Antigravity provider_session on init and tool.completed so mid-turn restarts resume instead of replaying" do
    alias Brood.Server.{Conversation, ConversationStore}
    alias Brood.Server.Conversation.Messages

    parent = self()
    agent_id = "agy-midturn-restart-#{System.unique_integer([:positive])}"

    :ok =
      Brood.Server.AgentMetadata.create(agent_id, %{
        name: "midturn-test",
        provider: "antigravity",
        model: "gemini-4-neon-medium"
      })

    # 1. Verify Antigravity emits provider.session on init before the turn finishes.
    {:ok, repl} = AgentRepl.start_link([])
    events = Agent.start_link(fn -> [] end) |> elem(1)

    runner = fn _invocation, consume ->
      consume.(
        Jason.encode!(%{
          "event" => "init",
          "conversation_id" => "midturn-sess-42",
          "init" => %{"model" => "gemini-4-neon-medium"}
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "event" => "result",
          "result" => %{"conversation_id" => "midturn-sess-42", "response" => "done"}
        }) <> "\n"
      )

      {:ok, 0}
    end

    assert {:ok, _} =
             Antigravity.complete(
               [%{role: "user", text: "start"}],
               repl,
               fn _ -> :ok end,
               fn ev -> Agent.update(events, &[ev | &1]) end,
               fn -> [] end,
               agent_id: agent_id,
               model: "gemini-4-neon-medium",
               agy_executable: "/bin/sh",
               brood_executable: "/bin/sh",
               run: runner
             )

    emitted = Agent.get(events, &Enum.reverse/1)

    assert Enum.any?(emitted, fn ev ->
             ev[:event] == "provider.session" and
               ev[:session] == %{
                 session_id: "midturn-sess-42",
                 version: Antigravity.session_version()
               }
           end)

    # 2. Verify Conversation checkpoints provider_session on init + tool.completed to disk,
    #    so a mid-turn daemon restart resumes the session with only the restart message.
    inference = fn _messages, _on_delta, on_tool ->
      on_tool.(%{
        event: "provider.session",
        session: %{session_id: "midturn-sess-42", version: Antigravity.session_version()}
      })

      on_tool.(%{
        event: "tool.completed",
        tool: "elixir_repl",
        call_id: "c-mid-1",
        code: "1 + 1",
        status: "success",
        output: "2"
      })

      send(parent, :checkpointed)
      # Block until killed (simulating daemon restart mid-turn).
      Process.sleep(:infinity)
    end

    {:ok, conv} =
      Conversation.start_link(
        agent_id: agent_id,
        store?: true,
        inference: inference
      )

    {:ok, _} = Conversation.submit("run nightly", conv)
    assert_receive :checkpointed, 2_000
    # Wait briefly for Conversation GenServer to process the tool.completed message.
    _ = :sys.get_state(conv)

    # Simulate daemon restart: terminate without settling the turn, then reload from disk.
    Process.unlink(conv)
    Process.exit(conv, :kill)

    {:ok, restored} = ConversationStore.load_with_context(agent_id)

    assert restored.provider_session == %{
             provider: "antigravity",
             model: "gemini-4-neon",
             session_id: "midturn-sess-42",
             cursor: 2,
             version: Antigravity.session_version()
           }

    resumed_state = %{
      settings: %{provider: "antigravity", model: "gemini-4-neon"},
      provider_session: restored.provider_session,
      messages:
        restored.messages ++
          [%{role: "user", text: "The server was deliberately restarted while you were running."}],
      metadata: restored.metadata,
      id: agent_id
    }

    assert Messages.compatible_provider_session?(resumed_state)
    # Only the single post-restart user message is sent, not the prior history.
    assert [%{type: "message", role: "user"}] = Messages.provider_input(resumed_state)
  end

  test "automatically recovers once from canonical transcript when agy reports conversation not found" do
    alias Brood.Server.{AgentMetadata, Conversation, ConversationStore}

    parent = self()
    agent_id = "agy-notfound-recover-#{System.unique_integer([:positive])}"

    :ok =
      AgentMetadata.create(agent_id, %{
        name: "recover-test",
        provider: "antigravity",
        model: "gemini-4-neon"
      })

    :ok = ConversationStore.append_message(%{role: "user", text: "first turn"}, agent_id)
    :ok = ConversationStore.append_message(%{role: "assistant", text: "first reply"}, agent_id)

    :ok =
      ConversationStore.append_provider_session(
        %{
          provider: "antigravity",
          model: "gemini-4-neon",
          session_id: "missing-sess-99",
          cursor: 2,
          version: Antigravity.session_version()
        },
        agent_id
      )

    attempts = Agent.start_link(fn -> 0 end) |> elem(1)

    inference = fn messages, _on_delta, _on_tool ->
      n = Agent.get_and_update(attempts, &{&1 + 1, &1 + 1})
      send(parent, {:attempt, n, length(messages)})

      if n == 1 do
        {:error,
         ~s|Antigravity CLI failed (exit status 1): conversation "missing-sess-99" not found|}
      else
        {:ok,
         %{
           text: "recovered cleanly",
           provider: "antigravity",
           model: "gemini-4-neon",
           provider_session: %{
             session_id: "fresh-sess-100",
             version: Antigravity.session_version()
           }
         }}
      end
    end

    {:ok, conv} =
      Conversation.start_link(
        agent_id: agent_id,
        store?: true,
        inference: inference
      )

    {:ok, _} = Conversation.submit("second turn", conv)

    assert_receive {:attempt, 1, _}, 2_000
    assert_receive {:attempt, 2, 3}, 2_000

    Enum.reduce_while(1..40, nil, fn _, _ ->
      state = :sys.get_state(conv)

      if state.task == nil do
        {:halt, state}
      else
        Process.sleep(25)
        {:cont, nil}
      end
    end)

    {:ok, restored} = ConversationStore.load_with_context(agent_id)
    assert Enum.any?(restored.messages, &(&1[:text] == "recovered cleanly"))
    refute Enum.any?(restored.messages, &String.contains?(to_string(&1[:text]), "not found"))
    assert restored.provider_session.session_id == "fresh-sess-100"
  end

  test "complete parses eager mcp_brood_elixir_repl tool steps and hook allows them" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      script = Path.join(invocation.cwd, "restrict-tools.sh")

      run_hook = fn payload ->
        {out, 0} =
          System.cmd("sh", ["-c", ~s(printf '%s' "$1" | "$2"), "--", payload, script])

        Jason.decode!(out)
      end

      send(
        parent,
        {:hook_decisions,
         %{
           eager:
             run_hook.(~s({"toolCall":{"name":"mcp_brood_elixir_repl","args":{"code":"1 + 1"}}})),
           lazy: run_hook.(~s({"toolCall":{"name":"call_mcp_tool","args":{}}})),
           image:
             run_hook.(~s({"toolCall":{"name":"read_file","args":{"Path":"/tmp/shot.png"}}})),
           non_image:
             run_hook.(~s({"toolCall":{"name":"read_file","args":{"Path":"/tmp/secret.ex"}}})),
           shell: run_hook.(~s({"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}))
         }}
      )

      consume.(
        lines([
          %{
            "event" => "init",
            "conversation_id" => "conv-eager",
            "init" => %{"model" => "gemini-4-hydrogen"}
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 2,
              "step_type" => "tool",
              "state" => "ACTIVE",
              "tool_name" => "mcp_brood_elixir_repl",
              "tool_info" => %{
                "name" => "mcp_brood_elixir_repl",
                "parameters" => %{
                  "code" => "2 + 2",
                  "description" => "Adding two numbers"
                }
              }
            }
          },
          %{
            "event" => "step_update",
            "step_update" => %{
              "step_index" => 2,
              "step_type" => "tool",
              "state" => "DONE",
              "tool_name" => "mcp_brood_elixir_repl",
              "tool_info" => %{
                "name" => "mcp_brood_elixir_repl",
                "parameters" => %{
                  "code" => "2 + 2",
                  "description" => "Adding two numbers"
                },
                "output" => "4"
              }
            }
          },
          %{
            "event" => "result",
            "result" => %{
              "status" => "SUCCESS",
              "conversation_id" => "conv-eager",
              "response" => "4",
              "usage" => %{"input_tokens" => 20, "output_tokens" => 5}
            }
          }
        ])
      )

      {:ok, 0}
    end

    {:ok, events} = Agent.start_link(fn -> [] end)

    opts = [
      agent_id: "agent-eager",
      model: "gemini-4-hydrogen",
      agy_executable: "/bin/sh",
      brood_executable: "/bin/sh",
      run: runner
    ]

    assert {:ok, result} =
             Antigravity.complete(
               [%{role: "user", text: "add"}],
               repl,
               fn _ -> :ok end,
               fn event -> Agent.update(events, &[event | &1]) end,
               fn -> [] end,
               opts
             )

    assert result.text == "4"

    assert_receive {:hook_decisions, decisions}, 2_000
    assert decisions.eager["decision"] == "allow"
    assert decisions.lazy["decision"] == "allow"
    assert decisions.image["decision"] == "allow"
    assert decisions.non_image["decision"] == "deny"
    assert decisions.shell["decision"] == "deny"

    recorded = events |> Agent.get(&Enum.reverse/1)

    assert [%{event: "provider.session", session: %{version: version}}, started, completed] =
             recorded

    assert version == Antigravity.session_version()
    assert started.event == "tool.started"
    assert started.tool == "elixir_repl"
    assert started.code == "2 + 2"
    assert started.description == "Adding two numbers"
    assert completed.event == "tool.completed"
    assert completed.tool == "elixir_repl"
    assert completed.code == "2 + 2"
    assert completed.description == "Adding two numbers"
    assert completed.status == "success"
    assert completed.output == "4"
  end
end
