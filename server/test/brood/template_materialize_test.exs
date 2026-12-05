defmodule Brood.Server.TemplateMaterializeTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Paths, Template}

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
end
