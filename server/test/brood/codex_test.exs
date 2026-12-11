defmodule Brood.Server.CodexTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentRepl, Attachments, Codex}
  alias Brood.Server.Provider.{Capabilities, Router}
  alias Brood.Server.Provider.Usage, as: ProviderUsage

  setup do
    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_typesafe = System.get_env("TYPESAFE_API_KEY")
    previous_probe = Application.get_env(:brood_server, :codex_auth_probe)
    state = Path.join(System.tmp_dir!(), "brood-codex-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    System.put_env("BROOD_STATE_DIR", state)
    System.put_env("TYPESAFE_API_KEY", "ts-test-key")

    Application.put_env(:brood_server, :codex_auth_probe, fn _path ->
      {:ok, "Logged in using ChatGPT\n"}
    end)

    Codex.clear_discovered_models()

    on_exit(fn ->
      Codex.clear_discovered_models()

      if previous_typesafe,
        do: System.put_env("TYPESAFE_API_KEY", previous_typesafe),
        else: System.delete_env("TYPESAFE_API_KEY")

      if previous_probe,
        do: Application.put_env(:brood_server, :codex_auth_probe, previous_probe),
        else: Application.delete_env(:brood_server, :codex_auth_probe)

      System.put_env(
        "BROOD_STATE_DIR",
        previous_state || Application.fetch_env!(:brood_server, :test_state_dir)
      )

      File.rm_rf(state)
    end)

    {:ok, state_dir: state}
  end

  defp complete_with_events(messages, repl, events, opts) do
    test_pid = self()
    deltas = Agent.start_link(fn -> [] end) |> elem(1)
    tools = Agent.start_link(fn -> [] end) |> elem(1)

    runner = fn invocation, consume ->
      send(test_pid, {:invocation, invocation})
      send(test_pid, {:stdin_content, File.read!(invocation.stdin)})
      send(test_pid, {:prompt_content, File.read!(invocation.prompt)})
      send(test_pid, {:hook_content, File.read!(invocation.hook)})
      send(test_pid, {:hook_mode, File.stat!(invocation.hook).mode})
      send(test_pid, {:root_mode, File.stat!(invocation.cwd).mode})

      Enum.each(events, fn event ->
        line = if is_binary(event), do: event, else: Jason.encode!(event) <> "\n"
        consume.(line)
      end)

      {:ok, Keyword.get(opts, :exit_status, 0)}
    end

    opts =
      opts
      |> Keyword.put_new(:codex_executable, "/fake/codex")
      |> Keyword.put_new(:brood_executable, "/fake/brood")
      |> Keyword.put_new(:run, runner)

    result =
      Codex.complete(
        messages,
        repl,
        fn delta -> Agent.update(deltas, &(&1 ++ [delta])) end,
        fn event -> Agent.update(tools, &(&1 ++ [event])) end,
        fn -> [] end,
        opts
      )

    collected_deltas = Agent.get(deltas, & &1)
    collected_tools = Agent.get(tools, & &1)
    Agent.stop(deltas)
    Agent.stop(tools)

    {result, collected_deltas, collected_tools}
  end

  defp config_values(args) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn
      ["-c", val] -> [val]
      _ -> []
    end)
  end

  test "builds canonical first-turn codex exec args, isolates root, and writes deny hook" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-first-turn")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-001"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "hello from codex"}
      },
      %{
        "type" => "turn.completed",
        "usage" => %{
          "input_tokens" => 1_200,
          "cached_input_tokens" => 800,
          "output_tokens" => 45
        }
      }
    ]

    {result, deltas, tools} =
      complete_with_events(
        [%{role: "user", text: "say hi"}],
        repl,
        events,
        model: "gpt-5.6-sol",
        effort: "high",
        instructions: "System prompt body"
      )

    assert {:ok, response} = result
    assert response.text == "hello from codex"
    assert response.provider == "codex"
    assert response.model == "gpt-5.6-sol"
    refute Map.has_key?(response, :input_tokens)
    refute Map.has_key?(response, :cached_input_tokens)
    assert response.output_tokens == 45
    assert response.service_tier == "subscription"

    assert response.provider_session == %{
             provider: "codex",
             model: "gpt-5.6-sol",
             session_id: "thread-001",
             version: Codex.session_version(),
             cwd: Codex.sandbox_dir()
           }

    assert deltas == ["hello from codex"]

    assert Enum.any?(tools, fn
             %{event: "metadata.updated", metadata: %{output_tokens: 45} = meta} ->
               not Map.has_key?(meta, :input_tokens)

             _ ->
               false
           end)

    assert_receive {:invocation, inv}
    assert_receive {:stdin_content, stdin}
    assert_receive {:prompt_content, "System prompt body"}
    assert_receive {:hook_mode, hook_mode}
    assert_receive {:root_mode, root_mode}

    assert Bitwise.band(root_mode, 0o777) == 0o700
    assert Bitwise.band(hook_mode, 0o777) == 0o700
    assert stdin =~ "say hi"

    assert Enum.take(inv.args, 12) == [
             "exec",
             "--json",
             "--ignore-user-config",
             "--ignore-rules",
             "--skip-git-repo-check",
             "--color",
             "never",
             "--model",
             "gpt-5.6-sol",
             "--dangerously-bypass-hook-trust",
             "-C",
             inv.cwd
           ]

    assert List.last(inv.args) == "-"
    refute "--ephemeral" in inv.args

    cfgs = config_values(inv.args)
    assert ~s(sandbox_mode="read-only") in cfgs
    assert ~s(approval_policy="never") in cfgs
    assert ~s(model_reasoning_effort="high") in cfgs
    assert ~s(model_instructions_file="#{inv.prompt}") in cfgs
    assert "project_doc_max_bytes=0" in cfgs
    assert ~s(web_search="disabled") in cfgs
    assert "agents.enabled=false" in cfgs
    assert "features.shell_tool=false" in cfgs
    assert "features.unified_exec=false" in cfgs
    refute "features.code_mode_host=false" in cfgs
    assert "features.skip_host_skill_discovery=true" in cfgs
    assert "features.omit_skill_descriptions=true" in cfgs
    assert inv.cwd == Codex.sandbox_dir()
    assert File.dir?(inv.cwd)
    refute File.exists?(inv.prompt)
    assert ~s(mcp_servers.brood.command="/fake/brood") in cfgs
    assert ~s(mcp_servers.brood.cwd="#{inv.cwd}") in cfgs
    assert "mcp_servers.brood.enabled=true" in cfgs
    assert ~s(mcp_servers.brood.tools.elixir_repl.approval_mode="approve") in cfgs
    assert Enum.any?(cfgs, &String.starts_with?(&1, "mcp_servers.brood.args=[\"__mcp_stdio\","))
    assert Enum.any?(cfgs, &(&1 =~ ~s(matcher=".*")))
  end

  test "resume turn uses codex exec resume without -C or --color and preserves session" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-resume")

    events = [
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_1", "type" => "agent_message", "text" => "resumed ok"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 500, "output_tokens" => 10}}
    ]

    {result, _deltas, _tools} =
      complete_with_events(
        [%{role: "user", text: "follow up"}],
        repl,
        events,
        model: "gpt-5.6-sol",
        provider_session: %{
          provider: "codex",
          model: "gpt-5.6-sol",
          session_id: "01999999-aaaa-7bbb-8ccc-111111111111",
          version: Codex.session_version(),
          cwd: Codex.sandbox_dir()
        }
      )

    assert {:ok, response} = result
    assert response.text == "resumed ok"
    assert response.provider_session.session_id == "01999999-aaaa-7bbb-8ccc-111111111111"
    assert response.provider_session.version == Codex.session_version()
    assert response.provider_session.cwd == Codex.sandbox_dir()

    assert_receive {:invocation, inv}
    assert Enum.take(inv.args, 2) == ["exec", "resume"]
    refute "-C" in inv.args
    refute "--color" in inv.args
    assert inv.cwd == Codex.sandbox_dir()
    assert File.dir?(inv.cwd)
    assert Enum.take(inv.args, -2) == ["01999999-aaaa-7bbb-8ccc-111111111111", "-"]
    cfgs = config_values(inv.args)
    assert ~s(sandbox_mode="read-only") in cfgs
    refute "features.code_mode_host=false" in cfgs
    assert ~s(mcp_servers.brood.cwd="#{inv.cwd}") in cfgs
    assert ~s(mcp_servers.brood.tools.elixir_repl.approval_mode="approve") in cfgs
  end

  test "legacy codex provider_session without current version starts a fresh exec turn instead of resuming" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-legacy-version")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-v2"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "replayed fresh"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 120, "output_tokens" => 8}}
    ]

    {result, _deltas, _tools} =
      complete_with_events(
        [%{role: "user", text: "follow up"}],
        repl,
        events,
        model: "gpt-5.6-sol",
        provider_session: %{
          provider: "codex",
          model: "gpt-5.6-sol",
          session_id: "thread-legacy-deleted-cwd"
        }
      )

    assert {:ok,
            %{
              text: "replayed fresh",
              provider_session: %{session_id: "thread-v2", version: v, cwd: cwd}
            }} = result

    assert v == Codex.session_version()
    assert cwd == Codex.sandbox_dir()
    assert_receive {:invocation, inv}
    assert Enum.take(inv.args, 2) == ["exec", "--json"]
    refute "resume" in inv.args
  end

  test "codex provider_session with relocated sandbox cwd starts fresh, and deleted current sandbox is recreated before resume" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-cwd-guard")

    fresh_events = [
      %{"type" => "thread.started", "thread_id" => "thread-relocated-fresh"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "fresh cwd"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 90, "output_tokens" => 6}}
    ]

    # Relocated state_dir (matching version, different cwd) must NOT resume.
    {relocated_res, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "after move"}],
        repl,
        fresh_events,
        model: "gpt-5.6-sol",
        provider_session: %{
          provider: "codex",
          model: "gpt-5.6-sol",
          session_id: "thread-old-state-dir",
          version: Codex.session_version(),
          cwd: "/some/other/state_dir/codex-sandbox"
        }
      )

    assert {:ok, %{provider_session: %{session_id: "thread-relocated-fresh", cwd: current_cwd}}} =
             relocated_res

    assert current_cwd == Codex.sandbox_dir()
    assert_receive {:invocation, fresh_inv}
    assert Enum.take(fresh_inv.args, 2) == ["exec", "--json"]
    refute "resume" in fresh_inv.args

    # Deleting the current sandbox_dir externally between turns must recreate it
    # before spawning `codex exec resume` so hooks and MCP still have a valid cwd.
    File.rm_rf!(current_cwd)
    refute File.dir?(current_cwd)

    resume_events = [
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_1", "type" => "agent_message", "text" => "recreated ok"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 80, "output_tokens" => 5}}
    ]

    {resumed_res, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "after sandbox rm"}],
        repl,
        resume_events,
        model: "gpt-5.6-sol",
        provider_session: %{
          provider: "codex",
          model: "gpt-5.6-sol",
          session_id: "thread-relocated-fresh",
          version: Codex.session_version(),
          cwd: current_cwd
        }
      )

    assert {:ok, %{text: "recreated ok"}} = resumed_res
    assert_receive {:invocation, resume_inv}
    assert Enum.take(resume_inv.args, 2) == ["exec", "resume"]
    assert resume_inv.cwd == current_cwd
    assert File.dir?(resume_inv.cwd)
  end

  test "mismatched model or provider does not resume and starts a fresh exec turn" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-model-switch")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-new"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "fresh turn"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 100, "output_tokens" => 5}}
    ]

    {result, _deltas, _tools} =
      complete_with_events(
        [%{role: "user", text: "hi"}],
        repl,
        events,
        model: "gpt-6-astra",
        provider_session: %{
          provider: "codex",
          model: "gpt-5.6-sol",
          session_id: "thread-old",
          version: Codex.session_version(),
          cwd: Codex.sandbox_dir()
        }
      )

    assert {:ok, %{provider_session: %{session_id: "thread-new"}}} = result
    assert_receive {:invocation, inv}
    assert Enum.take(inv.args, 2) == ["exec", "--json"]
    refute "resume" in inv.args
  end

  test "tools: [] turn uses --ephemeral, omits mcp_servers.brood, sets .* hook matcher, and allows nil repl/agent_id" do
    events = [
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "compact summary"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 200, "output_tokens" => 30}}
    ]

    {result, _deltas, _tools} =
      complete_with_events(
        [%{role: "user", text: "summarize"}],
        nil,
        events,
        tools: [],
        brood_executable: nil,
        provider_session: %{provider: "codex", model: "gpt-5.6-luna", session_id: "old"}
      )

    assert {:ok, response} = result
    assert response.text == "compact summary"
    assert response.provider_session == nil

    assert_receive {:invocation, inv}
    assert "--ephemeral" in inv.args
    refute "resume" in inv.args

    cfgs = config_values(inv.args)
    assert "features.code_mode_host=false" in cfgs
    refute Enum.any?(cfgs, &String.starts_with?(&1, "mcp_servers.brood."))
    assert Enum.any?(cfgs, &(&1 =~ ~s(matcher=".*")))
  end

  test "passes -i for image attachments and properly TOML-escapes special path characters", %{
    state_dir: state_dir
  } do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-images")

    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
    {:ok, stored} = Attachments.store(png, "image/png", "codex-images", state_dir)

    tricky_root = Path.join(state_dir, ~s(dir with "quotes" and \\slash))

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-img"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "saw image"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 300, "output_tokens" => 12}}
    ]

    {result, _deltas, _tools} =
      complete_with_events(
        [%{role: "user", text: "inspect", attachments: [stored]}],
        repl,
        events,
        root: tricky_root
      )

    assert {:ok, %{text: "saw image"}} = result
    assert_receive {:invocation, inv}

    img_idx = Enum.find_index(inv.args, &(&1 == "-i"))
    assert is_integer(img_idx)
    assert Enum.at(inv.args, img_idx + 1) == stored.path
    # -i must appear before -c overrides so clap cannot swallow the trailing `-`
    first_c_idx = Enum.find_index(inv.args, &(&1 == "-c"))
    assert img_idx < first_c_idx

    cfgs = config_values(inv.args)
    prompt_cfg = Enum.find(cfgs, &String.starts_with?(&1, "model_instructions_file="))
    assert prompt_cfg =~ ~S(\"quotes\")
    assert prompt_cfg =~ ~S(\\slash)
  end

  test "generated deny-builtin.sh hook enforces strict mcp__brood__ allowlist on normal turns and denies all on tools: []",
       %{
         state_dir: state_dir
       } do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-hook")
    hook_root = Path.join(state_dir, "hook-check")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-hook"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "item_0", "type" => "agent_message", "text" => "ok"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 50, "output_tokens" => 5}}
    ]

    {_result, _deltas, _tools} =
      complete_with_events(
        [%{role: "user", text: "hi"}],
        repl,
        events,
        root: hook_root,
        keep_root: true
      )

    assert_receive {:invocation, inv}

    run_hook = fn hook, payload ->
      System.cmd("sh", ["-c", ~s(printf '%s' "$2" | "$1"), "sh", hook, payload])
    end

    for tool_name <- ["Bash", "apply_patch", "read_file", "list_dir", "grep_files"] do
      {out, 0} = run_hook.(inv.hook, Jason.encode!(%{tool_name: tool_name, tool_input: %{}}))
      decoded = Jason.decode!(out)
      assert decoded["hookSpecificOutput"]["permissionDecision"] == "deny"
    end

    {allow_out, 0} =
      run_hook.(
        inv.hook,
        ~s({"tool_name": "mcp__brood__elixir_repl", "tool_input": {"code": "1 + 1"}})
      )

    assert String.trim(allow_out) == ""

    no_tools_root = Path.join(state_dir, "hook-no-tools")

    {_result2, _d2, _t2} =
      complete_with_events(
        [%{role: "user", text: "compact"}],
        nil,
        events,
        tools: [],
        brood_executable: nil,
        root: no_tools_root,
        keep_root: true
      )

    assert_receive {:invocation, inv2}

    {denied_mcp, 0} =
      run_hook.(inv2.hook, ~s({"tool_name":"mcp__brood__elixir_repl","tool_input":{}}))

    assert Jason.decode!(denied_mcp)["hookSpecificOutput"]["permissionDecision"] == "deny"
  end

  test "parses reasoning, mcp_tool_call without duplicates, ignores CLI warning items, and reports turn.failed" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-events")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-ev"},
      %{
        "type" => "item.completed",
        "item" => %{
          "id" => "item_warn",
          "type" => "error",
          "message" => "`--dangerously-bypass-hook-trust` is enabled."
        }
      },
      %{"type" => "item.started", "item" => %{"id" => "r1", "type" => "reasoning"}},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "r1", "type" => "reasoning", "text" => "thinking step"}
      },
      %{
        "type" => "item.started",
        "item" => %{
          "id" => "call_1",
          "type" => "mcp_tool_call",
          "server" => "brood",
          "tool" => "elixir_repl",
          "arguments" => %{"code" => "1 + 1", "description" => "Add numbers"},
          "status" => "in_progress"
        }
      },
      %{
        "type" => "item.completed",
        "item" => %{
          "id" => "call_1",
          "type" => "mcp_tool_call",
          "server" => "brood",
          "tool" => "elixir_repl",
          "arguments" => %{"code" => "1 + 1", "description" => "Add numbers"},
          "result" => %{"content" => [%{"type" => "text", "text" => "2"}]},
          "error" => nil,
          "status" => "completed"
        }
      },
      # Transient reconnect error before turn completes must not fail the turn
      %{"type" => "error", "message" => "Reconnecting... 1/5"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "m1", "type" => "agent_message", "text" => "The answer is 2."}
      },
      %{
        "type" => "turn.completed",
        "usage" => %{
          "input_tokens" => 900,
          "cached_input_tokens" => 400,
          "output_tokens" => 25,
          "reasoning_output_tokens" => 10
        }
      }
    ]

    {result, _deltas, tools} =
      complete_with_events([%{role: "user", text: "compute"}], repl, events, [])

    assert {:ok, %{text: "The answer is 2."}} = result

    started = Enum.filter(tools, &(&1.event == "tool.started"))
    completed = Enum.filter(tools, &(&1.event == "tool.completed"))
    assert length(started) == 1
    assert length(completed) == 1

    assert [%{tool: "elixir_repl", call_id: "call_1", description: "Add numbers", code: "1 + 1"}] =
             started

    assert [
             %{
               tool: "elixir_repl",
               call_id: "call_1",
               status: "success",
               output: "2",
               files_changed: 0
             }
           ] = completed

    assert Enum.any?(tools, &(&1.event == "reasoning.part"))
    assert Enum.any?(tools, &(&1 == %{event: "reasoning.delta", text: "thinking step"}))

    # turn.failed returns an error
    {failed, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "boom"}],
        repl,
        [
          %{"type" => "thread.started", "thread_id" => "thread-fail"},
          %{"type" => "turn.failed", "error" => %{"message" => "quota exceeded"}}
        ],
        []
      )

    assert {:error, reason} = failed
    assert reason =~ "quota exceeded"
  end

  test "ReplBridge round-trip evaluates Elixir inside AgentRepl and injects inbox steering" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-bridge-roundtrip")

    inbox_delivered = Agent.start_link(fn -> false end) |> elem(1)

    on_inbox = fn ->
      if Agent.get_and_update(inbox_delivered, fn seen -> {seen, true} end) do
        []
      else
        [%{from: "parent", text: "steered message from parent"}]
      end
    end

    runner = fn invocation, consume ->
      # Extract host, port, token from `-c mcp_servers.brood.args=[...]`
      cfgs = config_values(invocation.args)
      args_cfg = Enum.find(cfgs, &String.starts_with?(&1, "mcp_servers.brood.args="))

      ["__mcp_stdio", host, port_str, token, _agent_id] =
        args_cfg |> String.replace_prefix("mcp_servers.brood.args=", "") |> Jason.decode!()

      port = String.to_integer(port_str)

      {:ok, sock} =
        :gen_tcp.connect(String.to_charlist(host), port, [:binary, packet: :line, active: false])

      req =
        Jason.encode!(%{
          "token" => token,
          "id" => 1,
          "code" => "21 * 2",
          "description" => "Multiply"
        }) <> "\n"

      :ok = :gen_tcp.send(sock, req)
      {:ok, resp_line} = :gen_tcp.recv(sock, 0, 5_000)
      :gen_tcp.close(sock)

      resp = Jason.decode!(resp_line)
      assert resp["status"] == "success", "unexpected bridge response: #{inspect(resp)}"
      assert resp["output"] =~ "42"
      assert resp["output"] =~ "steered message from parent"

      consume.(Jason.encode!(%{"type" => "thread.started", "thread_id" => "thread-rt"}) <> "\n")

      consume.(
        Jason.encode!(%{
          "type" => "item.started",
          "item" => %{
            "id" => "item_rt",
            "type" => "mcp_tool_call",
            "server" => "brood",
            "tool" => "elixir_repl",
            "arguments" => %{"code" => "21 * 2", "description" => "Multiply"}
          }
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{
            "id" => "item_rt",
            "type" => "mcp_tool_call",
            "server" => "brood",
            "tool" => "elixir_repl",
            "arguments" => %{"code" => "21 * 2", "description" => "Multiply"},
            "result" => %{"content" => [%{"type" => "text", "text" => resp["output"]}]},
            "status" => "completed"
          }
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{"id" => "item_msg", "type" => "agent_message", "text" => "Result is 42"}
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "turn.completed",
          "usage" => %{"input_tokens" => 400, "cached_input_tokens" => 100, "output_tokens" => 15}
        }) <> "\n"
      )

      {:ok, 0}
    end

    tools = Agent.start_link(fn -> [] end) |> elem(1)

    assert {:ok, response} =
             Codex.complete(
               [%{role: "user", text: "multiply"}],
               repl,
               fn _ -> :ok end,
               fn ev -> Agent.update(tools, &(&1 ++ [ev])) end,
               on_inbox,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               run: runner
             )

    assert response.text == "Result is 42"
    completed = tools |> Agent.get(& &1) |> Enum.filter(&(&1.event == "tool.completed"))
    assert length(completed) == 1
    assert hd(completed).output =~ "42"
    Agent.stop(tools)
    Agent.stop(inbox_delivered)
  end

  test "list_models parses codex debug models JSON, caches limits/efforts, and clamps unsupported effort" do
    catalog_json =
      Jason.encode!(%{
        "models" => [
          %{
            "slug" => "gpt-6.2-sol",
            "display_name" => "GPT-6.2-Sol",
            "description" => "Fast coding model",
            "context_window" => 500_000,
            "default_reasoning_level" => "low",
            "supported_reasoning_levels" => [
              %{"effort" => "low"},
              %{"effort" => "medium"},
              %{"effort" => "high"}
            ],
            "visibility" => "list"
          },
          %{
            "slug" => "codex-auto-review",
            "display_name" => "Auto Review",
            "context_window" => 272_000,
            "visibility" => "hide"
          }
        ]
      })

    assert {:ok, %{source: :codex_subscription, models: models}} =
             Codex.list_models(
               codex_executable: "/fake/codex",
               models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
               remember_discovered: true
             )

    assert [
             %{
               model: "gpt-6.2-sol",
               context_limit: 500_000,
               effort_levels: ["low", "medium", "high"],
               default_effort: "low"
             }
           ] =
             models

    assert Codex.context_limit("gpt-6.2-sol") == 500_000
    assert Router.context_limit("codex", "gpt-6.2-sol") == 500_000
    assert Codex.supported_efforts("gpt-6.2-sol") == ["low", "medium", "high"]

    # Requesting unsupported "ultra" clamps to nearest supported "high"
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-clamp")

    events = [
      %{"type" => "thread.started", "thread_id" => "t-clamp"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "m", "type" => "agent_message", "text" => "clamped"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 10, "output_tokens" => 2}}
    ]

    {result, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "hi"}],
        repl,
        events,
        model: "gpt-6.2-sol",
        effort: "ultra"
      )

    assert {:ok, %{effort: "high"}} = result
    assert_receive {:invocation, inv}
    assert ~s(model_reasoning_effort="high") in config_values(inv.args)
  end

  test "capabilities and usage normalization reflect Codex CLI semantics" do
    caps = Capabilities.for_provider("codex")
    assert caps.native_session?
    refute caps.per_step_usage?
    assert caps.steering?
    refute caps.pruning?
    assert caps.compaction?

    usage =
      ProviderUsage.from_codex(%{
        "input_tokens" => 24_763,
        "cached_input_tokens" => 24_448,
        "output_tokens" => 122,
        "reasoning_output_tokens" => 40
      })

    assert usage.context_tokens == 0
    assert usage.cached_input_tokens == 24_448
    assert usage.uncached_input_tokens == 315
    assert usage.output_tokens == 122
  end

  test "replaying a tool result with image attachments (Brood.see) renders without crashing", %{
    state_dir: state_dir
  } do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-replay-img")
    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
    {:ok, stored} = Attachments.store(png, "image/png", "codex-replay-img", state_dir)

    tool_items =
      Brood.Server.Conversation.Messages.input_items(%{
        role: "tool",
        tool: "elixir_repl",
        status: "success",
        call_id: "call_see",
        code: "Brood.see(\"chart.png\")",
        output: "attached chart",
        attachments: [stored]
      })

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-see"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "m1", "type" => "agent_message", "text" => "replayed ok"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 500, "output_tokens" => 10}}
    ]

    {result, _d, _t} =
      complete_with_events(
        tool_items ++ [%{role: "user", text: "what did you see?"}],
        repl,
        events,
        []
      )

    assert {:ok, %{text: "replayed ok"}} = result
    assert_receive {:stdin_content, stdin}
    assert stdin =~ "[tool result (call_see)]"
    assert stdin =~ "attached chart"
    assert stdin =~ "[attached image]"
  end

  test "cumulative multi-tool turn usage emits telemetry without triggering false auto-compaction" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-multi-tool-usage")
    test_pid = self()
    handler_id = "codex-telemetry-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:brood, :provider, :turn],
      fn _event, measurements, metadata, _cfg ->
        send(test_pid, {:turn_telemetry, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-big"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "m1", "type" => "agent_message", "text" => "done after many tools"}
      },
      %{
        "type" => "turn.completed",
        "usage" => %{
          "input_tokens" => 900_000,
          "cached_input_tokens" => 840_000,
          "output_tokens" => 1_500
        }
      }
    ]

    {result, _d, _t} =
      complete_with_events([%{role: "user", text: "run 15 tools"}], repl, events, [])

    assert {:ok, response} = result
    refute Map.has_key?(response, :input_tokens)

    assert_receive {:turn_telemetry, measurements, %{provider: "codex"}}
    assert measurements.input_tokens == 60_000
    assert measurements.cache_read_tokens == 840_000
    assert measurements.output_tokens == 1_500

    metadata =
      Brood.Server.Conversation.Usage.merge_provider_metadata(
        %{provider: "codex", input_tokens_source: :estimated},
        Map.drop(response, [:text, :context_items, :next_input, :provider_session]),
        "codex"
      )

    conv_state = %{
      settings: %{provider: "codex", model: "gpt-5.6-sol"},
      metadata: metadata,
      messages: [%{role: "user", text: "run 15 tools"}, %{role: "assistant", text: "done"}]
    }

    refute Brood.Server.Conversation.Usage.auto_compact_needed?(conv_state)
  end

  test "resume turn that opens a replacement thread fails as a stale session so history is not silently dropped" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-stale-resume")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-brand-new"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "m1", "type" => "agent_message", "text" => "amnesia reply"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 100, "output_tokens" => 5}}
    ]

    {result, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "follow up"}],
        repl,
        events,
        model: "gpt-5.6-sol",
        provider_session: %{
          provider: "codex",
          model: "gpt-5.6-sol",
          session_id: "thread-expected-old",
          version: Codex.session_version(),
          cwd: Codex.sandbox_dir()
        }
      )

    assert {:error, reason} = result
    assert reason =~ "thread thread-expected-old not found"
  end

  test "ephemeral: true uses --ephemeral without session persistence and max_rounds caps ReplBridge evals" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-curator-limits")

    runner = fn invocation, consume ->
      send(self(), {:invocation, invocation})
      cfgs = config_values(invocation.args)
      args_cfg = Enum.find(cfgs, &String.starts_with?(&1, "mcp_servers.brood.args="))

      ["__mcp_stdio", host, port_str, token, _agent_id] =
        args_cfg |> String.replace_prefix("mcp_servers.brood.args=", "") |> Jason.decode!()

      {:ok, sock} =
        :gen_tcp.connect(String.to_charlist(host), String.to_integer(port_str), [
          :binary,
          packet: :line,
          active: false
        ])

      call = fn id ->
        req =
          Jason.encode!(%{
            "token" => token,
            "id" => id,
            "code" => "1 + 1",
            "description" => "Step"
          }) <> "\n"

        :ok = :gen_tcp.send(sock, req)
        {:ok, line} = :gen_tcp.recv(sock, 0, 5_000)
        Jason.decode!(line)
      end

      assert %{"status" => "success"} = call.(1)
      assert %{"status" => "success"} = call.(2)
      assert %{"status" => "failure", "output" => limit_err} = call.(3)
      assert limit_err =~ "max_rounds (2) reached"
      :gen_tcp.close(sock)

      consume.(Jason.encode!(%{"type" => "thread.started", "thread_id" => "t-eph"}) <> "\n")
      consume.("non-json banner line ignored cleanly\n")

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{
            "type" => "mcp_tool_call",
            "server" => "brood",
            "tool" => "elixir_repl",
            "arguments" => %{"code" => "1 + 1", "description" => "No id"},
            "result" => %{"content" => [%{"type" => "text", "text" => "2"}]},
            "status" => "completed"
          }
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{"id" => "m", "type" => "agent_message", "text" => "curated"}
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{"type" => "turn.completed", "usage" => %{"output_tokens" => 5}}) <> "\n"
      )

      {:ok, 0}
    end

    assert {:ok, response} =
             Codex.complete(
               [%{role: "user", text: "curate"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               ephemeral: true,
               max_rounds: 2,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               run: runner
             )

    assert response.text == "curated"
    assert response.provider_session == nil
    assert_receive {:invocation, inv}
    assert "--ephemeral" in inv.args
  end

  test "returns actionable auth failure when codex CLI is not signed in" do
    Application.put_env(:brood_server, :codex_auth_probe, fn _path -> {:error, :not_logged_in} end)

    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-signed-out")

    assert {:error, error} =
             Codex.complete(
               [%{role: "user", text: "hello"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood"
             )

    assert error =~ "Codex"
    assert error =~ "not signed in"
    assert length(String.split(error, "codex login")) == 2
  end

  test "aborts subprocess immediately on mismatched thread.started without executing trailing tool events" do
    Application.put_env(:brood_server, :codex_auth_probe, fn _path ->
      {:ok, "Logged in using ChatGPT\n"}
    end)

    dir = Path.join(System.tmp_dir!(), "codex-stale-abort-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    pid_file = Path.join(dir, "codex.pid")
    fake_codex = Path.join(dir, "fake-codex")

    File.write!(
      fake_codex,
      """
      #!/bin/sh
      printf '%s' "$$" > "#{pid_file}"
      printf '%s\n' '{"type":"thread.started","thread_id":"replacement-thread"}'
      printf '%s\n' '{"type":"item.started","item":{"id":"tool-1","type":"mcp_tool_call","server":"brood","tool":"elixir_repl","arguments":{"description":"should not run","code":"1 + 1"}}}'
      exec sleep 30
      """
    )

    File.chmod!(fake_codex, 0o700)

    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-stale-abort")
    parent = self()

    started_ms = System.monotonic_time(:millisecond)

    assert {:error, error} =
             Codex.complete(
               [%{role: "user", text: "continue"}],
               repl,
               fn delta -> send(parent, {:delta, delta}) end,
               fn event -> send(parent, {:tool_event, event}) end,
               fn -> [] end,
               agent_id: "codex-stale-abort",
               codex_executable: fake_codex,
               brood_executable: "/fake/brood",
               provider_session: %{
                 provider: "codex",
                 model: "gpt-5.6-luna",
                 session_id: "missing-thread-123",
                 version: Codex.session_version(),
                 cwd: Codex.sandbox_dir()
               }
             )

    elapsed_ms = System.monotonic_time(:millisecond) - started_ms
    assert error =~ "Codex thread missing-thread-123 not found"
    assert error =~ "replacement-thread"
    assert elapsed_ms < 5_000
    refute_received {:tool_event, _}
    pid = File.read!(pid_file) |> String.trim()
    assert pid != ""
    assert {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0
  end
end
