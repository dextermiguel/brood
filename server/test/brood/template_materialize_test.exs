defmodule Brood.Server.TemplateMaterializeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, DangerClassifier, Paths, Template}

  setup do
    previous = Application.get_env(:brood_server, :default_inference)

    Application.put_env(:brood_server, :default_inference, fn _messages, _settings ->
      {:ok, %{text: "done"}}
    end)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:brood_server, :default_inference),
        else: Application.put_env(:brood_server, :default_inference, previous)
    end)

    :ok
  end

  defp defaults_file do
    case File.read(Path.join(Paths.state_dir(), "defaults.json")) do
      {:ok, contents} -> contents
      _ -> :missing
    end
  end

  defp write_template(metadata) do
    id = "pinned-tmpl-#{System.unique_integer([:positive])}"
    dir = Path.join(Template.root(), id)
    :ok = File.mkdir_p(dir)
    :ok = File.write(Path.join(dir, "metadata.json"), Jason.encode!(metadata) <> "\n")
    :ok = File.write(Path.join(dir, "TEMPLATE.md"), "Template prompt.\n")
    on_exit(fn -> File.rm_rf!(dir) end)
    id
  end

  test "template spawn with a model pins it without rewriting global defaults" do
    template =
      write_template(%{
        "description" => "pinned model template",
        "provider" => "claude_code",
        "model" => "claude-opus-5"
      })

    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    defaults_before = defaults_file()

    assert {:ok, child_id} = Agents.spawn(parent.id, template, "brief", 0, [])
    on_exit(fn -> Agents.delete(child_id) end)

    metadata = AgentMetadata.load(child_id)
    assert metadata.provider == "claude_code"
    assert metadata.model == "claude-opus-5"
    assert metadata.description == "pinned model template"

    # A template model choice must leave the global seed defaults byte-identical.
    assert defaults_file() == defaults_before
  end

  test "template without model settings leaves the agent on seed defaults" do
    template = write_template(%{"description" => "plain template"})

    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    defaults_before = defaults_file()

    assert {:ok, child_id} = Agents.spawn(parent.id, template, "brief", 0, [])
    on_exit(fn -> Agents.delete(child_id) end)

    defaults = AgentMetadata.defaults()
    metadata = AgentMetadata.load(child_id)
    assert metadata.provider == defaults.provider
    assert metadata.model == defaults.model
    assert defaults_file() == defaults_before
  end

  test "Template.index exposes provider alongside model and effort" do
    id =
      write_template(%{
        "description" => "indexed template",
        "provider" => "antigravity",
        "model" => "gemini-4-hydrogen",
        "effort" => "high"
      })

    entry = Enum.find(Template.index(), &(&1.id == id))
    assert entry.provider == "antigravity"
    assert entry.model == "gemini-4-hydrogen"
    assert entry.effort == "high"
    assert entry.description == "indexed template"
  end

  test "Brood.save_template creates, merges, clears, validates, and drives Brood.spawn routing" do
    id = "saved-tmpl-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf!(Path.join(Template.root(), id)) end)

    assert {:ok, created} =
             Brood.save_template(id,
               description: "Adversarial code reviewer",
               prompt: "Try to break every diff.",
               provider: "claude_code",
               model: "claude-opus-5-5",
               effort: "high"
             )

    assert created.id == id
    assert created.name == id
    assert created.description == "Adversarial code reviewer"
    assert created.prompt == "Try to break every diff.\n"
    assert created.provider == "claude_code"
    assert created.model == "claude-opus-5-5"
    assert created.effort == "high"

    assert {:ok, loaded} = Brood.template(id)
    assert loaded == created

    # Partial update preserves description, prompt, and effort while changing model.
    assert {:ok, updated} =
             Brood.save_template(id,
               provider: "antigravity",
               model: "gemini-4-hydrogen"
             )

    assert updated.description == "Adversarial code reviewer"
    assert updated.prompt == "Try to break every diff.\n"
    assert updated.provider == "antigravity"
    assert updated.model == "gemini-4-hydrogen"
    assert updated.effort == "high"

    # Spawning from the saved template pins its model without mutating global defaults;
    # explicit spawn opts still override per call.
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_default} = Agents.spawn(parent.id, id, "brief", 0, [])
    on_exit(fn -> Agents.delete(child_default) end)
    child_meta = AgentMetadata.load(child_default)
    assert child_meta.provider == "antigravity"
    assert child_meta.model == "gemini-4-hydrogen"
    assert child_meta.effort == "high"

    assert {:ok, child_override} =
             Agents.spawn(parent.id, id, "brief", 0,
               provider: "claude_code",
               model: "claude-opus-5-5"
             )

    on_exit(fn -> Agents.delete(child_override) end)
    override_meta = AgentMetadata.load(child_override)
    assert override_meta.provider == "claude_code"
    assert override_meta.model == "claude-opus-5-5"

    # Passing nil or "" clears optional routing fields.
    assert {:ok, cleared} =
             Brood.save_template(id, %{provider: nil, model: "", effort: nil})

    refute Map.has_key?(cleared, :provider)
    refute Map.has_key?(cleared, :model)
    refute Map.has_key?(cleared, :effort)
    assert cleared.description == "Adversarial code reviewer"
    assert cleared.prompt == "Try to break every diff.\n"

    # Validation rejects bad ids, unknown fields, unsupported providers, bad effort,
    # nil prompt, and mismatched provider/model pairs.
    assert {:error, _} = Brood.save_template("../escape", %{description: "no"})
    assert {:error, _} = Brood.save_template(id, %{bogus_field: "x"})
    assert {:error, _} = Brood.save_template(id, %{provider: "not-a-provider"})
    assert {:error, _} = Brood.save_template(id, %{effort: "turbo"})
    assert {:error, _} = Brood.save_template(id, %{prompt: nil})
    assert {:error, _} = Brood.save_template(id, %{model: "claude-opus-5-5"})
    assert {:error, _} = Brood.save_template(id, %{provider: "claude_code"})

    assert {:ok, _} =
             Brood.save_template(id, %{provider: "claude_code", model: "claude-opus-5-5"})

    assert {:error, _} = Brood.save_template(id, %{provider: "codex"})
    assert {:error, _} = Brood.save_template(id, %{provider: nil})
  end

  @tag :tmp_dir
  test "Template.save preserves existing TEMPLATE.md when metadata.json is corrupt or missing", %{
    tmp_dir: root
  } do
    # Corrupt metadata.json must error and leave TEMPLATE.md untouched.
    corrupt_dir = Path.join(root, "corrupt-one")
    :ok = File.mkdir_p(corrupt_dir)
    :ok = File.write(Path.join(corrupt_dir, "metadata.json"), "{not valid json")
    :ok = File.write(Path.join(corrupt_dir, "TEMPLATE.md"), "PRECIOUS PROMPT\n")

    assert {:error, "corrupt template metadata"} =
             Template.save("corrupt-one", [description: "updated"], root)

    assert File.read!(Path.join(corrupt_dir, "TEMPLATE.md")) == "PRECIOUS PROMPT\n"

    # Missing metadata.json with an existing hand-written TEMPLATE.md keeps the prompt.
    prompt_only_dir = Path.join(root, "prompt-only")
    :ok = File.mkdir_p(prompt_only_dir)
    :ok = File.write(Path.join(prompt_only_dir, "TEMPLATE.md"), "HAND WRITTEN\n")

    assert {:ok, saved} = Template.save("prompt-only", [description: "kept"], root)
    assert saved.prompt == "HAND WRITTEN\n"
    assert File.read!(Path.join(prompt_only_dir, "TEMPLATE.md")) == "HAND WRITTEN\n"
  end

  @tag :tmp_dir
  test "Template.save preserves unknown user metadata keys", %{tmp_dir: root} do
    dir = Path.join(root, "custom-meta")
    :ok = File.mkdir_p(dir)

    :ok =
      File.write(
        Path.join(dir, "metadata.json"),
        Jason.encode!(%{"name" => "custom-meta", "description" => "old", "tags" => ["core"]})
      )

    :ok = File.write(Path.join(dir, "TEMPLATE.md"), "Prompt.\n")

    assert {:ok, _} = Template.save("custom-meta", %{description: "new"}, root)
    raw = File.read!(Path.join(dir, "metadata.json")) |> Jason.decode!()
    assert raw["tags"] == ["core"]
    assert raw["description"] == "new"
  end

  test "template spawn persists template id, flags unmodified boilerplate, and strips envelope from preview" do
    template =
      write_template(%{
        "description" => "Template boilerplate description.",
        "provider" => "claude_code",
        "model" => "claude-opus-5-5",
        "effort" => "high"
      })

    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, default_desc_id} =
             Agents.spawn(parent.id, template, "Fix CDR scaling", 0, name: "cdr-impl")

    on_exit(fn -> Agents.delete(default_desc_id) end)

    assert {:ok, custom_desc_id} =
             Agents.spawn(parent.id, template, "Audit loot", 0,
               name: "loot-impl",
               description: "Custom scoped task description"
             )

    on_exit(fn -> Agents.delete(custom_desc_id) end)

    assert AgentMetadata.load(default_desc_id).template == template
    assert AgentMetadata.load(custom_desc_id).template == template

    summaries = Agents.list() |> Map.new(&{&1.id, &1})

    default_summary = summaries[default_desc_id]
    assert default_summary.template == template
    assert default_summary.description_from_template == true
    assert default_summary.model == "claude-opus-5-5"
    assert default_summary.effort == "high"
    refute String.starts_with?(default_summary.preview, "[from:")

    custom_summary = summaries[custom_desc_id]
    assert custom_summary.template == template
    assert custom_summary.description == "Custom scoped task description"
    assert custom_summary.description_from_template == false

    # Editing or removing the source template on disk must not flip the flag
    # back to false on already-spawned agents.
    File.rm_rf!(Path.join(Template.root(), template))
    after_template_delete = Agents.list() |> Map.new(&{&1.id, &1})
    assert after_template_delete[default_desc_id].description_from_template == true

    # Giving the agent a custom description later clears the boilerplate flag.
    :ok = AgentMetadata.update(default_desc_id, %{description: "Hand-edited summary"})
    after_custom_edit = Agents.list() |> Map.new(&{&1.id, &1})
    assert after_custom_edit[default_desc_id].description_from_template == false
  end

  @tag :tmp_dir
  test "Template.save manages boolean orchestrator flag, exposes it in index, and rejects invalid values",
       %{tmp_dir: root} do
    id = "lead-orch"

    assert {:ok, created} =
             Template.save(id, [description: "Lead orchestrator", orchestrator: true], root)

    assert created.orchestrator == true
    assert {:ok, loaded} = Template.load(id, root)
    assert loaded.orchestrator == true

    entry = Enum.find(Template.index(root), &(&1.id == id))
    assert entry.orchestrator == true

    # Subsequent partial update omitting :orchestrator preserves the existing flag.
    assert {:ok, preserved} = Template.save(id, %{description: "Updated lead"}, root)
    assert preserved.orchestrator == true

    # Toggling to false persists explicit false in metadata.json and summary.
    assert {:ok, disabled} = Template.save(id, %{"orchestrator" => false}, root)
    assert disabled.orchestrator == false
    assert Enum.find(Template.index(root), &(&1.id == id)).orchestrator == false

    raw_disabled = Path.join([root, id, "metadata.json"]) |> File.read!() |> Jason.decode!()
    assert raw_disabled["orchestrator"] == false

    # Invalid values (including empty string) and duplicate mixed atom/string keys
    # are rejected without mutating the file.
    for invalid <- ["", "true", 123, %{}] do
      assert {:error, _} = Template.save(id, %{orchestrator: invalid}, root)
    end

    for duplicate <- [
          %{"orchestrator" => false, :orchestrator => ""},
          %{"orchestrator" => true, :orchestrator => false},
          %{"description" => "a", :description => "b"},
          [orchestrator: true, orchestrator: false]
        ] do
      assert {:error, _} = Template.save(id, duplicate, root)
    end

    assert {:ok, still_false} = Template.load(id, root)
    assert still_false.orchestrator == false

    # Passing nil clears the field from metadata.json and loaded/indexed views.
    assert {:ok, cleared} = Template.save(id, %{orchestrator: nil}, root)
    refute Map.has_key?(cleared, :orchestrator)
    refute Map.has_key?(Enum.find(Template.index(root), &(&1.id == id)), :orchestrator)

    raw_cleared = Path.join([root, id, "metadata.json"]) |> File.read!() |> Jason.decode!()
    refute Map.has_key?(raw_cleared, "orchestrator")

    # Hand-edited non-boolean values in metadata.json are ignored on load.
    meta_path = Path.join([root, id, "metadata.json"])
    :ok = File.write(meta_path, Jason.encode!(Map.put(raw_cleared, "orchestrator", "yes")))
    assert {:ok, sanitized} = Template.load(id, root)
    refute Map.has_key?(sanitized, :orchestrator)
  end

  @tag :tmp_dir
  test "built-in orchestrator template seeds with orchestrator: true while worker templates omit it",
       %{tmp_dir: root} do
    :ok = Template.ensure_builtins(root)

    assert {:ok, orch} = Template.load("orchestrator", root)
    assert orch.orchestrator == true

    index = Map.new(Template.index(root), &{&1.id, &1})
    assert index["orchestrator"].orchestrator == true
    refute Map.has_key?(index["researcher"], :orchestrator)
    refute Map.has_key?(index["implementer"], :orchestrator)
  end

  @tag :tmp_dir
  test "legacy built-in orchestrator metadata defaults to orchestrator: true unless explicitly disabled",
       %{tmp_dir: root} do
    dir = Path.join(root, "orchestrator")
    :ok = File.mkdir_p(dir)

    :ok =
      File.write(
        Path.join(dir, "metadata.json"),
        Jason.encode!(%{
          "name" => "orchestrator",
          "description" => "Legacy orchestrator metadata"
        }) <> "\n"
      )

    :ok = File.write(Path.join(dir, "TEMPLATE.md"), "Legacy prompt.\n")

    # ensure_builtins preserves existing directory, and load/index still default orchestrator: true.
    :ok = Template.ensure_builtins(root)
    assert {:ok, legacy} = Template.load("orchestrator", root)
    assert legacy.orchestrator == true
    assert Enum.find(Template.index(root), &(&1.id == "orchestrator")).orchestrator == true

    # Explicitly saving orchestrator: false disables it.
    assert {:ok, disabled} = Template.save("orchestrator", [orchestrator: false], root)
    assert disabled.orchestrator == false
    assert Enum.find(Template.index(root), &(&1.id == "orchestrator")).orchestrator == false

    # Clearing the override with nil removes the JSON key and restores the built-in default (true).
    assert {:ok, restored} = Template.save("orchestrator", [orchestrator: nil], root)
    assert restored.orchestrator == true

    raw = Path.join(dir, "metadata.json") |> File.read!() |> Jason.decode!()
    refute Map.has_key?(raw, "orchestrator")
  end

  test "Brood.template/1 is classified read-only safe while Brood.save_template/2 remains gated" do
    assert {:skip, _} = DangerClassifier.review(~s{Brood.template("researcher")})

    assert :required =
             DangerClassifier.review(~s|Brood.save_template("researcher", %{description: "x"})|)
  end

  test "templates validate persistent effort against merged routing and on materialize" do
    alias Brood.Server.Codex
    previous_probe = Application.get_env(:brood_server, :codex_auth_probe)

    Application.put_env(:brood_server, :codex_auth_probe, fn _path ->
      {:ok, "Logged in using ChatGPT\n"}
    end)

    Codex.clear_discovered_models()

    on_exit(fn ->
      Codex.clear_discovered_models()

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
          }
        ]
      })

    assert {:ok, _} =
             Codex.list_models(
               codex_executable: "/fake/codex",
               models_runner: fn "/fake/codex" -> {:ok, catalog_json} end,
               remember_discovered: true
             )

    # Rejects invalid merged routing (persistent without eligible codex model)
    assert {:error, err} =
             Template.save("bad-persist", %{
               description: "bad",
               provider: "anthropic",
               model: "claude-sonnet-4-6",
               effort: "persistent"
             })

    assert err =~ "persistent effort is only supported on Codex"

    # Saves and materializes eligible template
    assert {:ok, _} =
             Template.save("good-persist", %{
               description: "good",
               provider: "codex",
               model: "gpt-6.2-sol",
               effort: "persistent"
             })

    assert {:ok, _} = Template.materialize("good-persist", "tm-persist-ok")
    assert AgentMetadata.load("tm-persist-ok").effort == "persistent"

    # Hand-edited on-disk template fails materialize if support disappears
    Codex.clear_discovered_models()
    assert {:error, mat_err} = Template.materialize("good-persist", "tm-persist-fail")
    assert mat_err =~ "unavailable"
  end
end
