defmodule Brood.Server.SkillTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Skill

  @tag :tmp_dir
  test "index lists skills with descriptions from the registry root", %{tmp_dir: tmp} do
    deploy = Path.join(tmp, "deploy")
    File.mkdir_p!(deploy)
    File.write!(Path.join(deploy, "SKILL.md"), "description: Ship a release safely\n\nSteps…")

    File.mkdir_p!(Path.join(tmp, "not-a-skill"))

    assert [%{name: "deploy", description: "Ship a release safely", path: path, loads: 0}] =
             Skill.index(tmp)

    assert String.ends_with?(path, "deploy/SKILL.md")
  end

  @tag :tmp_dir
  test "harness loads durably count total and per-agent usage", %{tmp_dir: tmp} do
    assert {:ok, _} = Skill.write("deploy", "description: Ship safely\n\nsteps\n", tmp)
    assert {:ok, contents} = Skill.load("deploy", "agent-a", tmp)
    assert contents =~ "Ship safely"
    assert {:ok, _} = Skill.load("deploy", "agent-a", tmp)
    assert {:ok, _} = Skill.load("deploy", "agent-b", tmp)

    assert %{loads: 3, by_agent: %{"agent-a" => 2, "agent-b" => 1}, last_loaded_at: at} =
             Skill.usage("deploy", tmp)

    assert is_binary(at)
    assert [%{loads: 3, last_loaded_at: ^at}] = Skill.index(tmp)
  end

  @tag :tmp_dir
  test "description falls back to the first prose line and is truncated", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "wordy")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), "# Wordy\n\n" <> String.duplicate("long ", 60))

    assert [%{description: description}] = Skill.index(tmp)
    assert String.length(description) == 121
    assert String.ends_with?(description, "…")
  end

  test "index of a missing root is empty" do
    assert Skill.index("/nonexistent/skills-root") == []
  end

  test "valid_name?/1 accepts slugs and rejects traversal" do
    assert Skill.valid_name?("run-tests")
    assert Skill.valid_name?("a")
    assert Skill.valid_name?("foo_bar-2")
    refute Skill.valid_name?("")
    refute Skill.valid_name?("Has Caps")
    refute Skill.valid_name?("../etc")
    refute Skill.valid_name?("foo/bar")
    refute Skill.valid_name?("-leading")
    refute Skill.valid_name?(String.duplicate("a", 65))
  end

  test "normalize_name/1 slugs rough titles" do
    assert Skill.normalize_name("Run Tests!") == "run-tests"
    assert Skill.normalize_name("  Foo   Bar  ") == "foo-bar"
  end

  @tag :tmp_dir
  test "write creates a skill and backs up on overwrite", %{tmp_dir: tmp} do
    body = "description: First\n\nbody one\n"
    assert {:ok, meta} = Skill.write("alpha", body, tmp)
    assert meta.name == "alpha"
    assert File.read!(meta.path) == body
    assert meta.description == "First"

    assert {:ok, _} = Skill.write("alpha", "description: Second\n\nbody two\n", tmp)
    assert File.read!(meta.path) == "description: Second\n\nbody two\n"
    assert File.read!(meta.path <> ".bak") == body
  end

  @tag :tmp_dir
  test "write rejects empty, oversized, and bad names", %{tmp_dir: tmp} do
    assert {:error, :empty} = Skill.write("x", "   \n", tmp)
    assert {:error, :invalid_name} = Skill.write("../x", "description: no\n", tmp)
    assert {:error, :invalid_name} = Skill.write("Bad Name", "description: no\n", tmp)

    huge = "description: huge\n\n" <> String.duplicate("x", Skill.max_bytes())
    assert {:error, :too_long} = Skill.write("huge", huge, tmp)
  end

  @tag :tmp_dir
  test "read and stub round-trip", %{tmp_dir: tmp} do
    assert {:ok, _} = Skill.write("keep", "description: Keep me\n\nsteps\n", tmp)
    assert {:ok, _} = Skill.stub("old-thing", "keep", tmp)
    assert {:ok, contents} = Skill.read("old-thing", tmp)
    assert contents =~ "Merged into keep"
    assert {:error, :invalid_name} = Skill.read("../x", tmp)
  end

  describe "built-in skill seeding" do
    @tag :tmp_dir
    test "seeds every shipped skill into an empty registry", %{tmp_dir: tmp} do
      builtins = Skill.builtins()
      assert map_size(builtins) >= 1
      assert :ok = Skill.ensure_builtins(tmp)

      for {name, shipped_contents} <- builtins do
        assert {:ok, ^shipped_contents} = Skill.read(name, tmp)
      end

      assert Skill.index(tmp) |> Enum.map(& &1.name) |> Enum.sort() ==
               builtins |> Map.keys() |> Enum.sort()
    end

    @tag :tmp_dir
    test "never overwrites an existing user-modified copy", %{tmp_dir: tmp} do
      custom = "description: My edited guide\n\nlocal notes\n"
      assert {:ok, _} = Skill.write("brood-setup-guide", custom, tmp)

      assert :ok = Skill.ensure_builtins(tmp)
      assert :ok = Skill.ensure_builtins(tmp)

      assert {:ok, ^custom} = Skill.read("brood-setup-guide", tmp)
      # no backup churn either: seeding skipped the write entirely
      refute File.exists?(Skill.path("brood-setup-guide", tmp) <> ".bak")
    end

    @tag :tmp_dir
    test "seeding an unwritable root reports but does not raise", %{tmp_dir: tmp} do
      File.chmod!(tmp, 0o500)
      on_exit(fn -> File.chmod!(tmp, 0o700) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Skill.ensure_builtins(tmp)
        end)

      assert log =~ "could not seed built-in skill"
    end

    test "every built-in skill has a valid name and passes content validation" do
      for {name, contents} <- Skill.builtins() do
        assert Skill.valid_name?(name), "invalid built-in name: #{name}"
        assert :ok = Skill.validate_contents(contents)
        assert String.starts_with?(contents, "description: ")
      end
    end

    @tag :tmp_dir
    test "setup guide description survives seeding into the prompt registry", %{tmp_dir: tmp} do
      assert :ok = Skill.ensure_builtins(tmp)
      assert {:ok, contents} = Skill.read("brood-setup-guide", tmp)

      [entry] = Enum.filter(Skill.index(tmp), &(&1.name == "brood-setup-guide"))

      described =
        contents
        |> String.split("\n")
        |> Enum.find_value(fn
          "description:" <> rest -> String.trim(rest)
          _ -> nil
        end)

      # The skills digest shows the description line. If it exceeds the
      # registry budget, the trigger is truncated and setup asks miss.
      refute String.ends_with?(entry.description, "…")
      assert entry.description == described

      prompt =
        Brood.Server.Prompt.compose(
          project_root: tmp,
          state_dir: Path.join(tmp, ".no-brood-state"),
          home_dir: Path.join(tmp, ".no-home"),
          skills: [entry],
          templates: [],
          agents: [],
          mcp: []
        )

      assert prompt =~ "brood-setup-guide: #{described}"
    end
  end

  test "merge_indexes lists project skills first and hides harness duplicates" do
    project = [%{name: "deploy", scope: "project"}, %{name: "only-here", scope: "project"}]
    global = [%{name: "deploy", scope: "global"}, %{name: "harness", scope: "global"}]

    assert [
             %{name: "deploy", scope: "project"},
             %{name: "only-here", scope: "project"},
             %{name: "harness", scope: "global"}
           ] = Skill.merge_indexes(project, global)
  end

  test "project_dir is the project's .agents/skills folder" do
    root = Path.join(System.tmp_dir!(), "skill-proj-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    :ok = Brood.Server.AgentMetadata.create("skill-proj-agent")
    :ok = Brood.Server.AgentMetadata.update("skill-proj-agent", %{project_root: root})

    on_exit(fn ->
      File.rm_rf(root)
      File.rm_rf(Brood.Server.AgentMetadata.path("skill-proj-agent") |> Path.dirname())
    end)

    assert Skill.project_dir("skill-proj-agent") == Path.join(root, ".agents/skills")
  end

  @tag :tmp_dir
  test "load_for reads the in-repo skill and does not write usage.json there", %{tmp_dir: tmp} do
    :ok = Brood.Server.AgentMetadata.create("skill-load-agent")
    :ok = Brood.Server.AgentMetadata.update("skill-load-agent", %{project_root: tmp})

    on_exit(fn ->
      File.rm_rf(Brood.Server.AgentMetadata.path("skill-load-agent") |> Path.dirname())
    end)

    dir = Path.join([tmp, ".agents", "skills", "repo-deploy"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), "description: Deploy this repo\n\nsteps\n")

    assert {:ok, contents} = Skill.load_for("repo-deploy", "skill-load-agent")
    assert contents =~ "Deploy this repo"
    refute File.exists?(Path.join(dir, "usage.json"))

    assert [%{name: "repo-deploy", scope: "project"} | _] =
             Enum.filter(Skill.index_for("skill-load-agent"), &(&1.name == "repo-deploy"))

    assert {:ok,
            %{
              name: "repo-deploy",
              scope: :project,
              path: skill_path,
              dir: skill_dir,
              contents: loaded_contents
            }} = Skill.load_with_meta_for("repo-deploy", "skill-load-agent")

    assert skill_path == Path.join(dir, "SKILL.md")
    assert skill_dir == dir
    assert loaded_contents =~ "Deploy this repo"

    prev_agent = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, "skill-load-agent")

    try do
      rendered = Brood.skill("repo-deploy")
      assert rendered =~ "Skill: repo-deploy (project)\n"
      assert rendered =~ "Path: #{skill_path}\n"
      assert rendered =~ "Directory: #{dir}\n\n"
      assert String.ends_with?(rendered, loaded_contents)
    after
      if prev_agent,
        do: Process.put(:brood_agent_id, prev_agent),
        else: Process.delete(:brood_agent_id)
    end
  end
end
