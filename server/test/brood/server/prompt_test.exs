defmodule Brood.Server.PromptTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Prompt
  alias Brood.Server.Prompt.Files

  setup do
    dir =
      Path.join(System.tmp_dir!(), "prompt_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # Isolate every compose from the developer's real ~/.brood and
  # ~/.claude so a machine-global file cannot leak into these cases.
  defp compose(dir, opts \\ []) do
    Prompt.compose(
      Keyword.merge(
        [
          project_root: dir,
          state_dir: Path.join(dir, ".no-brood-state"),
          home_dir: Path.join(dir, ".no-home"),
          skills: [],
          templates: [],
          agents: [],
          mcp: []
        ],
        opts
      )
    )
  end

  test "composes Sol workflow guidance only for the Sol model", %{dir: dir} do
    guidance = Files.read("sol.md")

    assert compose(dir, model: "gpt-5.6-sol") =~ guidance
    refute compose(dir, model: "gpt-5.6-luna") =~ guidance
    refute compose(dir) =~ guidance
  end

  test "includes AGENTS.md project instructions", %{dir: dir} do
    File.write!(Path.join(dir, "AGENTS.md"), "Use tabs.")

    prompt = compose(dir)
    assert prompt =~ "## Project instructions (AGENTS.md)\nUse tabs."
  end

  test "falls back to CLAUDE.md when AGENTS.md is absent", %{dir: dir} do
    File.write!(Path.join(dir, "CLAUDE.md"), "Claude rules.")

    prompt = compose(dir)
    assert prompt =~ "## Project instructions (CLAUDE.md)\nClaude rules."
  end

  test "prefers AGENTS.md over CLAUDE.md when both exist", %{dir: dir} do
    File.write!(Path.join(dir, "AGENTS.md"), "Agents win.")
    File.write!(Path.join(dir, "CLAUDE.md"), "Claude rules.")

    prompt = compose(dir)
    assert prompt =~ "## Project instructions (AGENTS.md)\nAgents win."
    refute prompt =~ "## Project instructions (CLAUDE.md)"
    refute prompt =~ "Claude rules."
  end

  test "falls back to CLAUDE.md when AGENTS.md is empty", %{dir: dir} do
    File.write!(Path.join(dir, "AGENTS.md"), "  \n")
    File.write!(Path.join(dir, "CLAUDE.md"), "Claude rules.")

    prompt = compose(dir)
    assert prompt =~ "## Project instructions (CLAUDE.md)\nClaude rules."
  end

  test "omits the section when neither file exists", %{dir: dir} do
    refute compose(dir) =~ "## Project instructions"
    refute compose(dir) =~ "## Global instructions"
  end

  test "includes Brood-native global AGENTS.md", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.write!(Path.join(state, "AGENTS.md"), "Always use spaces.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.brood/AGENTS.md)\nAlways use spaces."
    refute prompt =~ "## Project instructions"
  end

  test "prefers Brood-native AGENTS.md over CLAUDE.md", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.write!(Path.join(state, "AGENTS.md"), "Brood agents.")
    File.write!(Path.join(state, "CLAUDE.md"), "Brood claude.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.brood/AGENTS.md)\nBrood agents."
    refute prompt =~ "Brood claude."
  end

  test "falls back to ~/.codex/AGENTS.md when Brood-native is absent", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.mkdir_p!(Path.join(home, ".codex"))
    File.write!(Path.join([home, ".codex", "AGENTS.md"]), "Codex global.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.codex/AGENTS.md)\nCodex global."
  end

  test "falls back to ~/.config/opencode/AGENTS.md after Codex", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.mkdir_p!(Path.join([home, ".config", "opencode"]))
    File.write!(Path.join([home, ".config", "opencode", "AGENTS.md"]), "OpenCode global.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.config/opencode/AGENTS.md)\nOpenCode global."
  end

  test "falls back to ~/.claude/CLAUDE.md last", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.mkdir_p!(Path.join(home, ".claude"))
    File.write!(Path.join([home, ".claude", "CLAUDE.md"]), "Claude global.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.claude/CLAUDE.md)\nClaude global."
  end

  test "prefers Codex over OpenCode and Claude when Brood-native is absent", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.mkdir_p!(Path.join(home, ".codex"))
    File.mkdir_p!(Path.join([home, ".config", "opencode"]))
    File.mkdir_p!(Path.join(home, ".claude"))
    File.write!(Path.join([home, ".codex", "AGENTS.md"]), "Codex global.")
    File.write!(Path.join([home, ".config", "opencode", "AGENTS.md"]), "OpenCode global.")
    File.write!(Path.join([home, ".claude", "CLAUDE.md"]), "Claude global.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.codex/AGENTS.md)\nCodex global."
    refute prompt =~ "OpenCode global."
    refute prompt =~ "Claude global."
  end

  test "empty Brood-native file falls through to the next harness file", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.write!(Path.join(state, "AGENTS.md"), "  \n")
    File.mkdir_p!(Path.join(home, ".codex"))
    File.write!(Path.join([home, ".codex", "AGENTS.md"]), "Codex fallback.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.codex/AGENTS.md)\nCodex fallback."
    refute prompt =~ "~/.brood/"
  end

  test "layers Brood-native global instructions after the first non-empty external harness file",
       %{
         dir: dir
       } do
    {home, state} = isolate_user!(dir)
    File.write!(Path.join(state, "AGENTS.md"), "Brood layer.")
    File.mkdir_p!(Path.join(home, ".codex"))
    File.write!(Path.join([home, ".codex", "AGENTS.md"]), "Codex base.")
    File.mkdir_p!(Path.join(home, ".claude"))
    File.write!(Path.join([home, ".claude", "CLAUDE.md"]), "Claude skipped.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.codex/AGENTS.md)\nCodex base."
    assert prompt =~ "## Global instructions (~/.brood/AGENTS.md)\nBrood layer."
    refute prompt =~ "Claude skipped."

    codex_at = :binary.match(prompt, "Codex base.") |> elem(0)
    brood_at = :binary.match(prompt, "Brood layer.") |> elem(0)
    assert codex_at < brood_at
  end

  test "layers global instructions before project instructions", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.write!(Path.join(state, "AGENTS.md"), "User default.")
    File.write!(Path.join(dir, "AGENTS.md"), "Project override.")

    prompt = compose(dir, state_dir: state, home_dir: home)
    global_at = :binary.match(prompt, "User default.") |> elem(0)
    project_at = :binary.match(prompt, "Project override.") |> elem(0)

    assert prompt =~ "## Global instructions (~/.brood/AGENTS.md)\nUser default."
    assert prompt =~ "## Project instructions (AGENTS.md)\nProject override."
    assert global_at < project_at
  end

  test "truncates oversized global instructions", %{dir: dir} do
    {home, state} = isolate_user!(dir)
    File.write!(Path.join(state, "AGENTS.md"), String.duplicate("x", 16_400))

    prompt = compose(dir, state_dir: state, home_dir: home)
    assert prompt =~ "## Global instructions (~/.brood/AGENTS.md)\n"
    assert prompt =~ "[Global instructions truncated at 16384 chars]"
    refute prompt =~ String.duplicate("x", 16_400)
  end

  defp isolate_user!(dir) do
    home = Path.join(dir, "home")
    state = Path.join(home, ".brood")
    File.mkdir_p!(state)
    {home, state}
  end

  test "delivers the claimed agent name through runtime context without changing the system prompt",
       %{dir: dir} do
    named = Prompt.runtime_context(project_root: dir, agent_name: "backend-api", agents: [])
    unnamed = Prompt.runtime_context(project_root: dir, agent_name: "", agents: [])

    assert named =~ "Agent name: backend-api"
    refute named == unnamed
    refute unnamed =~ "backend-api"

    assert Prompt.compose(project_root: dir, agent_name: "backend-api") ==
             Prompt.compose(project_root: dir, agent_name: "")
  end

  test "treats whitespace-only and nil runtime names as unclaimed", %{dir: dir} do
    blank = Prompt.runtime_context(project_root: dir, agent_name: "   ", agents: [])
    nil_name = Prompt.runtime_context(project_root: dir, agent_name: nil, agents: [])
    absent = Prompt.runtime_context(project_root: dir, agents: [])

    assert blank == absent
    assert nil_name == absent
  end

  test "only telegram changes the channel overlay", %{dir: dir} do
    none = Prompt.compose(project_root: dir)
    other = Prompt.compose(project_root: dir, channel: "discord")
    telegram = Prompt.compose(project_root: dir, channel: "telegram")

    # Both channel-owned prompts omit the swarm section, so they differ from nil-channel.
    refute other == none
    refute telegram == none
    # Telegram additionally includes the telegram overlay, so it differs from other channels.
    refute telegram == other
  end

  test "role and board payloads do not alter the composed prompt", %{dir: dir} do
    base = Prompt.compose(project_root: dir)

    assert Prompt.compose(project_root: dir, role: "subagent") == base
    assert Prompt.compose(project_root: dir, board: [%{id: "sentinel", status: "active"}]) == base
  end

  test "composed examples parse and reference public Brood functions", %{dir: dir} do
    prompt = Prompt.compose(project_root: dir)
    exports = Brood.module_info(:exports) |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    blocks =
      Regex.scan(~r/```elixir\n(.*?)```/s, prompt, capture: :all_but_first)
      |> Enum.map(&hd/1)

    refute blocks == []

    for block <- blocks do
      assert {:ok, _} = Code.string_to_quoted(block)
    end

    referenced =
      Regex.scan(~r/Brood\.([a-z_]+[a-z_0-9?!]*)/, prompt, capture: :all_but_first)
      |> Enum.map(&String.to_atom(hd(&1)))
      |> Enum.uniq()

    assert Enum.reject(referenced, &MapSet.member?(exports, &1)) == []
  end

  test "unknown prompt markdown raises" do
    assert_raise ArgumentError, ~r/unknown prompt file/, fn ->
      Brood.Server.Prompt.Files.read("does-not-exist.md")
    end
  end

  test "reads AGENTS.md through a symlink", %{dir: dir} do
    File.write!(Path.join(dir, "CLAUDE.md"), "Linked rules.")
    :ok = :file.make_symlink(~c"CLAUDE.md", String.to_charlist(Path.join(dir, "AGENTS.md")))

    prompt = compose(dir)
    assert prompt =~ "## Project instructions (AGENTS.md)\nLinked rules."
  end

  describe "current todo" do
    test "surfaces the agent's live todo plan with done marks and priorities", %{dir: dir} do
      prompt =
        Prompt.runtime_context(
          project_root: dir,
          todos: [
            %{task: "wire supervisor", done: false, priority: "P0"},
            %{task: "add tests", done: true, priority: nil},
            %{task: "ship release", done: false, priority: nil}
          ]
        )

      assert prompt =~ "## Current todo"
      assert prompt =~ "- [ ] P0: wire supervisor"
      assert prompt =~ "- [x] add tests"
      assert prompt =~ "- [ ] ship release"
    end

    test "an empty todo list contributes no section", %{dir: dir} do
      refute Prompt.runtime_context(project_root: dir, agents: []) =~ "## Current todo"
      refute Prompt.runtime_context(project_root: dir, todos: [], agents: []) =~ "## Current todo"
    end

    test "todo changes leave the system prompt byte-identical and travel in runtime context", %{
      dir: dir
    } do
      opts = [project_root: dir, todos: [%{task: "fix the thing", done: false, priority: nil}]]

      assert Prompt.compose(opts) == Prompt.compose(project_root: dir, todos: [])
      assert Prompt.runtime_context(opts) =~ "## Current todo"
      assert Prompt.runtime_context(opts) =~ "fix the thing"
    end

    test "a nil priority renders no prefix", %{dir: dir} do
      prompt =
        Prompt.runtime_context(
          project_root: dir,
          todos: [%{task: "plain task", done: false, priority: nil}]
        )

      assert prompt =~ "- [ ] plain task"
      refute prompt =~ ~r/- \[ \] P\d: plain task/
    end
  end

  test "MCP registry sits with the how-to in the cacheable prefix",
       %{dir: dir} do
    prompt =
      Prompt.compose(
        project_root: dir,
        mcp: [%{id: "exa", status: "ready", tools: ["web_search_exa"]}]
      )

    refute prompt =~ "## Open board"
    assert prompt =~ "## MCP servers"
    assert prompt =~ "exa (ready): web_search_exa"
    assert prompt =~ "## Todo"
    refute prompt =~ "## Current todo"
  end

  test "compose loads the live skill index when skills are omitted", %{dir: dir} do
    agent_id = "prompt-skill-#{System.unique_integer([:positive])}"
    :ok = Brood.Server.AgentMetadata.create(agent_id)
    :ok = Brood.Server.AgentMetadata.update(agent_id, %{project_root: dir})

    on_exit(fn ->
      File.rm_rf(Brood.Server.AgentMetadata.path(agent_id) |> Path.dirname())
    end)

    skill_dir = Path.join([dir, ".agents", "skills", "repo-deploy"])
    File.mkdir_p!(skill_dir)
    File.write!(Path.join(skill_dir, "SKILL.md"), "description: Deploy this repo\n\nsteps\n")

    prompt = Prompt.compose(project_root: dir, agent_id: agent_id, mcp: [])
    assert prompt =~ "## Skills registry"
    assert prompt =~ "repo-deploy: Deploy this repo · project"
  end

  test "delivers live context pressure without changing the system prompt", %{dir: dir} do
    low = [context: %{used: 30_000, limit: 200_000, used_pct: 15.0, compact_imminent: false}]
    high = [context: %{used: 180_000, limit: 200_000, used_pct: 90.0, compact_imminent: true}]

    assert Prompt.compose([project_root: dir] ++ low) ==
             Prompt.compose([project_root: dir] ++ high)

    assert Prompt.runtime_context(low) =~ "Context: 30000 / 200000 tokens (15.0% used)"
    assert Prompt.runtime_context(high) =~ "compaction imminent"
  end

  test "the skills registry labels in-repo skills as project" do
    prompt =
      Prompt.compose(
        skills: [
          %{name: "repo-deploy", description: "Ship this app", scope: "project"},
          %{name: "harness-one", description: "Shared procedure", scope: "global"}
        ]
      )

    assert prompt =~ "repo-deploy: Ship this app · project"
    assert prompt =~ "harness-one: Shared procedure"
    refute prompt =~ "harness-one: Shared procedure · project"
  end

  test "the skills registry displays relative project paths and home-shortened global paths", %{
    dir: dir
  } do
    {home, state} = isolate_user!(dir)
    project_skill = Path.join([dir, ".agents", "skills", "repo-deploy", "SKILL.md"])
    global_skill = Path.join([state, "skills", "shared-ops", "SKILL.md"])

    prompt =
      Prompt.compose(
        project_root: dir,
        home_dir: home,
        skills: [
          %{
            name: "repo-deploy",
            description: "Ship this app",
            scope: "project",
            path: project_skill
          },
          %{
            name: "shared-ops",
            description: "Shared runbook",
            scope: "global",
            path: global_skill
          }
        ]
      )

    assert prompt =~
             "- repo-deploy: Ship this app · project (.agents/skills/repo-deploy/SKILL.md)"

    assert prompt =~
             "- shared-ops: Shared runbook (~/.brood/skills/shared-ops/SKILL.md)"
  end

  test "the template registry is injected from the live index into the cacheable prefix" do
    prompt =
      Prompt.compose(
        templates: [
          %{id: "zebra", description: "Last alphabetically"},
          %{id: "researcher", description: "Reads code and docs"}
        ],
        agents: []
      )

    assert prompt =~ "## Template registry"
    assert prompt =~ "researcher: Reads code and docs"
    assert prompt =~ "zebra: Last alphabetically"

    researcher_at = :binary.match(prompt, "researcher:") |> elem(0)
    zebra_at = :binary.match(prompt, "zebra:") |> elem(0)
    assert researcher_at < zebra_at
  end

  test "template registry displays pinned provider, model, and effort routing when present" do
    prompt =
      Prompt.compose(
        templates: [
          %{id: "plain", description: "No pinned model"},
          %{
            id: "researcher",
            description: "Reads code",
            provider: "antigravity",
            model: "gemini-4-hydrogen"
          },
          %{
            id: "adversarial-reviewer",
            description: "Finds bugs",
            provider: "claude_code",
            model: "claude-opus-5-5",
            effort: "high"
          },
          %{id: "deep", description: "High effort only", effort: "high"}
        ],
        agents: []
      )

    assert prompt =~ "- plain: No pinned model"
    assert prompt =~ "- researcher [antigravity/gemini-4-hydrogen]: Reads code"
    assert prompt =~ "- adversarial-reviewer [claude_code/claude-opus-5-5 · high]: Finds bugs"
    assert prompt =~ "- deep [effort: high]: High effort only"
  end

  test "template registry tags orchestrator templates alongside any pinned routing" do
    prompt =
      Prompt.compose(
        templates: [
          %{id: "orchestrator", description: "Routes user work", orchestrator: true},
          %{
            id: "lead",
            description: "Pinned lead",
            orchestrator: true,
            provider: "antigravity",
            model: "gemini-4-neon",
            effort: "high"
          },
          %{id: "worker", description: "Explicit non-orchestrator", orchestrator: false}
        ],
        agents: []
      )

    assert prompt =~ "- orchestrator [orchestrator]: Routes user work"
    assert prompt =~ "- lead [orchestrator · antigravity/gemini-4-neon · high]: Pinned lead"
    assert prompt =~ "- worker: Explicit non-orchestrator"
  end

  test "template registry collapses newlines so descriptions cannot inject extra lines" do
    prompt =
      Prompt.compose(
        templates: [
          %{
            id: "reviewer",
            description: "First line\n- injected: fake entry\r\nSecond line"
          }
        ],
        agents: []
      )

    assert prompt =~ "- reviewer: First line - injected: fake entry Second line"
    refute prompt =~ "\n- injected: fake entry"
  end

  test "compose loads the live template index when templates are omitted", %{dir: dir} do
    :ok = Brood.Server.Template.ensure_builtins()
    prompt = Prompt.compose(project_root: dir, skills: [], mcp: [], agents: [])

    assert prompt =~ "## Template registry"
    assert prompt =~ "researcher:"
    assert prompt =~ "implementer:"
  end

  test "the named roster is alphabetized and keeps only live, pinned, or self" do
    prompt =
      Prompt.runtime_context(
        templates: [],
        agent_id: "self-1",
        agents: [
          %{id: "z9", name: "zeta-lane", description: "Last", status: "idle"},
          %{id: "a1", name: "", description: "should vanish", status: "idle"},
          %{id: "self-1", name: "alpha-lane", description: "First", status: "running"},
          %{id: "m2", name: "mid-lane", description: "stale", status: "inactive"},
          %{id: "p3", name: "pinned-lane", description: "Kept", status: "inactive", pinned: true}
        ]
      )

    assert prompt =~ "## Named roster"
    assert prompt =~ "alpha-lane (running · you): self-1 — First"
    assert prompt =~ "pinned-lane (inactive): p3 — Kept"
    assert prompt =~ "zeta-lane (idle): z9 — Last"
    refute prompt =~ "mid-lane"
    refute prompt =~ "stale"
    refute prompt =~ "should vanish"
    refute prompt =~ "a1"

    alpha_at = :binary.match(prompt, "alpha-lane") |> elem(0)
    pinned_at = :binary.match(prompt, "pinned-lane") |> elem(0)
    zeta_at = :binary.match(prompt, "zeta-lane") |> elem(0)
    assert alpha_at < pinned_at
    assert pinned_at < zeta_at
  end

  test "an empty named roster contributes no section" do
    prompt = Prompt.runtime_context(templates: [], agents: [])
    refute prompt =~ "## Named roster"
  end

  test "all per-turn state leaves the provider system prompt byte-identical", %{dir: dir} do
    stable = [project_root: dir, model: "gpt-5.6-luna", skills: [], templates: [], mcp: []]

    first =
      stable ++
        [
          provider: "codex",
          agent_name: "alpha",
          todos: [],
          agents: [],
          context: %{used: 10, limit: 100, used_pct: 10.0, compact_imminent: false}
        ]

    second =
      stable ++
        [
          provider: "codex",
          agent_name: "beta",
          todos: [%{task: "inspect cache", done: false, priority: nil}],
          agents: [%{id: "peer", name: "cache-peer", status: "running"}],
          context: %{used: 90, limit: 100, used_pct: 90.0, compact_imminent: true}
        ]

    assert Prompt.compose(first) == Prompt.compose(second)
    refute Prompt.runtime_context(first) == Prompt.runtime_context(second)
  end

  test "orchestrator mode injects guidance into runtime_context without changing compose/1", %{
    dir: dir
  } do
    stable = [project_root: dir, model: "gpt-5.6-luna", skills: [], templates: [], mcp: []]
    guidance = String.trim(Files.read("orchestrator.md"))

    normal_system = Prompt.compose(stable ++ [orchestrator: false])
    orch_system = Prompt.compose(stable ++ [orchestrator: true])
    assert normal_system == orch_system

    normal_runtime = Prompt.runtime_context(agents: [], todos: [], orchestrator: false)
    orch_runtime = Prompt.runtime_context(agents: [], todos: [], orchestrator: true)

    refute normal_runtime =~ "Mode: orchestrator"
    refute normal_runtime =~ guidance
    assert orch_runtime =~ "Mode: orchestrator"
    assert orch_runtime =~ guidance
  end

  test "runtime state is delivered immediately before the current user turn" do
    messages = [
      %{role: "user", text: "earlier"},
      %{role: "assistant", text: "answer"},
      %{role: "user", text: "current"}
    ]

    delivered = Prompt.inject_runtime_context(messages, agents: [], todos: [])

    assert Enum.at(delivered, -2).role == "user"
    assert Enum.at(delivered, -2).text =~ "<runtime_context>"
    assert List.last(delivered) == %{role: "user", text: "current"}
    assert Enum.take(delivered, 2) == Enum.take(messages, 2)
  end
end
