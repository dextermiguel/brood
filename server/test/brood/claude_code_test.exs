defmodule Brood.Server.ClaudeCodeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, ClaudeCode, PermissionContext}
  alias Brood.Server.ReplBridge
  alias Brood.Server.Provider.{Router, Termination}

  setup do
    old_state = System.get_env("BROOD_STATE_DIR")
    old_typesafe = System.get_env("TYPESAFE_API_KEY")
    state = Path.join(System.tmp_dir!(), "claude-code-#{System.unique_integer([:positive])}")
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")
    File.mkdir_p!(state)

    install_claude(%{
      "loggedIn" => true,
      "authMethod" => "claude.ai",
      "email" => "user@example.com"
    })

    on_exit(fn ->
      if old_typesafe,
        do: System.put_env("TYPESAFE_API_KEY", old_typesafe),
        else: System.delete_env("TYPESAFE_API_KEY")

      if old_state,
        do: System.put_env("BROOD_STATE_DIR", old_state),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state)
    end)

    :ok
  end

  test "builds an isolated print-mode invocation and streams partial text once" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(
        parent,
        {:invocation, invocation, File.read!(invocation.stdin),
         File.read!(hd(mcp_paths(invocation)))}
      )

      consume.(
        lines([
          %{
            "type" => "stream_event",
            "event" => %{
              "type" => "content_block_delta",
              "index" => 0,
              "delta" => %{"type" => "text_delta", "text" => "done"}
            }
          },
          %{
            "type" => "result",
            "subtype" => "success",
            "is_error" => false,
            "session_id" => "session-1",
            "result" => "done",
            "usage" => %{
              "iterations" => [
                %{
                  "input_tokens" => 4,
                  "cache_read_input_tokens" => 3,
                  "cache_creation_input_tokens" => 2
                }
              ]
            }
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "done", input_tokens: 9, provider: "claude_code"}} =
             ClaudeCode.complete(
               [%{role: "user", text: "hello"}],
               repl,
               &send(parent, {:delta, &1}),
               fn _ -> :ok end,
               fn -> [] end,
               brood_executable: "/fake/brood",
               agent_id: "agent-1",
               model: "sonnet",
               role: "agent",
               run: runner
             )

    assert_receive {:delta, "done"}
    refute_receive {:delta, "done"}
    assert_receive {:invocation, invocation, task, config}
    assert task =~ "[user]\nhello"
    assert "--tools" in invocation.args

    assert Enum.at(invocation.args, Enum.find_index(invocation.args, &(&1 == "--tools")) + 1) ==
             ""

    assert "--strict-mcp-config" in invocation.args
    refute "--no-session-persistence" in invocation.args
    refute "--resume" in invocation.args
    refute "--bare" in invocation.args
    assert Jason.decode!(config)["mcpServers"]["brood"]["args"] |> hd() == "__mcp_stdio"
  end

  test "resumes a compatible Claude session and returns the advanced session id" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn invocation, consume ->
      send(parent, {:resume_invocation, invocation, File.read!(invocation.stdin)})

      consume.(
        lines([
          %{
            "type" => "result",
            "is_error" => false,
            "session_id" => "session-next",
            "result" => "continued"
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok,
            %{
              text: "continued",
              next_input: [],
              provider_session: %{session_id: "session-next"}
            }} =
             ClaudeCode.complete(
               [%{role: "user", text: "only the new turn"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               brood_executable: "/fake/brood",
               agent_id: "agent-1",
               model: "claude-sonnet-5",
               provider_session: %{
                 provider: "claude_code",
                 model: "claude-sonnet-5",
                 session_id: "session-old",
                 cursor: 2
               },
               run: runner
             )

    assert_receive {:resume_invocation, invocation, task}
    resume_index = Enum.find_index(invocation.args, &(&1 == "--resume"))
    assert Enum.at(invocation.args, resume_index + 1) == "session-old"
    assert task =~ "only the new turn"
  end

  test "default runner executes print mode with task input on stdin" do
    {:ok, repl} = AgentRepl.start_link([])
    fake = Path.join(System.get_env("BROOD_STATE_DIR"), "fake-claude")

    File.write!(
      fake,
      """
      #!/bin/sh
      if [ "$1" = "auth" ]; then
        printf '%s\\n' '{"loggedIn":true,"authMethod":"claude.ai"}'
        exit 0
      fi
      cat >/dev/null
      printf '%s\\n' '{"type":"result","is_error":false,"session_id":"session-1","result":"from process"}'
      """
    )

    File.chmod!(fake, 0o700)

    assert {:ok, %{text: "from process"}} =
             ClaudeCode.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               claude_executable: fake,
               brood_executable: "/fake/brood",
               agent_id: "agent-1"
             )
  end

  test "maps aggregate MCP tool records to Brood lifecycle events" do
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "type" => "assistant",
            "message" => %{
              "model" => "claude-sonnet-test",
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tool-1",
                  "name" => "mcp__brood__elixir_repl",
                  "input" => %{"code" => "1 + 1", "description" => "Calculating value"}
                }
              ]
            }
          },
          %{
            "type" => "user",
            "message" => %{
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "tool-1",
                  "content" => [%{"type" => "text", "text" => "2"}],
                  "is_error" => false
                }
              ]
            }
          },
          %{
            "type" => "result",
            "is_error" => false,
            "session_id" => "session-1",
            "result" => "answer"
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "answer", model: "claude-sonnet-test"}} =
             ClaudeCode.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               fn _ -> :ok end,
               &send(parent, {:tool, &1}),
               fn -> [] end,
               brood_executable: "/fake/brood",
               agent_id: "agent-1",
               run: runner
             )

    assert_receive {:tool,
                    %{
                      event: "tool.started",
                      call_id: "tool-1",
                      code: "1 + 1",
                      description: "Calculating value"
                    }}

    assert_receive {:tool,
                    %{
                      event: "tool.completed",
                      call_id: "tool-1",
                      status: "success",
                      output: "2"
                    }}
  end

  test "emits accumulating usage metadata after each settled tool round" do
    # Pin the billing claim to a stubbed subscription login so the assertion does
    # not depend on the developer's own Claude Code auth.
    install_claude(%{"loggedIn" => true, "authMethod" => "claude.ai"})
    parent = self()
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "type" => "assistant",
            "message" => %{
              "model" => "claude-sonnet-test",
              "usage" => %{"input_tokens" => 100, "cache_read_input_tokens" => 50},
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tool-1",
                  "name" => "mcp__brood__elixir_repl",
                  "input" => %{"code" => "1 + 1", "description" => "First calculation"}
                }
              ]
            }
          },
          %{
            "type" => "user",
            "message" => %{
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "tool-1",
                  "content" => [%{"type" => "text", "text" => "2"}],
                  "is_error" => false
                }
              ]
            }
          },
          %{
            "type" => "assistant",
            "message" => %{
              "model" => "claude-sonnet-test",
              "usage" => %{"input_tokens" => 200, "cache_creation_input_tokens" => 25},
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tool-2",
                  "name" => "mcp__brood__elixir_repl",
                  "input" => %{"code" => "2 + 2", "description" => "Second calculation"}
                }
              ]
            }
          },
          %{
            "type" => "user",
            "message" => %{
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "tool-2",
                  "content" => [%{"type" => "text", "text" => "4"}],
                  "is_error" => false
                }
              ]
            }
          },
          %{
            "type" => "result",
            "is_error" => false,
            "session_id" => "session-1",
            "result" => "answer",
            "usage" => %{"input_tokens" => 300}
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "answer", model: "claude-sonnet-test", input_tokens: 375}} =
             ClaudeCode.complete(
               [%{role: "user", text: "calculate"}],
               repl,
               fn _ -> :ok end,
               &send(parent, {:tool, &1}),
               fn -> [] end,
               brood_executable: "/fake/brood",
               agent_id: "agent-1",
               run: runner
             )

    # First settled round: 100 input + 50 cache read = 150 accumulated, in the
    # client-facing metadata shape (model, context_limit, effort, service_tier).
    assert_receive {:tool,
                    %{
                      event: "metadata.updated",
                      metadata: %{
                        model: "claude-sonnet-test",
                        context_limit: nil,
                        input_tokens: 150,
                        effort: "medium",
                        service_tier: "subscription"
                      }
                    }}

    # Second settled round: 200 input + 50 cache read + 25 cache creation = 275.
    assert_receive {:tool,
                    %{
                      event: "metadata.updated",
                      metadata: %{
                        model: "claude-sonnet-test",
                        context_limit: nil,
                        input_tokens: 275,
                        effort: "medium",
                        service_tier: "subscription"
                      }
                    }}

    # Exactly the two round reports: nothing reverts to an earlier total or a
    # zero value after the final round.
    refute_receive {:tool, %{event: "metadata.updated"}}, 0
  end

  test "fails closed on malformed or terminal error streams" do
    {:ok, repl} = AgentRepl.start_link([])

    malformed = fn _invocation, consume ->
      consume.(
        "not-json\n" <>
          lines([
            %{
              "type" => "result",
              "is_error" => false,
              "session_id" => "session-1",
              "result" => "ignored"
            }
          ])
      )

      {:ok, 0}
    end

    assert {:error, error} =
             complete_with(repl, malformed)

    assert error =~ "invalid Claude Code stream JSON"

    failed = fn _invocation, consume ->
      consume.(
        lines([%{"type" => "result", "is_error" => true, "subtype" => "authentication_failed"}])
      )

      {:ok, 0}
    end

    assert {:error, reason} = complete_with(repl, failed)

    # An is_error result with an unrecognized subtype is still a deterministic
    # failure: its cause survives into the reason and it is not classified as
    # a retryable empty round.
    assert reason =~ "authentication_failed"
    refute retryable_empty?(reason)
  end

  test "private bridge evaluates in the persistent AgentRepl and rejects a bad token" do
    {:ok, repl} = AgentRepl.start_link([])
    bridge = ReplBridge.start(repl)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"status" => "success", "output" => "41"} =
             bridge_eval(socket, bridge.token, 1, "value = 41")

    assert %{"status" => "success", "output" => "42"} =
             bridge_eval(socket, bridge.token, 2, "value + 1")

    assert %{"status" => "failure", "output" => error} =
             bridge_eval(socket, "wrong", 3, "1 + 1")

    assert error =~ "unauthorized"

    :ok =
      :gen_tcp.send(
        socket,
        Jason.encode!(%{id: 4, token: bridge.token, code: "value = 999"}) <> "\n"
      )

    {:ok, missing_desc_line} = :gen_tcp.recv(socket, 0, 5_000)

    assert %{"id" => 4, "status" => "failure", "output" => missing_desc_err} =
             Jason.decode!(missing_desc_line)

    assert missing_desc_err =~ "description"

    # Rejected evals must not mutate REPL state.
    assert %{"status" => "success", "output" => "41"} =
             bridge_eval(socket, bridge.token, 5, "value")

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  test "private bridge appends steered messages to settled tool output" do
    {:ok, repl} = AgentRepl.start_link([])

    # First drain carries an interjection; later drains are empty, matching a
    # queue that was steered once mid-run.
    {:ok, drains} =
      Agent.start_link(fn -> [[%{role: "user", text: "stop and fix the test"}], []] end)

    on_inbox = fn ->
      Agent.get_and_update(drains, fn
        [head | rest] -> {head, rest}
        [] -> {[], []}
      end)
    end

    bridge = ReplBridge.start(repl, on_inbox)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"status" => "success", "output" => output} =
             bridge_eval(socket, bridge.token, 1, "1 + 1")

    assert output =~ "2"
    assert output =~ "[user interjection"
    assert output =~ "stop and fix the test"

    # A drained queue leaves later tool results untouched.
    assert %{"status" => "success", "output" => "4"} =
             bridge_eval(socket, bridge.token, 2, "2 + 2")

    # Failures are settled tool calls too: steering must inject there as well.
    :ok = Agent.update(drains, fn _ -> [[%{role: "user", text: "seen on failure"}]] end)

    assert %{"status" => "failure", "output" => failed} =
             bridge_eval(socket, bridge.token, 3, "raise \"boom\"")

    assert failed =~ "REPL error:"
    assert failed =~ "seen on failure"

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  test "private bridge frames a large evaluation as one request and one response" do
    {:ok, repl} = AgentRepl.start_link([])
    bridge = ReplBridge.start(repl)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [
        :binary,
        packet: :line,
        buffer: 4_194_304,
        active: false
      ])

    # A multi-hundred-KB single-line eval previously overflowed the
    # listener's default line buffer: the request arrived split into garbage
    # chunks, each earning an error response, permanently desyncing the
    # client's ID correlation. The whole line must evaluate as one request.
    payload = String.duplicate("abcdefghij", 30_000)
    code = "String.length(\"#{payload}\")"

    assert %{"id" => 7, "status" => "success", "output" => "300000"} =
             bridge_eval(socket, bridge.token, 7, code)

    # The stream stays correlated: the next request answers with its own id.
    assert %{"id" => 8, "status" => "success", "output" => "2"} =
             bridge_eval(socket, bridge.token, 8, "1 + 1")

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  test "an installed but unsigned-in run names Claude Code and the sign-in command" do
    previous_key = System.get_env("ANTHROPIC_API_KEY")
    previous_config = System.get_env("CLAUDE_CONFIG_DIR")
    System.delete_env("ANTHROPIC_API_KEY")
    config = Path.join(System.tmp_dir!(), "claude-unsigned-#{System.unique_integer([:positive])}")
    File.mkdir_p!(config)
    System.put_env("CLAUDE_CONFIG_DIR", config)
    claude = install_claude(%{"loggedIn" => false, "authMethod" => "none"})

    on_exit(fn ->
      File.rm_rf(config)

      if previous_key,
        do: System.put_env("ANTHROPIC_API_KEY", previous_key),
        else: System.delete_env("ANTHROPIC_API_KEY")

      if previous_config,
        do: System.put_env("CLAUDE_CONFIG_DIR", previous_config),
        else: System.delete_env("CLAUDE_CONFIG_DIR")
    end)

    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             ClaudeCode.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               claude_executable: claude,
               brood_executable: "/fake/brood"
             )

    assert error =~ "Claude Code"
    assert error =~ "not signed in"
    assert length(String.split(error, "claude auth login")) == 2
  end

  test "an injected signed-in Claude executable runs without being on PATH" do
    previous_path = System.get_env("PATH")
    System.put_env("PATH", "/usr/bin:/bin")

    on_exit(fn -> System.put_env("PATH", previous_path) end)

    claude = install_claude(%{"loggedIn" => true, "authMethod" => "claude.ai"})
    System.put_env("PATH", "/usr/bin:/bin")
    refute System.find_executable("claude")

    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "type" => "result",
            "subtype" => "success",
            "is_error" => false,
            "session_id" => "session-1",
            "result" => "done"
          }
        ])
      )

      {:ok, 0}
    end

    assert {:ok, %{text: "done"}} =
             ClaudeCode.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               claude_executable: claude,
               brood_executable: "/fake/brood",
               agent_id: "agent-1",
               run: runner
             )
  end

  test "a missing Claude executable reports not-installed without a sign-in command" do
    {:ok, repl} = AgentRepl.start_link([])

    assert {:error, error} =
             ClaudeCode.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               claude_executable: nil,
               brood_executable: "/bin/sh"
             )

    assert error =~ "not installed"
    refute error =~ "claude auth login"
  end

  test "installation detection exposes the active Anthropic catalog without probing auth" do
    assert {:error, {:credentials, reason}} = ClaudeCode.list_models(claude_executable: nil)
    assert reason =~ "not installed"

    assert {:ok, %{source: :claude_code, models: models}} =
             ClaudeCode.list_models(claude_executable: "/fake/claude")

    assert Enum.map(models, & &1.model) == [
             "claude-fable-5",
             "claude-opus-5",
             "claude-sonnet-5",
             "claude-haiku-4-5-20251001",
             "claude-opus-4-8",
             "claude-opus-4-7",
             "claude-opus-4-6",
             "claude-sonnet-4-6",
             "claude-sonnet-4-5-20250929",
             "claude-opus-4-5-20251101",
             "claude-mythos-5"
           ]

    assert Enum.find(models, &(&1.model == "claude-sonnet-5")).context_limit == 1_000_000
    assert Enum.find(models, &(&1.model == "claude-haiku-4-5-20251001")).context_limit == 200_000
    assert Enum.find(models, &(&1.model == "claude-mythos-5")).hint =~ "limited access"
    assert Router.context_limit("claude_code", "claude-opus-5") == 1_000_000
    assert Router.context_limit("claude_code", "claude-haiku-4-5-20251001") == 200_000
  end

  test "list_models dynamically discovers models, effort levels, and pinned flags from initialize" do
    on_exit(&ClaudeCode.clear_discovered_models/0)

    raw_models = [
      %{
        "value" => "default",
        "displayName" => "Default (recommended)",
        "description" => "Opus 5.5",
        "resolvedModel" => "claude-opus-5-5",
        "supportedEffortLevels" => ["low", "medium", "high", "xhigh", "max"],
        "supportsEffort" => true
      },
      %{
        "value" => "opus",
        "displayName" => "Opus 5.5",
        "description" => "For complex work",
        "resolvedModel" => "claude-opus-5-5",
        "supportedEffortLevels" => ["low", "medium", "high", "xhigh", "max"],
        "supportsEffort" => true
      },
      %{
        "value" => "claude-opus-6-0",
        "displayName" => "Opus 6.0",
        "description" => "Future release",
        "resolvedModel" => "claude-opus-6-0",
        "contextWindow" => 2_000_000,
        "supportedEffortLevels" => ["low", "medium", "high", "xhigh", "max"],
        "supportsEffort" => true
      },
      %{
        "value" => "claude-haiku-4-5-20251001",
        "displayName" => "Haiku 4.5",
        "description" => "Fastest",
        "resolvedModel" => "claude-haiku-4-5-20251001",
        "overflow" => true
      }
    ]

    assert {:ok, %{source: :claude_code, models: models}} =
             ClaudeCode.list_models(
               claude_executable: "/fake/claude",
               models_runner: fn _ -> {:ok, raw_models} end,
               remember_discovered: true
             )

    assert Enum.map(models, & &1.model) == [
             "claude-opus-5-5",
             "claude-opus-6-0",
             "claude-haiku-4-5-20251001"
           ]

    opus55 = Enum.find(models, &(&1.model == "claude-opus-5-5"))
    assert opus55.pinned == true
    assert opus55.effort_levels == ["low", "medium", "high", "xhigh", "max"]
    assert opus55.hint == "Opus 5.5 · For complex work"
    assert opus55.context_limit == 1_000_000

    opus60 = Enum.find(models, &(&1.model == "claude-opus-6-0"))
    assert opus60.pinned == true
    assert opus60.context_limit == 2_000_000
    assert ClaudeCode.context_limit("claude-opus-6-0") == 2_000_000

    haiku45 = Enum.find(models, &(&1.model == "claude-haiku-4-5-20251001"))
    assert haiku45.pinned == false
    assert haiku45.effort_levels == []
    assert haiku45.context_limit == 200_000
    assert ClaudeCode.supported_efforts("claude-haiku-4-5-20251001") == []
  end

  @tag :tmp_dir
  test "port idle timeout resets on activity instead of capping total runtime", %{tmp_dir: tmp} do
    {:ok, repl} = AgentRepl.start_link([])

    # Four chunks 150ms apart: every gap is inside the 400ms idle window but
    # the whole run exceeds it. The old absolute deadline killed exactly this
    # shape - a long turn that streams steadily.
    slow = Path.join(tmp, "slow-claude")

    File.write!(
      slow,
      claude_script("""
      i=0
      while [ $i -lt 4 ]; do
        echo '{"type":"stream_event","event":{}}'
        sleep 0.15
        i=$((i+1))
      done
      printf '{"type":"result","result":"done","session_id":"s1"}\\n'
      """)
    )

    File.chmod!(slow, 0o755)

    assert {:ok, %{text: "done"}} = complete_real(repl, slow, idle_timeout: 400)

    # A genuinely silent CLI still dies once the idle window passes.
    stalled = Path.join(tmp, "stalled-claude")

    File.write!(
      stalled,
      claude_script("""
      sleep 0.6
      printf '{"type":"result","result":"late","session_id":"s2"}\\n'
      """)
    )

    File.chmod!(stalled, 0o755)

    assert {:error, reason} = complete_real(repl, stalled, idle_timeout: 150)
    assert reason =~ "timed out"
  end

  test "private bridge carries its server-bound authorization snapshot" do
    parent = self()

    request = fn req ->
      send(parent, {:authorization_context, req[:json][:state].conversation})
      typesafe_ok("approve", 0.9)
    end

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "claude-context",
        permission_mode: "approve",
        request: request
      )

    snapshot =
      PermissionContext.snapshot("claude-context", [
        %{role: "user", text: "Run this calculation."}
      ])

    bridge = ReplBridge.start(repl, fn -> [] end, snapshot)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"status" => "success", "output" => ":ok"} =
             bridge_eval(socket, bridge.token, 1, ~S|File.write!("/tmp/claude-perm", "x")|)

    assert_receive {:authorization_context,
                    [%{"role" => "user", "text" => "Run this calculation."}]}

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  test "a denied bridge eval emits permission.approval.* events for the client's rejection glyph" do
    parent = self()

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "claude-denied",
        permission_mode: "approve",
        request: fn _ -> typesafe_ok("deny", 0.9) end
      )

    snapshot = PermissionContext.snapshot("claude-denied", [%{role: "user", text: "do it"}])
    on_event = fn event -> send(parent, {:bridge_event, event}) end
    bridge = ReplBridge.start(repl, fn -> [] end, snapshot, on_event: on_event)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"status" => "failure", "output" => output} =
             bridge_eval(socket, bridge.token, 1, ~S|File.write!("/tmp/claude-perm-denied", "x")|)

    assert output =~ "evaluation denied (rejected)"

    assert_receive {:bridge_event,
                    %{
                      event: "permission.approval.started",
                      tool: "elixir_repl",
                      call_id: "bridge-1"
                    }}

    assert_receive {:bridge_event,
                    %{
                      event: "permission.approval.completed",
                      tool: "elixir_repl",
                      call_id: "bridge-1",
                      outcome: "denied"
                    }}

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  test "an approved bridge eval emits permission.approval.completed with outcome approved" do
    parent = self()

    {:ok, repl} =
      AgentRepl.start_link(
        agent_id: "claude-approved",
        permission_mode: "approve",
        request: fn _ -> typesafe_ok("approve", 0.9) end
      )

    snapshot = PermissionContext.snapshot("claude-approved", [%{role: "user", text: "do it"}])
    on_event = fn event -> send(parent, {:bridge_event, event}) end
    bridge = ReplBridge.start(repl, fn -> [] end, snapshot, on_event: on_event)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    scratch = Path.join(System.tmp_dir!(), "brood-bridge-test-scratch.txt")

    assert %{"status" => "success"} =
             bridge_eval(socket, bridge.token, 1, ~s|File.write!(#{inspect(scratch)}, "ok")|)

    assert_receive {:bridge_event, %{event: "permission.approval.completed", outcome: "approved"}}

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  defp complete_real(repl, claude, opts) do
    ClaudeCode.complete(
      [%{role: "user", text: "hello"}],
      repl,
      fn _ -> :ok end,
      fn _ -> :ok end,
      fn -> [] end,
      Keyword.merge(
        [
          claude_executable: claude,
          brood_executable: "/fake/brood",
          agent_id: "agent-1",
          instructions: "test instructions"
        ],
        opts
      )
    )
  end

  test "a max-turns result reports the native signal instead of a retryable empty round" do
    {:ok, repl} = AgentRepl.start_link([])

    runner =
      result_runner(%{
        "subtype" => "error_max_turns",
        "is_error" => true,
        "session_id" => "session-1"
      })

    assert {:error, reason} = complete_with(repl, runner)
    assert reason == Termination.message(Termination.normalize("Claude Code", "error_max_turns"))
    refute retryable_empty?(reason)
  end

  test "a failed execution keeps the CLI's own prose as the termination detail" do
    {:ok, repl} = AgentRepl.start_link([])

    runner =
      result_runner(%{
        "subtype" => "error_during_execution",
        "is_error" => true,
        "result" => "tool loop aborted"
      })

    assert {:error, reason} = complete_with(repl, runner)

    assert reason ==
             Termination.message(
               Termination.normalize("Claude Code", "error_during_execution", "tool loop aborted")
             )

    refute retryable_empty?(reason)
  end

  test "a successful result with no text stays a retryable empty round" do
    {:ok, repl} = AgentRepl.start_link([])

    runner =
      result_runner(%{"subtype" => "success", "is_error" => false, "session_id" => "session-1"})

    assert {:error, reason} = complete_with(repl, runner)
    assert retryable_empty?(reason)
  end

  test "text without a session id is a hard error, not an empty round" do
    {:ok, repl} = AgentRepl.start_link([])
    runner = result_runner(%{"subtype" => "success", "is_error" => false, "result" => "answer"})

    assert {:error, reason} = complete_with(repl, runner)
    refute retryable_empty?(reason)
  end

  defp result_runner(event) do
    fn _invocation, consume ->
      consume.(lines([Map.put(event, "type", "result")]))
      {:ok, 0}
    end
  end

  defp retryable_empty?(reason) do
    case Termination.coerce(reason) do
      nil -> false
      termination -> Termination.retryable?(termination)
    end
  end

  defp complete_with(repl, runner) do
    ClaudeCode.complete(
      [%{role: "user", text: "hello"}],
      repl,
      fn _ -> :ok end,
      fn _ -> :ok end,
      fn -> [] end,
      brood_executable: "/fake/brood",
      agent_id: "agent-1",
      run: runner
    )
  end

  defp mcp_paths(invocation) do
    index = Enum.find_index(invocation.args, &(&1 == "--mcp-config"))
    [Enum.at(invocation.args, index + 1)]
  end

  defp claude_script(body) do
    """
    #!/bin/sh
    if [ "$1" = "auth" ]; then
      printf '%s\\n' '{"loggedIn":true,"authMethod":"claude.ai"}'
      exit 0
    fi
    #{body}
    """
  end

  defp lines(events), do: Enum.map_join(events, "", &(Jason.encode!(&1) <> "\n"))

  defp bridge_eval(socket, token, id, code) do
    :ok =
      :gen_tcp.send(
        socket,
        Jason.encode!(%{id: id, token: token, code: code, description: "Testing"}) <> "\n"
      )

    {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
    Jason.decode!(line)
  end

  @tag :tmp_dir
  test "a CLI held silent by an in-flight eval outlives the idle window", %{tmp_dir: tmp} do
    previous = Application.fetch_env(:brood_server, :repl_bridge_heartbeat_ms)
    Application.put_env(:brood_server, :repl_bridge_heartbeat_ms, 100)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:brood_server, :repl_bridge_heartbeat_ms, value)
        :error -> Application.delete_env(:brood_server, :repl_bridge_heartbeat_ms)
      end
    end)

    {:ok, repl} = AgentRepl.start_link([])
    argv = Path.join(tmp, "argv")

    # A CLI that issues one tool call and then says nothing at all until the
    # result: exactly the shape that used to sit unread until Claude's own
    # 1800s MCP abort. It records its argv so the test can reach the same
    # bridge the run created and play the CLI's side of that tool call.
    silent = Path.join(tmp, "silent-claude")

    File.write!(
      silent,
      claude_script("""
      printf '%s\\n' "$*" > #{argv}
      sleep 1.1
      printf '{"type":"result","result":"done","session_id":"s3"}\\n'
      """)
    )

    File.chmod!(silent, 0o755)

    task = Task.async(fn -> complete_real(repl, silent, idle_timeout: 400) end)

    bridge = await_bridge(argv)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    # 700ms inside one eval, with no CLI output before or after it until the
    # result at ~1.1s. Every stretch exceeds the 400ms idle window on its own.
    assert %{"status" => "success"} =
             bridge_eval(socket, bridge.token, 1, "Process.sleep(700)\n:ok")

    :gen_tcp.close(socket)

    assert {:ok, %{text: "done"}} = Task.await(task, 5_000)
  end

  @tag :tmp_dir
  test "a timed-out run kills the CLI process instead of leaking it", %{tmp_dir: tmp} do
    {:ok, repl} = AgentRepl.start_link([])
    pidfile = Path.join(tmp, "cli.pid")

    leaky = Path.join(tmp, "leaky-claude")

    File.write!(
      leaky,
      claude_script("""
      echo $$ > #{pidfile}
      sleep 30
      """)
    )

    File.chmod!(leaky, 0o755)

    assert {:error, reason} = complete_real(repl, leaky, idle_timeout: 200)
    assert reason =~ "timed out"

    os_pid = pidfile |> File.read!() |> String.trim()
    refute os_pid == ""

    # Port.close/1 alone left this process alive for the life of the daemon.
    assert eventually(fn ->
             match?(
               {_, code} when code != 0,
               System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)
             )
           end),
           "CLI process #{os_pid} survived the timed-out run"
  end

  test "the bridge keeps serving after the CLI reconnects" do
    {:ok, repl} = AgentRepl.start_link([])
    bridge = ReplBridge.start(repl, fn -> [] end, [])

    {:ok, first} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"output" => "2"} = bridge_eval(first, bridge.token, 1, "1 + 1")
    :gen_tcp.close(first)

    # A one-shot accept left the reconnect queued in the kernel forever, with
    # the tool call unread and no error raised anywhere.
    {:ok, second} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"output" => "4"} = bridge_eval(second, bridge.token, 2, "2 + 2")
    :gen_tcp.close(second)
    ReplBridge.stop(bridge)
  end

  test "a tool call that crashes past the eval yields a failure result and the loop survives" do
    {:ok, repl} = AgentRepl.start_link([])

    # The inbox drain runs after a successful eval, while the response is built —
    # the same unguarded region peek_attachments crashed in. A crash here must
    # become this call's failure result, not kill the bridge task (which is
    # linked to the run) and take the whole turn down with it.
    boom = fn -> raise "inbox boom" end
    bridge = ReplBridge.start(repl, boom, [])

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    assert %{"id" => 1, "status" => "failure", "output" => output} =
             bridge_eval(socket, bridge.token, 1, "1 + 1")

    assert output =~ "REPL error"

    # The serve loop is still alive: a second call on the same connection is
    # still answered rather than meeting a socket the crash closed.
    assert %{"id" => 2, "status" => "failure"} =
             bridge_eval(socket, bridge.token, 2, "2 + 2")

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  defp await_bridge(argv) do
    assert eventually(fn -> File.exists?(argv) end), "the CLI never recorded its argv"

    args = argv |> File.read!() |> String.trim() |> String.split(" ")
    index = Enum.find_index(args, &(&1 == "--mcp-config"))
    config = args |> Enum.at(index + 1) |> File.read!() |> Jason.decode!()
    [_host, port, token | _] = config["mcpServers"]["brood"]["args"] |> tl()

    %{port: String.to_integer(port), token: token}
  end

  defp eventually(fun, attempts \\ 50) do
    Enum.reduce_while(1..attempts, false, fn _, _ ->
      if fun.() do
        {:halt, true}
      else
        Process.sleep(100)
        {:cont, false}
      end
    end)
  end

  # The tier is a billing claim. A run authenticated by an ambient API key spends
  # the user's metered credit, so it must not report itself as a subscription.
  defp install_claude(status) do
    dir = Path.join(System.tmp_dir!(), "claude-tier-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    executable = Path.join(dir, "claude")

    File.write!(
      executable,
      "#!/bin/sh\ncat <<'JSON'\n" <> Jason.encode!(status) <> "\nJSON\n"
    )

    File.chmod!(executable, 0o755)

    previous_path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> previous_path)

    on_exit(fn ->
      System.put_env("PATH", previous_path)
      File.rm_rf(dir)
    end)

    executable
  end

  defp run_for_tier(runner_parent) do
    {:ok, repl} = AgentRepl.start_link([])

    runner = fn _invocation, consume ->
      consume.(
        lines([
          %{
            "type" => "assistant",
            "message" => %{
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "tool-1",
                  "name" => "mcp__brood__elixir_repl",
                  "input" => %{"code" => "1 + 1", "description" => "Calculating"}
                }
              ]
            }
          },
          %{
            "type" => "user",
            "message" => %{
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "tool-1",
                  "content" => [%{"type" => "text", "text" => "2"}],
                  "is_error" => false
                }
              ]
            }
          },
          %{
            "type" => "result",
            "is_error" => false,
            "session_id" => "session-1",
            "result" => "done",
            "usage" => %{"input_tokens" => 10}
          }
        ])
      )

      {:ok, 0}
    end

    ClaudeCode.complete(
      [%{role: "user", text: "go"}],
      repl,
      fn _ -> :ok end,
      &send(runner_parent, {:tool, &1}),
      fn -> [] end,
      brood_executable: "/fake/brood",
      agent_id: "agent-1",
      run: runner
    )
  end

  test "a run authenticated by an ambient API key is not labelled subscription" do
    install_claude(%{
      "loggedIn" => true,
      "authMethod" => "api_key",
      "apiKeySource" => "ANTHROPIC_API_KEY"
    })

    assert {:ok, %{service_tier: "default"}} = run_for_tier(self())
    assert_receive {:tool, %{event: "metadata.updated", metadata: %{service_tier: "default"}}}
    refute_receive {:tool, %{metadata: %{service_tier: "subscription"}}}, 0
  end

  test "a run on a Claude Code subscription login keeps the subscription tier" do
    install_claude(%{
      "loggedIn" => true,
      "authMethod" => "claude.ai",
      "subscriptionType" => "max"
    })

    assert {:ok, %{service_tier: "subscription"}} = run_for_tier(self())

    assert_receive {:tool,
                    %{event: "metadata.updated", metadata: %{service_tier: "subscription"}}}
  end

  test "a bad heartbeat override cannot kill the bridge's liveness beat" do
    previous = Application.fetch_env(:brood_server, :repl_bridge_heartbeat_ms)
    # An unset key restored as nil is the shape that reached Process.sleep(nil)
    # and silently killed the beater for every later run in the VM.
    Application.put_env(:brood_server, :repl_bridge_heartbeat_ms, nil)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:brood_server, :repl_bridge_heartbeat_ms, value)
        :error -> Application.delete_env(:brood_server, :repl_bridge_heartbeat_ms)
      end
    end)

    {:ok, repl} = AgentRepl.start_link([])
    bridge = ReplBridge.start(repl, fn -> [] end, [], activity: self())

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, bridge.port, [:binary, packet: :line, active: false])

    # The beater runs unlinked, so its death is silent to the eval: the tool
    # call still answers while the run quietly loses its liveness signal. The
    # crash report is the observable symptom.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"output" => "2"} = bridge_eval(socket, bridge.token, 1, "1 + 1")
        assert_receive {:brood_bridge_activity, _ref}, 1_000
        Process.sleep(200)
      end)

    refute log =~ "Process.sleep"
    refute log =~ "beat_loop"

    assert %{"output" => "4"} = bridge_eval(socket, bridge.token, 2, "2 + 2")

    :gen_tcp.close(socket)
    ReplBridge.stop(bridge)
  end

  defp typesafe_ok(choice, confidence) do
    {:ok,
     %{
       status: 200,
       body: %{
         "answers" => %{
           "decision" => %{
             "type" => "choice",
             "choice" => choice,
             "confidence" => confidence,
             "probabilities" => %{choice => confidence}
           },
           "reason" => %{
             "type" => "choice",
             "choice" => "unrelated",
             "confidence" => 0.9,
             "probabilities" => %{"unrelated" => 0.9}
           }
         }
       }
     }}
  end
end
