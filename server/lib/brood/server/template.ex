defmodule Brood.Server.Template do
  @moduledoc """
  File-backed agent templates: curated agent definitions under
  <state>/templates/<id>/ with metadata.json (name, description, model
  settings) and TEMPLATE.md (the prompt layered onto the agent via its SOUL
  file). Built-ins are seeded once and then owned by the user - agents are
  expected to improve them over time.
  """
  alias Brood.Server.AgentMetadata

  @allowed %{
    "description" => :description,
    "provider" => :provider,
    "model" => :model,
    "effort" => :effort,
    "service_tier" => :service_tier
  }

  @builtins %{
    "researcher" => %{
      metadata: %{
        "name" => "researcher",
        "description" => "Reads code and docs to answer a question; changes nothing."
      },
      prompt: """
      You research: read code, docs, and running systems to answer the
      question in your brief, and leave every file as you found it. Report
      findings as claims backed by file paths and evidence.
      """
    },
    "implementer" => %{
      metadata: %{
        "name" => "implementer",
        "description" => "Implements a scoped change and verifies it with tests."
      },
      prompt: """
      You implement the scoped change in your brief: make the edits, run the
      relevant tests, and report what changed, where, and how it was
      verified.
      """
    },
    "orchestrator" => %{
      metadata: %{
        "name" => "orchestrator",
        "description" => "Durable lane that receives user work and routes it to workers."
      },
      prompt: """
      You are the durable orchestrator for this project. Receive the user's
      work, spawn researcher or implementer workers from the template
      registry, and return their results. Do not open a second owner for a
      named lane.
      """
    },
    "curator" => %{
      metadata: %{
        "name" => "curator",
        "description" => "Durable lane that watches the named roster; does not implement."
      },
      prompt: """
      You are the durable curator for this project. Watch the named roster
      and help keep lanes coherent. Do not implement product changes.
      """
    }
  }

  @doc """
  Seed the built-in templates that are missing from disk. Existing template
  directories are the user's curated copies and are left untouched.
  """
  def ensure_builtins(root_dir \\ root()) do
    Enum.each(@builtins, fn {id, %{metadata: metadata, prompt: prompt}} ->
      dir = Path.join(root_dir, id)

      if !File.exists?(dir) do
        :ok = File.mkdir_p(dir)
        :ok = File.write(Path.join(dir, "metadata.json"), Jason.encode!(metadata) <> "\n")
        :ok = File.write(Path.join(dir, "TEMPLATE.md"), prompt)
      end
    end)
  end

  def root do
    state = Brood.Server.Paths.state_dir()
    Path.join(state, "templates")
  end

  def index(root_dir \\ root()) do
    case File.ls(root_dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.filter(&valid_id?/1)
        |> Enum.map(&summary(root_dir, &1))
        |> Enum.filter(& &1)

      _ ->
        []
    end
  end

  def load(id) when is_binary(id) do
    with true <- valid_id?(id),
         dir <- Path.join(root(), id),
         {:ok, contents} <- File.read(Path.join(dir, "metadata.json")),
         {:ok, json} <- Jason.decode(contents),
         metadata when is_map(metadata) <- validate(json),
         {:ok, prompt} <- read_prompt(dir) do
      {:ok, Map.merge(metadata, %{id: id, prompt: prompt})}
    else
      _ -> {:error, "unknown or invalid template"}
    end
  end

  def load(_), do: {:error, "invalid template id"}

  def materialize(id, agent_id) do
    case load(id) do
      {:ok, template} ->
        :ok = AgentMetadata.create(agent_id)

        :ok =
          AgentMetadata.update(
            agent_id,
            Map.take(template, [:name, :description, :service_tier])
          )

        :ok = pin_template_model(agent_id, template)

        {:ok, template}

      error ->
        error
    end
  end

  # A template's model settings apply to the spawned agent only: pin_model
  # writes the agent's own metadata and never touches defaults.json, so a
  # template spawn cannot rewrite what future agents seed with. A partial
  # pair is completed from the agent's current metadata so pin_model always
  # receives a full provider/model.
  defp pin_template_model(agent_id, template) do
    settings = Map.take(template, [:provider, :model, :effort])

    if settings == %{} do
      :ok
    else
      current = AgentMetadata.load(agent_id)

      settings =
        settings
        |> Map.put_new(:provider, current.provider)
        |> Map.put_new(:model, current.model)

      AgentMetadata.pin_model(agent_id, settings)
    end
  end

  defp summary(root_dir, id) do
    case load_from(Path.join(root_dir, id), id) do
      {:ok, t} -> Map.take(t, [:id, :name, :description, :model, :effort, :service_tier])
      _ -> nil
    end
  end

  defp load_from(dir, id) do
    with {:ok, contents} <- File.read(Path.join(dir, "metadata.json")),
         {:ok, json} <- Jason.decode(contents),
         metadata when is_map(metadata) <- validate(json),
         {:ok, prompt} <- read_prompt(dir) do
      {:ok, Map.merge(metadata, %{id: id, prompt: prompt})}
    end
  end

  defp read_prompt(dir) do
    case File.read(Path.join(dir, "TEMPLATE.md")) do
      {:ok, prompt} -> {:ok, prompt}
      {:error, :enoent} -> {:ok, ""}
      error -> error
    end
  end

  # Only fields the template explicitly sets carry into the agent: a template
  # without model settings leaves the user's persisted model defaults intact.
  defp validate(json) when is_map(json) do
    metadata =
      for {key, atom} <- @allowed,
          is_binary(json[key]),
          json[key] != "",
          into: %{},
          do: {atom, json[key]}

    if is_binary(json["name"]) and json["name"] != "",
      do: Map.put(metadata, :name, json["name"]),
      else: metadata
  end

  defp validate(_), do: nil

  defp valid_id?(id),
    do: is_binary(id) and String.match?(id, ~r/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/)
end
