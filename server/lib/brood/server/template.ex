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

  @valid_efforts ["low", "medium", "high", "xhigh", "max", "persistent"]

  @save_keys %{
    :name => :name,
    "name" => :name,
    :description => :description,
    "description" => :description,
    :prompt => :prompt,
    "prompt" => :prompt,
    :provider => :provider,
    "provider" => :provider,
    :model => :model,
    "model" => :model,
    :effort => :effort,
    "effort" => :effort,
    :service_tier => :service_tier,
    "service_tier" => :service_tier,
    :orchestrator => :orchestrator,
    "orchestrator" => :orchestrator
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
        "description" => "Durable lane that receives user work and routes it to workers.",
        "orchestrator" => true
      },
      prompt: """
      You are the durable orchestrator for this project. Receive the user's
      work, delegate research, implementation, and reviews to workers from the
      template registry, and synthesize their verified results. Do not
      implement changes directly or open a second owner for a named lane.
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

  def load(id, root_dir \\ root())

  def load(id, root_dir) when is_binary(id) and is_binary(root_dir) do
    with true <- valid_id?(id),
         {:ok, template} <- load_from(Path.join(root_dir, id), id) do
      {:ok, template}
    else
      _ -> {:error, "unknown or invalid template"}
    end
  end

  def load(_, _), do: {:error, "invalid template id"}

  @doc """
  Creates or updates a template under `<root_dir>/<id>/`.

  When the template already exists, only fields present in `attrs` are updated;
  omitted fields (including unknown user-added metadata keys and `TEMPLATE.md`)
  keep their existing values. Passing `nil` or `""` for optional routing fields
  (`:provider`, `:model`, `:effort`, `:service_tier`) clears them; pass a
  boolean for `:orchestrator` (or `nil` to clear the override, restoring the
  built-in default on built-in templates such as `"orchestrator"`). `provider`
  and `model` must be set or cleared together.
  """
  def save(id, attrs, root_dir \\ root())

  def save(id, attrs, root_dir) when is_binary(id) and is_binary(root_dir) do
    with true <- valid_id?(id) || {:error, "invalid template id"},
         {:ok, changes} <- normalize_save_attrs(attrs),
         :ok <- validate_save_changes(changes) do
      lock_key = {__MODULE__, Path.expand(root_dir), id}

      :global.trans({lock_key, self()}, fn ->
        do_save(id, changes, root_dir)
      end)
    end
  end

  def save(_, _, _), do: {:error, "invalid template id"}

  defp do_save(id, changes, root_dir) do
    dir = Path.join(root_dir, id)

    with {:ok, existing_raw_meta} <- read_existing_metadata(dir, id),
         {:ok, existing_prompt} <- read_existing_prompt(dir, Map.has_key?(changes, :prompt)),
         {:ok, merged_meta} <- merge_and_validate_meta(existing_raw_meta, changes, id),
         prompt <- resolve_prompt(existing_prompt, changes),
         :ok <- File.mkdir_p(dir),
         :ok <- atomic_write(Path.join(dir, "metadata.json"), Jason.encode!(merged_meta) <> "\n"),
         :ok <- atomic_write(Path.join(dir, "TEMPLATE.md"), normalize_prompt(prompt)) do
      load(id, root_dir)
    end
  end

  defp read_existing_metadata(dir, id) do
    meta_path = Path.join(dir, "metadata.json")

    case File.read(meta_path) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, json} when is_map(json) -> {:ok, json}
          _ -> {:error, "corrupt template metadata"}
        end

      {:error, :enoent} ->
        {:ok, %{"name" => id, "description" => ""}}

      {:error, reason} ->
        {:error, "cannot read template metadata: #{:file.format_error(reason)}"}
    end
  end

  defp read_existing_prompt(_dir, true), do: {:ok, ""}

  defp read_existing_prompt(dir, false) do
    case read_prompt(dir) do
      {:ok, prompt} -> {:ok, prompt}
      {:error, reason} -> {:error, "cannot read template prompt: #{:file.format_error(reason)}"}
    end
  end

  defp resolve_prompt(existing_prompt, changes) do
    case Map.fetch(changes, :prompt) do
      {:ok, text} -> text
      :error -> existing_prompt
    end
  end

  defp merge_and_validate_meta(existing_raw, changes, id) do
    old_provider = non_empty_string(existing_raw["provider"])
    old_model = non_empty_string(existing_raw["model"])

    provider_changed_without_model? =
      case Map.fetch(changes, :provider) do
        {:ok, new_provider} ->
          normalized = non_empty_string(new_provider)

          normalized != nil and normalized != old_provider and old_model != nil and
            not Map.has_key?(changes, :model)

        :error ->
          false
      end

    merged =
      changes
      |> Map.delete(:prompt)
      |> Enum.reduce(existing_raw, fn
        {:name, value}, acc when value in [nil, ""] ->
          Map.put(acc, "name", id)

        {:description, nil}, acc ->
          Map.put(acc, "description", "")

        {:description, value}, acc ->
          Map.put(acc, "description", value)

        {:orchestrator, nil}, acc ->
          Map.delete(acc, "orchestrator")

        {:orchestrator, value}, acc when is_boolean(value) ->
          Map.put(acc, "orchestrator", value)

        {key, value}, acc when value in [nil, ""] ->
          Map.delete(acc, Atom.to_string(key))

        {key, value}, acc ->
          Map.put(acc, Atom.to_string(key), value)
      end)
      |> Map.put_new("name", id)
      |> Map.put_new("description", "")

    has_provider? = non_empty_string(merged["provider"]) != nil
    has_model? = non_empty_string(merged["model"]) != nil

    cond do
      provider_changed_without_model? ->
        {:error, "provider change requires updating or clearing model"}

      has_provider? != has_model? ->
        {:error, "provider and model must be set together"}

      merged["effort"] == "persistent" ->
        case AgentMetadata.validate_effort(merged["provider"], merged["model"], "persistent") do
          :ok -> {:ok, merged}
          {:error, _} = err -> err
        end

      true ->
        {:ok, merged}
    end
  end

  defp non_empty_string(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_string(_), do: nil

  defp atomic_write(path, content) do
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

    with :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  @builtin_descriptions for {_id, %{metadata: %{"description" => desc}}} <- @builtins,
                            is_binary(desc) and desc != "",
                            do: desc

  @doc "Compile-time list of built-in template descriptions (zero disk I/O) for legacy subagents."
  def builtin_descriptions, do: @builtin_descriptions

  def materialize(id, agent_id, opts \\ []) do
    with {:ok, template} <- load(id),
         :ok <- AgentMetadata.create(agent_id),
         from_template? = is_binary(template[:description]) and template[:description] != "",
         :ok <-
           AgentMetadata.update(
             agent_id,
             template
             |> Map.take([:name, :description, :service_tier, :orchestrator])
             |> Map.put(:template, template.id)
             |> Map.put(:description_from_template, from_template?)
           ),
         :ok <- pin_template_model(agent_id, template, opts) do
      {:ok, template}
    else
      {:error, reason} -> {:error, AgentMetadata.format_error(reason)}
    end
  end

  # A template's model settings apply to the spawned agent only: pin_model
  # writes the agent's own metadata and never touches defaults.json, so a
  # template spawn cannot rewrite what future agents seed with. A partial
  # pair is completed from the agent's current metadata so pin_model always
  # receives a full provider/model.
  defp pin_template_model(agent_id, template, opts) do
    settings = Map.take(template, [:provider, :model, :effort])

    if settings == %{} do
      :ok
    else
      current = AgentMetadata.load(agent_id)

      settings =
        settings
        |> Map.put_new(:provider, current.provider)
        |> Map.put_new(:model, current.model)

      AgentMetadata.pin_model(agent_id, settings, opts)
    end
  end

  defp summary(root_dir, id) do
    case load_from(Path.join(root_dir, id), id) do
      {:ok, t} ->
        Map.take(t, [
          :id,
          :name,
          :description,
          :provider,
          :model,
          :effort,
          :service_tier,
          :orchestrator
        ])

      _ ->
        nil
    end
  end

  defp load_from(dir, id) do
    with {:ok, contents} <- File.read(Path.join(dir, "metadata.json")),
         {:ok, json} <- Jason.decode(contents),
         metadata when is_map(metadata) <- validate(json, id),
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
  # Built-in templates (e.g. "orchestrator") fall back to their built-in
  # orchestrator default when metadata.json omits the key so existing
  # installations inherit the default unless explicitly set to false.
  defp validate(json, id) when is_map(json) do
    metadata =
      for {key, atom} <- @allowed,
          is_binary(json[key]),
          json[key] != "",
          into: %{},
          do: {atom, json[key]}

    metadata =
      if is_binary(json["name"]) and json["name"] != "",
        do: Map.put(metadata, :name, json["name"]),
        else: metadata

    case json["orchestrator"] do
      value when is_boolean(value) ->
        Map.put(metadata, :orchestrator, value)

      _ ->
        case builtin_orchestrator_default(id) do
          value when is_boolean(value) -> Map.put(metadata, :orchestrator, value)
          nil -> metadata
        end
    end
  end

  defp validate(_, _), do: nil

  defp builtin_orchestrator_default(id) do
    case Map.get(@builtins, id) do
      %{metadata: %{"orchestrator" => value}} when is_boolean(value) -> value
      _ -> nil
    end
  end

  defp normalize_save_attrs(attrs) when is_map(attrs),
    do: normalize_save_pairs(Map.to_list(attrs))

  defp normalize_save_attrs(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs),
      do: normalize_save_pairs(attrs),
      else: {:error, "invalid template attributes"}
  end

  defp normalize_save_attrs(_), do: {:error, "invalid template attributes"}

  defp normalize_save_pairs(pairs) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case Map.fetch(@save_keys, key) do
        {:ok, atom_key} ->
          if Map.has_key?(acc, atom_key) do
            {:halt, {:error, "duplicate template field: #{atom_key}"}}
          else
            {:cont, {:ok, Map.put(acc, atom_key, value)}}
          end

        :error ->
          {:halt, {:error, "unknown template field: #{inspect(key)}"}}
      end
    end)
  end

  defp validate_save_changes(changes) do
    Enum.reduce_while(changes, :ok, fn {key, value}, :ok ->
      case validate_save_field(key, value) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_save_field(:prompt, nil), do: {:error, "invalid value for prompt"}
  defp validate_save_field(:orchestrator, value) when is_boolean(value) or is_nil(value), do: :ok
  defp validate_save_field(:orchestrator, _value), do: {:error, "invalid value for orchestrator"}
  defp validate_save_field(_key, nil), do: :ok
  defp validate_save_field(_key, ""), do: :ok

  defp validate_save_field(:provider, value) when is_binary(value) do
    if Brood.Server.Provider.Router.supported?(value),
      do: :ok,
      else: {:error, "unsupported provider: #{value}"}
  end

  defp validate_save_field(:effort, value) when is_binary(value) do
    if value in @valid_efforts,
      do: :ok,
      else: {:error, "invalid effort: #{value}"}
  end

  defp validate_save_field(key, value)
       when key in [:name, :description, :prompt, :model, :service_tier] and is_binary(value),
       do: :ok

  defp validate_save_field(key, _value), do: {:error, "invalid value for #{key}"}

  defp normalize_prompt(""), do: ""
  defp normalize_prompt(prompt), do: String.trim_trailing(prompt) <> "\n"

  defp valid_id?(id),
    do: is_binary(id) and String.match?(id, ~r/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/)
end
