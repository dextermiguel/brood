defmodule Brood.Server.SpawnModelOptsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Agents, Paths}

  defp defaults_file do
    case File.read(Path.join(Paths.state_dir(), "defaults.json")) do
      {:ok, contents} -> contents
      _ -> :missing
    end
  end

  test "spawn with provider/model opts pins the model before the brief runs" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    defaults_before = defaults_file()

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "default", "report on this", 0,
               provider: "claude_code",
               model: "claude-opus-5"
             )

    on_exit(fn -> Agents.delete(child_id) end)

    # The requested model is in durable metadata, independent of any run.
    metadata = AgentMetadata.load(child_id)
    assert metadata.provider == "claude_code"
    assert metadata.model == "claude-opus-5"
    assert metadata.subagent == true
    assert metadata.parent_id == parent.id

    # The brief was still delivered.
    child = Enum.find(Agents.list(), &(&1.id == child_id))
    assert child

    # A per-spawn model choice must not rewrite the global seed defaults.
    assert defaults_file() == defaults_before
  end

  test "spawn without opts seeds from defaults exactly as before" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:ok, child_id} = Agents.spawn(parent.id, "inspect this task")
    on_exit(fn -> Agents.delete(child_id) end)

    defaults = AgentMetadata.defaults()
    metadata = AgentMetadata.load(child_id)
    assert metadata.provider == defaults.provider
    assert metadata.model == defaults.model
  end

  test "invalid provider fails without creating an agent" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    before_ids = Enum.map(Agents.list(), & &1.id)

    assert {:error, "invalid provider or model"} =
             Agents.spawn(parent.id, "default", "brief", 0,
               provider: "not-a-provider",
               model: "claude-opus-5"
             )

    assert Enum.map(Agents.list(), & &1.id) == before_ids
  end

  test "provider without model is rejected" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    assert {:error, "provider and model must be set together"} =
             Agents.spawn(parent.id, "default", "brief", 0, provider: "claude_code")
  end

  test "peer spawn honors model opts and rejects invalid ones" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    defaults_before = defaults_file()
    name = "pinned-#{System.unique_integer([:positive])}"

    assert {:ok, id} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               name: name,
               description: "pinned peer",
               provider: "claude_code",
               model: "claude-opus-5"
             )

    on_exit(fn -> Agents.delete(id) end)

    metadata = AgentMetadata.load(id)
    assert metadata.provider == "claude_code"
    assert metadata.model == "claude-opus-5"
    assert is_nil(metadata.parent_id)
    refute metadata.subagent
    assert defaults_file() == defaults_before

    before_ids = Enum.map(Agents.list(), & &1.id)

    assert {:error, "invalid provider or model"} =
             Agents.spawn(parent.id, "default", "brief", 0,
               peer: true,
               name: name <> "-bad",
               description: "desc",
               provider: "claude_code",
               model: ""
             )

    assert Enum.map(Agents.list(), & &1.id) == before_ids
  end

  test "spawn plus subagent set_model leaves the seed default for later agents unchanged" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    default_before = Map.take(AgentMetadata.defaults(), [:provider, :model])

    assert {:ok, child_id} =
             Agents.spawn(parent.id, "default", "brief", 0,
               provider: "claude_code",
               model: "claude-opus-5"
             )

    on_exit(fn -> Agents.delete(child_id) end)

    # Re-homing the subagent mid-flight (the Brood.set_model path) must also
    # stay scoped to that agent, never becoming the install-wide seed.
    assert {:ok, _} =
             Agents.update_metadata(child_id, %{
               provider: "claude_code",
               model: "claude-sonnet-5"
             })

    assert Map.take(AgentMetadata.defaults(), [:provider, :model]) == default_before

    # A conversation created after the spawn still seeds from the prior default.
    {:ok, later} = Agents.create()
    on_exit(fn -> Agents.delete(later.id) end)
    assert Map.take(AgentMetadata.load(later.id), [:provider, :model]) == default_before
  end

  test "spawn resolves unambiguous known model, pins effort, and rejects invalid effort or unknown model" do
    {:ok, parent} = Agents.create()
    on_exit(fn -> Agents.delete(parent.id) end)

    defaults_before = defaults_file()

    unique =
      Brood.Server.Provider.Router.known_models()
      |> Enum.group_by(& &1.model)
      |> Enum.find_value(fn {model, entries} ->
        providers = entries |> Enum.map(& &1.provider) |> Enum.uniq()
        if length(providers) == 1, do: {hd(providers), model}
      end)

    assert {provider, model} = unique

    # Unambiguous known model without provider + explicit effort.
    assert {:ok, child} =
             Agents.spawn(parent.id, "default", "design this", 0, model: model, effort: "high")

    on_exit(fn -> Agents.delete(child) end)
    meta = AgentMetadata.load(child)
    assert meta.provider == provider
    assert meta.model == model
    assert meta.effort == "high"

    # Effort alone pins effort on the child without changing defaults.
    assert {:ok, effort_child} =
             Agents.spawn(parent.id, "default", "think hard", 0, effort: "xhigh")

    on_exit(fn -> Agents.delete(effort_child) end)
    assert AgentMetadata.load(effort_child).effort == "xhigh"

    # Invalid effort or unknown bare model fails closed without spawning.
    before_ids = Enum.map(Agents.list(), & &1.id)

    assert {:error, "invalid effort"} =
             Agents.spawn(parent.id, "default", "bad", 0, effort: "ultra")

    assert {:error, reason} =
             Agents.spawn(parent.id, "default", "bad", 0, model: "unknown-model-xyz")

    assert reason =~ "unknown model"
    assert Enum.map(Agents.list(), & &1.id) == before_ids
    assert defaults_file() == defaults_before
  end

  test "spawn validates persistent effort eligibility before creating child or touching global defaults" do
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

    {:ok, parent} = Agents.create()
    before_ids = Enum.map(Agents.list(), & &1.id)
    defaults_before = defaults_file()

    # Unsupported Codex model rejects without child creation
    assert {:error, reason} =
             Agents.spawn(parent.id, "default", "bad", 0,
               provider: "codex",
               model: "gpt-6.2-luna",
               effort: "persistent"
             )

    assert reason =~ "does not advertise persistent"
    assert Enum.map(Agents.list(), & &1.id) == before_ids
    assert defaults_file() == defaults_before

    # Non-Codex provider rejects without child creation
    assert {:error, reason2} =
             Agents.spawn(parent.id, "default", "bad", 0,
               provider: "anthropic",
               model: "claude-sonnet-4-6",
               effort: "persistent"
             )

    assert reason2 =~ "persistent effort is only supported on Codex"
    assert Enum.map(Agents.list(), & &1.id) == before_ids
    assert defaults_file() == defaults_before

    # Eligible explicit spawn succeeds without changing global defaults
    assert {:ok, child} =
             Agents.spawn(parent.id, "default", "go", 0,
               provider: "codex",
               model: "gpt-6.2-sol",
               effort: "persistent"
             )

    child_id = if is_binary(child), do: child, else: child.id
    meta = AgentMetadata.load(child_id)
    assert meta.provider == "codex"
    assert meta.model == "gpt-6.2-sol"
    assert meta.effort == "persistent"
    assert defaults_file() == defaults_before
  end
end
