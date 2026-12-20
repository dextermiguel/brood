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

    refute Enum.any?(tools, &(&1[:event] == "metadata.updated"))

    assert_receive {:invocation, inv}
    assert_receive {:stdin_content, stdin}
    assert_receive {:prompt_content, prompt_content}
    assert String.starts_with?(prompt_content, "System prompt body")
    assert byte_size(prompt_content) > byte_size("System prompt body")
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

  test "halts only after delivering parallel MCP results and drops all remaining stream data" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-halt")
    owner = self()

    tool = fn phase, id ->
      %{
        type: phase,
        item: %{type: "mcp_tool_call", id: id, tool: "elixir_repl", result: %{content: id}}
      }
    end

    prose = fn text -> %{type: "item.completed", item: %{type: "agent_message", text: text}} end

    chunk =
      [
        %{type: "thread.started", thread_id: "halt-thread"},
        prose.("working"),
        tool.("item.started", "a"),
        tool.("item.started", "b"),
        tool.("item.completed", "b"),
        tool.("item.completed", "a"),
        tool.("item.started", "late"),
        prose.("late"),
        %{type: "turn.failed", message: "late"},
        prose.("unterminated")
      ]
      |> Enum.map_join("\n", &Jason.encode!/1)

    assert {:ok, %{text: "", provider_session: nil}} =
             Codex.complete(
               [%{role: "user", text: "compute"}],
               repl,
               fn text -> send(owner, {:seen, text}) end,
               fn event -> send(owner, {:seen, {event.event, event.call_id}}) end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               halt?: fn ->
                 send(owner, {:seen, :halt})
                 true
               end,
               run: fn _, consume ->
                 assert {:halt, _} = consume.(chunk)
                 assert {:halt, _} = consume.(Jason.encode!(prose.("another chunk")) <> "\n")
                 {:ok, 0}
               end
             )

    for expected <- [
          "working",
          {"tool.started", "a"},
          {"tool.started", "b"},
          {"tool.completed", "b"},
          {"tool.completed", "a"},
          :halt
        ] do
      assert_received {:seen, actual}
      assert actual == expected
    end

    refute_received {:seen, _}
  end

  test "a declined halt preserves the final reply, session and usage; failures cannot request a halt" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-continue")

    tool = %{
      type: "item.completed",
      item: %{type: "mcp_tool_call", id: "a", result: %{content: "ok"}}
    }

    messages = [%{role: "user", text: "compute"}]

    events = [
      %{type: "thread.started", thread_id: "continue-thread"},
      tool,
      %{type: "item.completed", item: %{type: "agent_message", text: "done"}},
      %{type: "turn.completed", usage: %{output_tokens: 17}}
    ]

    owner = self()

    assert {{:ok,
             %{
               text: "done",
               provider_session: %{session_id: "continue-thread"},
               output_tokens: 17
             }}, _, _} =
             complete_with_events(messages, repl, events,
               halt?: fn ->
                 send(owner, :checked)
                 false
               end
             )

    assert_received :checked
    refute_received :checked

    for failure <- ["{bad\n", %{type: "turn.failed", message: "failed"}] do
      assert {{:error, _}, _, _} =
               complete_with_events(messages, repl, [failure, tool],
                 halt?: fn -> flunk("already failed") end
               )
    end
  end

  test "a completed MCP item stops and reaps a CLI that never replies", %{state_dir: dir} do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-halt-port")
    exe = Path.join(dir, "fake-codex")
    pid_file = Path.join(dir, "codex.pid")

    File.write!(exe, """
    #!/bin/sh
    echo $$ > "#{pid_file}"
    echo '{"type":"item.completed","item":{"id":"a","type":"mcp_tool_call","result":{"content":"done"}}}'
    exec sleep 30
    """)

    File.chmod!(exe, 0o700)

    assert {:ok, %{text: "", provider_session: nil}} =
             Codex.complete(
               [%{role: "user", text: "compute"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: exe,
               brood_executable: "/fake/brood",
               idle_timeout: 2000,
               halt?: fn -> true end
             )

    pid = File.read!(pid_file) |> String.trim()
    assert {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0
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
            "visibility" => "list",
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

  test "list_models prefers context_window over max_context_window when both are present" do
    catalog_json =
      Jason.encode!(%{
        "models" => [
          %{
            "slug" => "gpt-6.3-astra",
            "display_name" => "GPT-6.3-Astra",
            "context_window" => 272_000,
            "max_context_window" => 872_000,
            "visibility" => "list"
          },
          %{
            "slug" => "gpt-fallback-max",
            "display_name" => "Fallback Max",
            "max_context_window" => 400_000,
            "visibility" => "list"
          }
        ]
      })

    assert {:ok, %{models: models}} =
             Codex.list_models(
               codex_executable: "/fake/codex",
               models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
               remember_discovered: false
             )

    limits = Map.new(models, &{&1.model, &1.context_limit})
    assert limits["gpt-6.3-astra"] == 272_000
    assert limits["gpt-fallback-max"] == 400_000
  end

  test "tools: [] leaves custom instructions verbatim while tool-enabled turns append the Codex REPL addendum" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-prompt-addendum")

    events = [
      %{"type" => "thread.started", "thread_id" => "thread-prompt-1"},
      %{
        "type" => "item.completed",
        "item" => %{"id" => "m1", "type" => "agent_message", "text" => "ok"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 50, "output_tokens" => 5}}
    ]

    {res_disabled, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "review"}],
        nil,
        events,
        tools: [],
        instructions: "Review-only prompt"
      )

    assert {:ok, _} = res_disabled
    assert_receive {:invocation, _}
    assert_receive {:stdin_content, _}
    assert_receive {:prompt_content, "Review-only prompt"}
    assert_receive {:hook_mode, _}
    assert_receive {:root_mode, _}

    {res_enabled, _d, _t} =
      complete_with_events(
        [%{role: "user", text: "edit"}],
        repl,
        events,
        instructions: "Normal prompt"
      )

    assert {:ok, _} = res_enabled
    assert_receive {:invocation, _}
    assert_receive {:stdin_content, _}
    assert_receive {:prompt_content, enabled_prompt}
    assert String.starts_with?(enabled_prompt, "Normal prompt\n\n")
    assert byte_size(enabled_prompt) > byte_size("Normal prompt\n\n")
  end

  test "first and resumed turns read single-request context occupancy and per-turn output deltas from the rollout" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-rollout-usage")
    codex_home = Path.join(System.tmp_dir!(), "codex-home-#{System.unique_integer([:positive])}")
    rollout_dir = Path.join([codex_home, "sessions", "2026", "12", "11"])
    File.mkdir_p!(rollout_dir)
    on_exit(fn -> File.rm_rf(codex_home) end)

    session_id = "01a2680a-c358-7381-885b-testrollout1"
    rollout_path = Path.join(rollout_dir, "rollout-2026-12-11T21-00-00-#{session_id}.jsonl")

    parent = self()
    handler_id = "codex-rollout-telemetry-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:brood, :provider, :turn],
      fn _event, measurements, metadata, _cfg ->
        send(parent, {:turn_telemetry, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    # First turn writes rollout with cumulative multi-step totals (900k input, 22_212 output)
    # and single-request last_token_usage (149_955 input, 149_504 cached) plus a trailing nil-info event.
    first_rollout_lines =
      [
        Jason.encode!(%{
          "type" => "event_msg",
          "payload" => %{
            "type" => "token_count",
            "info" => %{
              "last_token_usage" => %{
                "input_tokens" => 149_955,
                "cached_input_tokens" => 149_504,
                "output_tokens" => 93
              },
              "total_token_usage" => %{
                "input_tokens" => 9_373_769,
                "cached_input_tokens" => 9_240_704,
                "output_tokens" => 22_212
              }
            }
          }
        }),
        Jason.encode!(%{
          "type" => "event_msg",
          "payload" => %{"type" => "token_count", "info" => nil}
        })
      ]
      |> Enum.join("\n")
      |> Kernel.<>("\n")

    first_runner = fn _inv, consume ->
      File.write!(rollout_path, first_rollout_lines)

      [
        %{"type" => "thread.started", "thread_id" => session_id},
        %{
          "type" => "item.completed",
          "item" => %{"id" => "m1", "type" => "agent_message", "text" => "turn 1"}
        },
        %{
          "type" => "turn.completed",
          "usage" => %{
            "input_tokens" => 9_373_769,
            "cached_input_tokens" => 9_240_704,
            "output_tokens" => 22_212
          }
        }
      ]
      |> Enum.each(&consume.(Jason.encode!(&1) <> "\n"))

      {:ok, 0}
    end

    assert {:ok, first_resp} =
             Codex.complete(
               [%{role: "user", text: "first"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               codex_home: codex_home,
               run: first_runner
             )

    assert first_resp.input_tokens == 149_955
    assert first_resp.cached_input_tokens == 149_504
    assert first_resp.output_tokens == 22_212
    assert_receive {:turn_telemetry, m1, %{provider: "codex"}}
    assert m1.output_tokens == 22_212

    # Second (resumed) turn appends >260 KB of padding plus one new 60-output-token request,
    # while Codex CLI reports cumulative totals (9_524_077 input, 22_272 output) in turn.completed.
    # Brood must compute the exact delta (output: 60, cached: 150_016, uncached: 292) and
    # surface single-request context occupancy (150_308) even across tail-read boundaries.
    resumed_runner = fn _inv, consume ->
      padding =
        Jason.encode!(%{
          "type" => "response_item",
          "payload" => %{"blob" => String.duplicate("x", 270_000)}
        })

      next_token_event =
        Jason.encode!(%{
          "type" => "event_msg",
          "payload" => %{
            "type" => "token_count",
            "info" => %{
              "last_token_usage" => %{
                "input_tokens" => 150_308,
                "cached_input_tokens" => 150_016,
                "output_tokens" => 60
              },
              "total_token_usage" => %{
                "input_tokens" => 9_524_077,
                "cached_input_tokens" => 9_390_720,
                "output_tokens" => 22_272
              }
            }
          }
        })

      File.write!(rollout_path, padding <> "\n" <> next_token_event <> "\n", [:append])

      [
        %{"type" => "thread.started", "thread_id" => session_id},
        %{
          "type" => "item.completed",
          "item" => %{"id" => "m2", "type" => "agent_message", "text" => "turn 2"}
        },
        %{
          "type" => "turn.completed",
          "usage" => %{
            "input_tokens" => 9_524_077,
            "cached_input_tokens" => 9_390_720,
            "output_tokens" => 22_272
          }
        }
      ]
      |> Enum.each(&consume.(Jason.encode!(&1) <> "\n"))

      {:ok, 0}
    end

    assert {:ok, second_resp} =
             Codex.complete(
               [%{role: "user", text: "second"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               codex_home: codex_home,
               provider_session: first_resp.provider_session,
               run: resumed_runner
             )

    assert second_resp.input_tokens == 150_308
    assert second_resp.cached_input_tokens == 150_016
    assert second_resp.output_tokens == 60

    assert_receive {:turn_telemetry, m2, %{provider: "codex"}}
    assert m2.output_tokens == 60
    assert m2.cache_read_tokens == 150_016
    assert m2.input_tokens == 292

    # If a resumed turn's rollout does not advance (stale/unflushed file),
    # fall back to stream output_tokens and omit stale input_tokens.
    stale_runner = fn _inv, consume ->
      [
        %{"type" => "thread.started", "thread_id" => session_id},
        %{
          "type" => "item.completed",
          "item" => %{"id" => "m3", "type" => "agent_message", "text" => "turn 3"}
        },
        %{
          "type" => "turn.completed",
          "usage" => %{
            "input_tokens" => 1000,
            "cached_input_tokens" => 800,
            "output_tokens" => 35
          }
        }
      ]
      |> Enum.each(&consume.(Jason.encode!(&1) <> "\n"))

      {:ok, 0}
    end

    assert {:ok, third_resp} =
             Codex.complete(
               [%{role: "user", text: "third"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               codex_home: codex_home,
               provider_session: second_resp.provider_session,
               run: stale_runner
             )

    refute Map.has_key?(third_resp, :input_tokens)
    assert third_resp.output_tokens == 35
  end

  test "fallback context limits stay consistent across Codex, Router, and Curated catalogs and yield to discovered context_window" do
    Codex.clear_discovered_models()

    for %{model: model, context_limit: fallback_limit} <- Codex.models() do
      assert Codex.context_limit(model) == fallback_limit
      assert Router.context_limit("codex", model) == fallback_limit

      curated =
        Enum.find(
          Brood.Server.Provider.Curated.entries(),
          &(&1.provider == "codex" and &1.model == model)
        )

      assert curated.context_limit == fallback_limit
    end

    catalog_json =
      Jason.encode!(%{
        "models" => [
          %{
            "slug" => "gpt-6-astra",
            "display_name" => "GPT-6-Astra",
            "context_window" => 310_000,
            "max_context_window" => 872_000,
            "visibility" => "list"
          }
        ]
      })

    assert {:ok, _} =
             Codex.list_models(
               codex_executable: "/fake/codex",
               models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
               remember_discovered: true
             )

    assert Codex.context_limit("gpt-6-astra") == 310_000
    assert Router.context_limit("codex", "gpt-6-astra") == 310_000
  end

  test "resumed turn never leaks cumulative thread totals when baseline rollout is missing or post rollout is stale" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-resumed-fallbacks")

    codex_home =
      Path.join(System.tmp_dir!(), "codex-home-fb-#{System.unique_integer([:positive])}")

    rollout_dir = Path.join([codex_home, "sessions", "2026", "12", "11"])
    File.mkdir_p!(rollout_dir)
    on_exit(fn -> File.rm_rf(codex_home) end)

    session_id = "01a2680a-c358-7381-885b-testfallback1"
    rollout_path = Path.join(rollout_dir, "rollout-2026-12-11T21-00-00-#{session_id}.jsonl")

    prev_session = %{
      provider: "codex",
      model: "gpt-5.6-luna",
      session_id: session_id,
      version: Codex.session_version(),
      cwd: Codex.sandbox_dir()
    }

    # Case A: rollout missing before turn, present after turn with >260 KB of trailing
    # non-token lines (exercising multi-window tail scan past 256 KB) plus info: null.
    # Resumed turn must use last_token_usage (output: 42), NOT cumulative stream (22_272).
    case_a_runner = fn _inv, consume ->
      token_line =
        Jason.encode!(%{
          "type" => "event_msg",
          "payload" => %{
            "type" => "token_count",
            "info" => %{
              "last_token_usage" => %{
                "input_tokens" => 95_000,
                "cached_input_tokens" => 90_000,
                "output_tokens" => 42
              },
              "total_token_usage" => %{
                "input_tokens" => 5_000_000,
                "cached_input_tokens" => 4_900_000,
                "output_tokens" => 22_272
              }
            }
          }
        })

      trailing_padding =
        Jason.encode!(%{
          "type" => "response_item",
          "payload" => %{"blob" => String.duplicate("y", 270_000)}
        })

      null_info =
        Jason.encode!(%{
          "type" => "event_msg",
          "payload" => %{"type" => "token_count", "info" => nil}
        })

      File.write!(
        rollout_path,
        Enum.join([token_line, trailing_padding, null_info], "\n") <> "\n"
      )

      [
        %{"type" => "thread.started", "thread_id" => session_id},
        %{
          "type" => "item.completed",
          "item" => %{"id" => "m1", "type" => "agent_message", "text" => "ok"}
        },
        %{
          "type" => "turn.completed",
          "usage" => %{
            "input_tokens" => 5_000_000,
            "cached_input_tokens" => 4_900_000,
            "output_tokens" => 22_272
          }
        }
      ]
      |> Enum.each(&consume.(Jason.encode!(&1) <> "\n"))

      {:ok, 0}
    end

    assert {:ok, resp_a} =
             Codex.complete(
               [%{role: "user", text: "resume missing pre"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               codex_home: codex_home,
               provider_session: prev_session,
               run: case_a_runner
             )

    assert resp_a.input_tokens == 95_000
    assert resp_a.cached_input_tokens == 90_000
    assert resp_a.output_tokens == 42
    assert resp_a.billed_input_tokens == 95_000
    assert resp_a.billed_cached_input_tokens == 90_000

    # Case B: rollout present before turn, does NOT advance during turn, while stream
    # carries cumulative totals (22_332 vs baseline 22_272 -> delta 60).
    case_b_runner = fn _inv, consume ->
      [
        %{"type" => "thread.started", "thread_id" => session_id},
        %{
          "type" => "item.completed",
          "item" => %{"id" => "m2", "type" => "agent_message", "text" => "ok"}
        },
        %{
          "type" => "turn.completed",
          "usage" => %{
            "input_tokens" => 5_120_000,
            "cached_input_tokens" => 5_000_000,
            "output_tokens" => 22_332
          }
        }
      ]
      |> Enum.each(&consume.(Jason.encode!(&1) <> "\n"))

      {:ok, 0}
    end

    assert {:ok, resp_b} =
             Codex.complete(
               [%{role: "user", text: "resume stale post cumulative"}],
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               codex_home: codex_home,
               provider_session: prev_session,
               run: case_b_runner
             )

    refute Map.has_key?(resp_b, :input_tokens)
    assert resp_b.output_tokens == 60
  end

  test "mid-turn tool completion emits live rollout context metadata without output_tokens or billing" do
    {:ok, repl} = AgentRepl.start_link(agent_id: "codex-midturn-live")

    codex_home =
      Path.join(System.tmp_dir!(), "codex-home-live-#{System.unique_integer([:positive])}")

    rollout_dir = Path.join([codex_home, "sessions", "2026", "12", "11"])
    File.mkdir_p!(rollout_dir)
    on_exit(fn -> File.rm_rf(codex_home) end)

    session_id = "01a2680a-c358-7381-885b-testmidturn1"
    rollout_path = Path.join(rollout_dir, "rollout-2026-12-11T21-00-00-#{session_id}.jsonl")

    {:ok, events_agent} = Agent.start_link(fn -> [] end)
    on_exit(fn -> if Process.alive?(events_agent), do: Agent.stop(events_agent) end)

    runner = fn _inv, consume ->
      consume.(Jason.encode!(%{"type" => "thread.started", "thread_id" => session_id}) <> "\n")

      File.write!(
        rollout_path,
        Jason.encode!(%{
          "type" => "event_msg",
          "payload" => %{
            "type" => "token_count",
            "info" => %{
              "last_token_usage" => %{
                "input_tokens" => 42_000,
                "cached_input_tokens" => 40_000,
                "output_tokens" => 80
              },
              "total_token_usage" => %{
                "input_tokens" => 42_000,
                "cached_input_tokens" => 40_000,
                "output_tokens" => 80
              }
            }
          }
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{
            "id" => "t1",
            "type" => "mcp_tool_call",
            "server" => "brood",
            "tool" => "elixir_repl",
            "status" => "completed",
            "arguments" => %{"code" => "1 + 1", "description" => "First eval"},
            "result" => %{"content" => [%{"type" => "text", "text" => "2"}]}
          }
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{
            "id" => "t2",
            "type" => "mcp_tool_call",
            "server" => "brood",
            "tool" => "elixir_repl",
            "status" => "completed",
            "arguments" => %{"code" => "2 + 2", "description" => "Second eval"},
            "result" => %{"content" => [%{"type" => "text", "text" => "4"}]}
          }
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{"id" => "m1", "type" => "agent_message", "text" => "done"}
        }) <> "\n"
      )

      consume.(
        Jason.encode!(%{
          "type" => "turn.completed",
          "usage" => %{
            "input_tokens" => 90_000,
            "cached_input_tokens" => 85_000,
            "output_tokens" => 140
          }
        }) <> "\n"
      )

      {:ok, 0}
    end

    assert {:ok, resp} =
             Codex.complete(
               [%{role: "user", text: "run tools"}],
               repl,
               fn _ -> :ok end,
               fn ev -> Agent.update(events_agent, &(&1 ++ [ev])) end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               codex_home: codex_home,
               run: runner
             )

    recorded_events = Agent.get(events_agent, & &1)
    meta_idx = Enum.find_index(recorded_events, &(&1[:event] == "metadata.updated"))
    first_tool_idx = Enum.find_index(recorded_events, &(&1[:event] == "tool.completed"))
    assert is_integer(meta_idx) and is_integer(first_tool_idx) and meta_idx < first_tool_idx

    live_meta = Enum.filter(recorded_events, &(&1[:event] == "metadata.updated"))

    assert [
             %{
               event: "metadata.updated",
               account_usage?: false,
               metadata: %{input_tokens: 42_000, cached_input_tokens: 40_000} = meta
             }
           ] = live_meta

    refute Map.has_key?(meta, :output_tokens)
    assert resp.output_tokens == 140
  end

  test "strips inline base64 image blocks from MCP tool results (both JSON string and map forms)" do
    {:ok, repl} = AgentRepl.start_link(cwd: System.tmp_dir!())
    on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)
    {:ok, events_agent} = Agent.start_link(fn -> [] end)

    fake_base64 = String.duplicate("A", 120_000)

    json_string_result =
      Jason.encode!(%{
        "content" => [
          %{"type" => "text", "text" => "{:ok, %{bytes: 90000}}"},
          %{"type" => "image", "data" => fake_base64, "mimeType" => "image/png"}
        ]
      })

    runner = fn _invocation, on_data ->
      on_data.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{
            "id" => "img-json",
            "type" => "mcp_tool_call",
            "server" => "brood",
            "tool" => "elixir_repl",
            "arguments" => %{"code" => "Brood.see(\"a.png\")", "description" => "Inspecting a"},
            "status" => "completed",
            "result" => json_string_result
          }
        }) <>
          "\n" <>
          Jason.encode!(%{
            "type" => "item.completed",
            "item" => %{
              "id" => "img-map",
              "type" => "mcp_tool_call",
              "server" => "brood",
              "tool" => "elixir_repl",
              "arguments" => %{"code" => "Brood.see(\"b.png\")", "description" => "Inspecting b"},
              "status" => "completed",
              "result" => %{
                "content" => [
                  %{"type" => "image", "data" => fake_base64, "mimeType" => "image/png"}
                ]
              }
            }
          }) <>
          "\n" <>
          Jason.encode!(%{
            "type" => "item.completed",
            "item" => %{"type" => "agent_message", "text" => "Inspected both images."}
          }) <>
          "\n" <>
          Jason.encode!(%{"type" => "turn.completed"}) <> "\n"
      )

      {:ok, 0}
    end

    assert {:ok, resp} =
             Codex.complete(
               [%{role: "user", text: "inspect"}],
               repl,
               fn _ -> :ok end,
               fn ev -> Agent.update(events_agent, &(&1 ++ [ev])) end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               run: runner
             )

    assert resp.text == "Inspected both images."

    completed =
      events_agent
      |> Agent.get(& &1)
      |> Enum.filter(&(&1[:event] == "tool.completed"))

    assert [first, second] = completed
    assert first.output == "{:ok, %{bytes: 90000}}"
    refute String.contains?(first.output, fake_base64)
    assert second.output == "[image/png image]"
    refute String.contains?(second.output, fake_base64)
  end

  test "bounds rendered prompt written to task.txt under max_prompt_bytes while preserving latest user turn" do
    {:ok, repl} = AgentRepl.start_link(cwd: System.tmp_dir!())
    on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)
    {:ok, captured} = Agent.start_link(fn -> nil end)

    runner = fn inv, on_chunk ->
      Agent.update(captured, fn _ -> File.read!(inv.stdin) end)

      on_chunk.(
        Jason.encode!(%{
          "type" => "item.completed",
          "item" => %{"type" => "agent_message", "text" => "ok"}
        }) <>
          "\n" <>
          Jason.encode!(%{"type" => "turn.completed"}) <> "\n"
      )

      {:ok, 0}
    end

    messages = [
      %{role: "user", text: "earliest prompt " <> String.duplicate("a", 500)},
      %{
        role: "tool",
        call_id: "t1",
        code: "big_read()",
        output: String.duplicate("b", 40_000)
      },
      %{role: "assistant", text: "middle reply " <> String.duplicate("c", 500)},
      %{role: "user", text: "LATEST USER MANDATE: ship the fix"}
    ]

    assert {:ok, resp} =
             Codex.complete(
               messages,
               repl,
               fn _ -> :ok end,
               fn _ -> :ok end,
               fn -> [] end,
               codex_executable: "/fake/codex",
               brood_executable: "/fake/brood",
               max_prompt_bytes: 1_200,
               run: runner
             )

    assert resp.text == "ok"
    prompt = Agent.get(captured, & &1)
    assert is_binary(prompt)
    assert String.valid?(prompt)
    assert byte_size(prompt) <= 1_200
    assert String.contains?(prompt, "LATEST USER MANDATE: ship the fix")
    assert String.contains?(prompt, "earlier messages omitted to fit Codex input budget")
  end

  describe "MCP image sanitization in tool results" do
    defp run_mcp_results(results) do
      {:ok, repl} = AgentRepl.start_link(cwd: System.tmp_dir!())
      on_exit(fn -> if Process.alive?(repl), do: GenServer.stop(repl) end)
      {:ok, events_agent} = Agent.start_link(fn -> [] end)

      runner = fn _invocation, on_data ->
        lines =
          results
          |> Enum.with_index()
          |> Enum.map(fn {result, idx} ->
            Jason.encode!(%{
              "type" => "item.completed",
              "item" => %{
                "id" => "mcp-#{idx}",
                "type" => "mcp_tool_call",
                "server" => "brood",
                "tool" => "elixir_repl",
                "arguments" => %{"code" => "step(#{idx})", "description" => "Step"},
                "status" => "completed",
                "result" => result
              }
            })
          end)

        tail = [
          Jason.encode!(%{
            "type" => "item.completed",
            "item" => %{"type" => "agent_message", "text" => "done"}
          }),
          Jason.encode!(%{"type" => "turn.completed"})
        ]

        on_data.(Enum.join(lines ++ tail, "\n") <> "\n")
        {:ok, 0}
      end

      assert {:ok, _resp} =
               Codex.complete(
                 [%{role: "user", text: "go"}],
                 repl,
                 fn _ -> :ok end,
                 fn ev -> Agent.update(events_agent, &(&1 ++ [ev])) end,
                 fn -> [] end,
                 codex_executable: "/fake/codex",
                 brood_executable: "/fake/brood",
                 run: runner
               )

      events_agent
      |> Agent.get(& &1)
      |> Enum.filter(&(&1[:event] == "tool.completed"))
      |> Enum.map(& &1.output)
    end

    test "preserves non-image JSON with a content list verbatim" do
      plain = ~s({"content":[],"answer":42})

      chat =
        ~s({"role":"assistant","content":[{"type":"text","text":"hello"}],"model":"claude"})

      url_image = ~s({"id":1,"content":[{"type":"image","data":"https://example.com/hero.png"}]})

      assert run_mcp_results([plain, chat, url_image]) == [plain, chat, url_image]
    end

    test "strips leading-whitespace, nested, empty-text, and odd-mime image envelopes" do
      b64 = String.duplicate("QUJD", 30_000)
      image = %{"type" => "image", "data" => b64, "mimeType" => "image/png"}

      leading_ws =
        "\n  " <> Jason.encode!(%{"content" => [%{"type" => "text", "text" => "hi"}, image]})

      inner = Jason.encode!(%{"content" => [%{"type" => "text", "text" => "ok"}, image]})
      nested = Jason.encode!(%{"content" => [%{"type" => "text", "text" => inner}]})

      empty_text = Jason.encode!(%{"content" => [%{"type" => "text", "text" => ""}, image]})

      odd_mime =
        Jason.encode!(%{"content" => [%{"type" => "image", "data" => b64, "mimeType" => %{}}]})

      map_empty_text = %{"content" => [%{"type" => "text", "text" => ""}, image]}

      outputs = run_mcp_results([leading_ws, nested, empty_text, odd_mime, map_empty_text])

      assert outputs == ["hi", "ok", "[image/png image]", "[image image]", "[image/png image]"]
      refute Enum.any?(outputs, &String.contains?(&1, "QUJD"))
    end
  end

  describe "render_messages budget invariants" do
    @header_bytes byte_size(
                    "Continue this Brood Agent conversation. Follow the system prompt and answer the latest user message.\n\n"
                  )

    defp history do
      [
        %{role: "user", text: "earliest " <> String.duplicate("a", 400)},
        %{role: "tool", call_id: "t1", code: "read()", output: String.duplicate("b", 4_000)},
        %{role: "assistant", text: "middle " <> String.duplicate("c", 400)},
        %{role: "user", text: "ok"}
      ]
    end

    test "never exceeds any positive budget and always keeps the latest message when it fits" do
      for budget <- [
            1,
            2,
            7,
            9,
            50,
            80,
            81,
            100,
            111,
            120,
            150,
            180,
            198,
            199,
            260,
            400,
            1_200,
            4_000
          ] do
        prompt = Codex.render_messages(history(), max_prompt_bytes: budget)

        assert byte_size(prompt) <= budget, "budget #{budget}: #{byte_size(prompt)}"
        assert String.valid?(prompt)

        if budget >= byte_size("[user]\nok"),
          do:
            assert(
              String.ends_with?(prompt, "[user]\nok"),
              "budget #{budget}: #{inspect(prompt)}"
            )
      end
    end

    test "keeps header plus latest when the omitted banner cannot fit (120 / 180)" do
      for budget <- [120, 180] do
        prompt = Codex.render_messages(history(), max_prompt_bytes: budget)
        assert String.starts_with?(prompt, "Continue this Brood Agent conversation.")
        assert String.ends_with?(prompt, "[user]\nok")
        assert byte_size(prompt) <= budget
      end
    end

    test "a sole message is not dropped for the omitted-banner reserve" do
      text = String.duplicate("z", 90)
      budget = @header_bytes + byte_size("[user]\n" <> text)
      prompt = Codex.render_messages([%{role: "user", text: text}], max_prompt_bytes: budget)
      assert String.ends_with?(prompt, "[user]\n" <> text)
      refute String.contains?(prompt, "omitted")

      # An oversized sole message is truncated, never dropped, and never gets a banner.
      big = String.duplicate("y", 1_000)
      prompt = Codex.render_messages([%{role: "user", text: big}], max_prompt_bytes: 198)
      assert byte_size(prompt) <= 198
      assert String.contains?(prompt, "yyyy")
      refute String.contains?(prompt, "earlier messages omitted")
    end

    test "keeps valid UTF-8 under tiny budgets with multibyte latest content" do
      messages = [
        %{role: "assistant", text: String.duplicate("é", 300)},
        %{role: "user", text: String.duplicate("日本語", 200)}
      ]

      for budget <- 1..260//7 do
        prompt = Codex.render_messages(messages, max_prompt_bytes: budget)
        assert byte_size(prompt) <= budget
        assert String.valid?(prompt)
      end
    end

    test "prefers an untruncated latest message over the header when only it fits" do
      latest_text = String.duplicate("m", 150)

      messages = [
        %{role: "assistant", text: String.duplicate("old", 200)},
        %{role: "user", text: latest_text}
      ]

      latest = "[user]\n" <> latest_text
      assert Codex.render_messages(messages, max_prompt_bytes: byte_size(latest) + 5) == latest

      with_header =
        Codex.render_messages(messages, max_prompt_bytes: @header_bytes + byte_size(latest))

      assert String.starts_with?(with_header, "Continue this Brood Agent conversation.")
      assert String.ends_with?(with_header, latest)
    end

    test "clamps oversized max_prompt_bytes overrides below the Codex CLI input limit" do
      messages = [
        %{role: "assistant", text: String.duplicate("x", 700_000)},
        %{role: "user", text: String.duplicate("q", 700_000)}
      ]

      prompt = Codex.render_messages(messages, max_prompt_bytes: 1_100_000)
      assert String.length(prompt) < 1_048_576
      assert byte_size(prompt) <= byte_size(Codex.render_messages(messages, []))
      assert String.ends_with?(prompt, "qqqq")
    end
  end

  describe "persistent mode" do
    test "supports_persistent?/1 refreshes cleanly on catalog updates and rejects fallback" do
      Codex.clear_discovered_models()
      refute Codex.supports_persistent?("gpt-6.2-sol")

      with_persistent =
        Jason.encode!(%{
          "models" => [
            %{
              "slug" => "gpt-6.2-sol",
              "visibility" => "list",
              "display_name" => "GPT-6.2 Sol",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [
                %{"effort" => "low"},
                %{"effort" => "medium"},
                %{"effort" => "high"},
                %{"effort" => "persistent"}
              ]
            },
            %{
              "slug" => "gpt-6.2-luna",
              "visibility" => "list",
              "display_name" => "GPT-6.2 Luna",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [
                %{"effort" => "low"},
                %{"effort" => "medium"}
              ]
            }
          ]
        })

      assert {:ok, _} =
               Codex.list_models(
                 codex_executable: "/fake/codex",
                 models_runner: fn "/fake/codex" -> {:ok, with_persistent} end,
                 remember_discovered: true
               )

      assert Codex.supports_persistent?("gpt-6.2-sol")
      refute Codex.supports_persistent?("gpt-6.2-luna")

      # Refreshing without gpt-6.2-sol drops stale persistent eligibility
      without_sol =
        Jason.encode!(%{
          "models" => [
            %{
              "slug" => "gpt-6.2-luna",
              "visibility" => "list",
              "display_name" => "GPT-6.2 Luna",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [%{"effort" => "medium"}]
            }
          ]
        })

      assert {:ok, _} =
               Codex.list_models(
                 codex_executable: "/fake/codex",
                 models_runner: fn "/fake/codex" -> {:ok, without_sol} end,
                 remember_discovered: true
               )

      refute Codex.supports_persistent?("gpt-6.2-sol")
      assert Codex.supported_efforts("gpt-6.2-sol") == nil

      # Failed discovery never manufactures persistent support
      Codex.clear_discovered_models()

      assert {:ok, _} =
               Codex.list_models(
                 codex_executable: "/fake/codex",
                 models_runner: fn "/fake/codex" -> {:error, :timeout} end
               )

      refute Codex.supports_persistent?("gpt-5.6-luna")
      refute Codex.discovered_models_loaded?()
    end

    test "emits persistent effort on fresh and resumed invocations and rejects unsupported/unknown before run" do
      Codex.clear_discovered_models()
      parent = self()

      # Unknown catalog rejects before launching runner
      assert {:error, unknown_reason} =
               Codex.complete(
                 [%{role: "user", text: "hi"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: "/fake/codex",
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "persistent",
                 models_runner: fn "/fake/codex" -> {:error, :unavailable} end,
                 run: fn _inv, _consume ->
                   send(parent, :runner_called)
                   {:ok, 0}
                 end
               )

      assert unknown_reason =~ "catalog is unavailable"
      refute_received :runner_called

      catalog_json =
        Jason.encode!(%{
          "models" => [
            %{
              "slug" => "gpt-6.2-sol",
              "visibility" => "list",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [
                %{"effort" => "low"},
                %{"effort" => "medium"},
                %{"effort" => "persistent"}
              ]
            },
            %{
              "slug" => "gpt-6.2-luna",
              "visibility" => "list",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [%{"effort" => "low"}, %{"effort" => "medium"}]
            }
          ]
        })

      assert {:ok, _} =
               Codex.list_models(
                 codex_executable: "/fake/codex",
                 models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
                 remember_discovered: true
               )

      # Unsupported model rejects before launching runner
      assert {:error, unsupported_reason} =
               Codex.complete(
                 [%{role: "user", text: "hi"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: "/fake/codex",
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-luna",
                 effort: "persistent",
                 run: fn _inv, _consume ->
                   send(parent, :runner_called)
                   {:ok, 0}
                 end
               )

      assert unsupported_reason =~ "does not advertise persistent"
      refute_received :runner_called

      # Ordinary unknown effort never clamps to persistent
      assert {:ok, _} =
               Codex.complete(
                 [%{role: "user", text: "hi"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: "/fake/codex",
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "totally-unknown",
                 run: fn inv, consume ->
                   send(parent, {:ordinary_args, inv.args})

                   consume.(
                     Jason.encode!(%{"type" => "thread.started", "thread_id" => "t-ord"}) <> "\n"
                   )

                   consume.(
                     Jason.encode!(%{
                       "type" => "item.completed",
                       "item" => %{"type" => "agent_message", "text" => "ok"}
                     }) <> "\n"
                   )

                   {:ok, 0}
                 end
               )

      assert_received {:ordinary_args, ord_args}
      refute Enum.any?(ord_args, &(&1 == ~s(model_reasoning_effort="persistent")))
      assert Enum.any?(ord_args, &(&1 == ~s(model_reasoning_effort="medium")))

      # Fresh persistent invocation
      sandbox =
        Path.join(System.tmp_dir!(), "codex-persist-sb-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(sandbox) end)

      assert {:ok, _} =
               Codex.complete(
                 [%{role: "user", text: "hi"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: "/fake/codex",
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "persistent",
                 sandbox_dir: sandbox,
                 run: fn inv, consume ->
                   send(parent, {:fresh_args, inv.args})

                   consume.(
                     Jason.encode!(%{"type" => "thread.started", "thread_id" => "t-1"}) <> "\n"
                   )

                   consume.(
                     Jason.encode!(%{
                       "type" => "item.completed",
                       "item" => %{"type" => "agent_message", "text" => "done"}
                     }) <> "\n"
                   )

                   {:ok, 0}
                 end
               )

      assert_received {:fresh_args, fresh_args}
      assert ~s(model_reasoning_effort="persistent") in fresh_args

      # Resumed persistent invocation
      session = %{
        provider: "codex",
        model: "gpt-6.2-sol",
        session_id: "t-1",
        version: Codex.session_version(),
        cwd: sandbox
      }

      assert {:ok, _} =
               Codex.complete(
                 [%{role: "user", text: "continue"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: "/fake/codex",
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "persistent",
                 sandbox_dir: sandbox,
                 provider_session: session,
                 run: fn inv, consume ->
                   send(parent, {:resume_args, inv.args})

                   consume.(
                     Jason.encode!(%{
                       "type" => "item.completed",
                       "item" => %{"type" => "agent_message", "text" => "resumed"}
                     }) <> "\n"
                   )

                   {:ok, 0}
                 end
               )

      assert_received {:resume_args, resume_args}
      assert ["exec", "resume" | _] = resume_args
      assert ~s(model_reasoning_effort="persistent") in resume_args
    end

    test "fake CLI: trailing JSONL without newline, nonzero exit stderr, explicit idle_timeout, and cancellation kills subprocess" do
      Codex.clear_discovered_models()

      tmp =
        Path.join(System.tmp_dir!(), "codex-persist-cli-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf(tmp) end)

      catalog_json =
        Jason.encode!(%{
          "models" => [
            %{
              "slug" => "gpt-6.2-sol",
              "visibility" => "list",
              "context_window" => 272_000,
              "supported_reasoning_levels" => [
                %{"effort" => "medium"},
                %{"effort" => "persistent"}
              ]
            }
          ]
        })

      assert {:ok, _} =
               Codex.list_models(
                 codex_executable: "/fake/codex",
                 models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
                 remember_discovered: true
               )

      # 1. Trailing JSONL without newline
      tail_script = Path.join(tmp, "tail.sh")

      File.write!(
        tail_script,
        "#!/bin/sh\nprintf '%s' '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"tail-ok\"}}'\n"
      )

      File.chmod!(tail_script, 0o755)

      assert {:ok, %{text: "tail-ok"}} =
               Codex.complete(
                 [%{role: "user", text: "go"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: tail_script,
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "persistent",
                 sandbox_dir: Path.join(tmp, "sb")
               )

      # 2. Nonzero exit with stderr
      err_script = Path.join(tmp, "err.sh")
      File.write!(err_script, "#!/bin/sh\necho 'boom stderr' >&2\nexit 7\n")
      File.chmod!(err_script, 0o755)

      assert {:error, err_msg} =
               Codex.complete(
                 [%{role: "user", text: "go"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: err_script,
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "persistent",
                 sandbox_dir: Path.join(tmp, "sb")
               )

      assert err_msg =~ "boom stderr"

      # 3. Explicit idle_timeout override still fires for persistent turns
      sleep_script = Path.join(tmp, "sleep.sh")
      File.write!(sleep_script, "#!/bin/sh\nsleep 10\n")
      File.chmod!(sleep_script, 0o755)

      assert {:error, timeout_msg} =
               Codex.complete(
                 [%{role: "user", text: "go"}],
                 nil,
                 fn _ -> :ok end,
                 fn _ -> :ok end,
                 fn -> [] end,
                 codex_executable: sleep_script,
                 brood_executable: "/fake/brood",
                 model: "gpt-6.2-sol",
                 effort: "persistent",
                 idle_timeout: 150,
                 sandbox_dir: Path.join(tmp, "sb")
               )

      assert timeout_msg =~ "timed out"

      # 4. Cancellation (Task.shutdown :brutal_kill) terminates the CLI OS subprocess and its child
      pid_file = Path.join(tmp, "cli.pid")
      child_pid_file = Path.join(tmp, "child.pid")
      cancel_script = Path.join(tmp, "cancel.sh")

      File.write!(
        cancel_script,
        "#!/bin/sh\necho $$ > #{pid_file}\nsleep 30 &\necho $! > #{child_pid_file}\nwait\n"
      )

      File.chmod!(cancel_script, 0o755)

      task =
        Task.async(fn ->
          Codex.complete(
            [%{role: "user", text: "go"}],
            nil,
            fn _ -> :ok end,
            fn _ -> :ok end,
            fn -> [] end,
            codex_executable: cancel_script,
            brood_executable: "/fake/brood",
            model: "gpt-6.2-sol",
            effort: "persistent",
            sandbox_dir: Path.join(tmp, "sb")
          )
        end)

      cli_pid =
        Enum.reduce_while(1..50, nil, fn _, _ ->
          case File.read(pid_file) do
            {:ok, content} ->
              trimmed = String.trim(content)

              if trimmed != "",
                do: {:halt, trimmed},
                else:
                  (
                    Process.sleep(50)
                    {:cont, nil}
                  )

            _ ->
              Process.sleep(50)
              {:cont, nil}
          end
        end)

      assert is_binary(cli_pid)
      assert {_, 0} = System.cmd("kill", ["-0", cli_pid], stderr_to_stdout: true)

      Task.shutdown(task, :brutal_kill)

      dead? =
        Enum.reduce_while(1..40, false, fn _, _ ->
          case System.cmd("kill", ["-0", cli_pid], stderr_to_stdout: true) do
            {_, 0} ->
              Process.sleep(100)
              {:cont, false}

            _ ->
              {:halt, true}
          end
        end)

      child_pid =
        case File.read(child_pid_file) do
          {:ok, content} -> String.trim(content)
          _ -> nil
        end

      assert is_binary(child_pid) and child_pid != ""

      child_dead? =
        Enum.reduce_while(1..40, false, fn _, _ ->
          case System.cmd("kill", ["-0", child_pid], stderr_to_stdout: true) do
            {_, 0} ->
              Process.sleep(100)
              {:cont, false}

            _ ->
              {:halt, true}
          end
        end)

      assert dead?, "expected cancelled persistent CLI subprocess #{cli_pid} to be terminated"

      assert child_dead?,
             "expected cancelled persistent CLI child process #{child_pid} to be terminated"
    end
  end
end
