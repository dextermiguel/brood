defmodule Brood.Server.AgentMetadata do
  @moduledoc false
  @defaults %{
    provider: "codex",
    model: "gpt-5.6-luna",
    effort: "medium",
    service_tier: "default",
    fast_mode: false,
    orchestrator: false,
    permission_mode: "manual",
    allow_outside_workdir: false,
    description: "",
    template: nil,
    description_from_template: false,
    pinned: false,
    archived: false,
    protected: false,
    goal: "",
    goal_status: "none",
    goal_turns: 0,
    unread: false,
    project_root: nil,
    work_root: nil,
    message_count: 0,
    preview: "New agent",
    last_active_at: nil
  }
  # Everything a new agent inherits from defaults.json.
  @seed_defaults [:provider, :model, :permission_mode]
  @removed_public_keys [
    :auto_distill,
    :distill_provider,
    :distill_model,
    :classifier_provider,
    :classifier_model
  ]
  @fast_mode_preferences "fast_mode_by_model"
  @effort_preferences "effort_by_model"
  @context_limit_preferences "context_limit_by_model"
  @compact_ratio_key "compact_ratio"
  @legacy_compact_ratio_key "handoff_ratio"
  @default_compact_ratio 0.9
  @min_context_limit 8_000
  @max_context_limit 10_000_000
  @min_compact_ratio 0.50
  @max_compact_ratio 0.99

  def load(id) do
    case File.read(path(id)) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, metadata} ->
            atomized = atomize(metadata) |> strip_global_keys()

            migrated =
              defaults()
              |> Map.merge(atomized)
              |> migrate_permission_mode(atomized)
              |> migrate_antigravity_model(atomized)
              |> Map.update(:allow_outside_workdir, false, &(&1 == true))
              |> Map.update(:orchestrator, false, &(&1 == true))

            if migrated.permission_mode != atomized[:permission_mode] or
                 migrated.model != atomized[:model] or
                 Map.has_key?(atomized, :restrictive_repl) do
              :ok = save(id, migrated)
            end

            migrated

          _ ->
            defaults() |> Map.put(:id, id) |> Map.put(:name, id)
        end

      _ ->
        defaults() |> Map.put(:id, id) |> Map.put(:name, id)
    end
  end

  # New agents start unnamed on purpose: a name is a routing signal, and the
  # agent must earn it by declaring its lane via Brood.identify/2 on its first turn.
  # A generated placeholder would read as meaningful in the registry when it
  # is not.
  def create(id, initial \\ %{}) when is_map(initial),
    do:
      save(
        id,
        defaults()
        |> Map.merge(%{
          id: id,
          name: "",
          created_at: DateTime.utc_now() |> DateTime.to_iso8601()
        })
        |> Map.merge(initial)
      )

  @doc """
  The agent's effective role: "agent" or "subagent". The subagent flag is
  the only distinction - a subagent owes its parent a report.
  """
  def role(metadata) when is_map(metadata) do
    if metadata[:subagent] == true, do: "subagent", else: "agent"
  end

  def role(id) when is_binary(id), do: role(load(id))

  def save(id, metadata) do
    :ok = File.mkdir_p(Path.dirname(path(id)))
    File.write(path(id), Jason.encode!(strip_global_keys(metadata)) <> "\n")
  end

  defp strip_global_keys(metadata) when is_map(metadata) do
    Map.drop(metadata, @removed_public_keys ++ Enum.map(@removed_public_keys, &Atom.to_string/1))
  end

  def update(id, changes) do
    changes =
      if Map.has_key?(changes, :description) and
           not Map.has_key?(changes, :description_from_template) do
        Map.put(changes, :description_from_template, false)
      else
        changes
      end

    {context_limit, changes} = Map.pop(changes, :context_limit, :absent)
    {compact_ratio, changes} = pop_compact_ratio(changes)
    model_changed? = Map.has_key?(changes, :provider) or Map.has_key?(changes, :model)

    metadata =
      load(id)
      |> Map.merge(changes)
      |> apply_fast_mode_default(model_changed?, changes)
      |> apply_effort_default(model_changed?, changes)

    :ok = save(id, metadata)

    # Fast Mode is a model preference, not a global switch. Record an explicit
    # /fast choice against the selected provider/model for later switches and
    # future agents. Seed defaults for new conversations are owned by
    # update_defaults/1 (settings), not by per-agent switches.
    if Map.has_key?(changes, :fast_mode) do
      :ok = save_fast_mode_preference(metadata, metadata.fast_mode)
    end

    # Effort follows the same shape: an explicit /effort choice is a preference
    # for the selected model, restored whenever that model is chosen again.
    if Map.has_key?(changes, :effort) do
      :ok = save_effort_preference(metadata, metadata.effort)
    end

    if context_limit != :absent do
      :ok = save_context_limit_preference(metadata, context_limit)
    end

    if compact_ratio != :absent do
      :ok = save_compact_ratio(compact_ratio)
    end

    :ok
  end

  @doc """
  Updates install-wide settings selected from the TUI or settings page.

  - provider/model/effort/permission_mode seed *new* conversations only
  - leftover classifier_* keys are ignored and never stored
  - never mutates an existing agent's metadata
  """
  def update_defaults(changes) when is_map(changes) do
    changes = normalize_compact_ratio_change(changes)

    allowed =
      Map.take(changes, [
        :provider,
        :model,
        :effort,
        :fast_mode,
        :permission_mode,
        :context_limit,
        :compact_ratio
      ])

    cond do
      allowed == %{} ->
        {:ok, payload()}

      not valid_defaults?(allowed) ->
        {:error, "invalid defaults"}

      true ->
        current = defaults()
        merged = Map.merge(current, allowed)

        seed =
          defaults_file()
          |> Map.merge(stringify_seed(Map.take(merged, @seed_defaults)))

        :ok = save_defaults(seed)

        # Only an explicit effort choice records a per-model preference. A bare
        # model default change must not clobber a previously remembered effort.
        if Map.has_key?(allowed, :effort) do
          :ok = save_effort_preference(merged, merged.effort)
        end

        if Map.has_key?(allowed, :fast_mode) do
          :ok = save_fast_mode_preference(merged, merged.fast_mode)
        end

        if Map.has_key?(allowed, :context_limit) do
          :ok = save_context_limit_preference(merged, allowed.context_limit)
        end

        if Map.has_key?(allowed, :compact_ratio) do
          :ok = save_compact_ratio(allowed.compact_ratio)
        end

        {:ok, payload()}
    end
  end

  def update_defaults(_), do: {:error, "invalid defaults"}

  @doc "Whether new conversations are funneled to the durable orchestrator."
  def funnel? do
    defaults_file()["funnel"] == true
  end

  @doc "Elect or decline install-wide funneling of new conversations."
  def set_funnel(enabled) when is_boolean(enabled) do
    save_defaults(Map.put(defaults_file(), "funnel", enabled))
  end

  @doc "New-conversation defaults for the settings page."
  def payload do
    settings = defaults()

    %{
      provider: settings.provider,
      model: settings.model,
      effort: settings.effort,
      fast_mode: settings.fast_mode,
      permission_mode: settings.permission_mode,
      context_limit: context_limit_override(settings.provider, settings.model),
      catalog_context_limit:
        Brood.Server.Provider.Router.context_limit(settings.provider, settings.model),
      compact_ratio: compact_ratio()
    }
  end

  @doc """
  Applies a per-agent provider/model choice without persisting it as the
  global default for future agents. Model-scoped fast-mode and effort
  preferences still apply, exactly as a /model switch would restore them.
  """
  def pin_model(id, %{provider: provider, model: model} = settings)
      when is_binary(provider) and is_binary(model) do
    metadata =
      load(id)
      |> Map.merge(settings)
      |> apply_fast_mode_default(true, settings)
      |> apply_effort_default(true, settings)

    save(id, metadata)
  end

  def pin_model(id, %{effort: effort} = settings)
      when is_binary(effort) and not is_map_key(settings, :provider) and
             not is_map_key(settings, :model) do
    metadata = load(id) |> Map.put(:effort, effort)
    save(id, metadata)
  end

  @doc "Whether this agent has a finalized turn the terminal user has not opened."
  def unread(id) when is_binary(id), do: unread(load(id))

  def unread(metadata) when is_map(metadata),
    do: if(metadata[:unread] == true, do: 1, else: 0)

  @doc "Clear the per-agent unread state when its transcript is opened."
  def mark_read(id), do: update(id, %{unread: false})

  @doc "Legacy metadata predates per-agent unread state and therefore starts read."
  def ensure_read_marker(id) do
    metadata = load(id)
    if Map.has_key?(metadata, :unread), do: :ok, else: update(id, %{unread: false})
  end

  @doc """
  Legacy metadata predates directory scoping. Those agents carried no concrete
  scope (a missing key or an explicit nil), so on load they self-heal to the
  daemon's resolved project root - the same root every fresh agent now persists
  at creation - keeping project-scope isolation a plain equality on concrete
  roots with no permissive nil.
  """
  def ensure_project_root_marker(id) do
    with {:ok, contents} <- File.read(path(id)),
         {:ok, stored} when is_map(stored) <- Jason.decode(contents),
         false <- is_binary(stored["project_root"]) and stored["project_root"] != "" do
      update(id, %{project_root: Brood.Server.Paths.project_root()})
    else
      _ -> :ok
    end
  end

  def defaults do
    settings =
      case read_defaults() do
        {:ok, metadata} -> Map.merge(@defaults, Map.take(atomize(metadata), @seed_defaults))
        :error -> environment_defaults()
      end

    settings
    |> Map.put(:effort, effective_effort(settings))
    |> Map.put(:fast_mode, effective_fast_mode(settings))
    |> migrate_permission_mode(settings)
  end

  # Fresh state should start on an exported API-key provider instead of the Codex-login default.
  # Existing explicit defaults remain authoritative.
  defp environment_defaults do
    defaults = @defaults

    case Brood.Server.Provider.Router.default_model() do
      nil -> defaults
      model -> Map.merge(defaults, model)
    end
  end

  defp apply_fast_mode_default(metadata, true, changes) do
    if Map.has_key?(changes, :fast_mode),
      do: metadata,
      else: Map.put(metadata, :fast_mode, effective_fast_mode(metadata))
  end

  defp apply_fast_mode_default(metadata, false, _changes), do: metadata

  # A model switch restores that model's remembered effort, or the provider's
  # preferred effort when the user has never set one for this model.
  defp apply_effort_default(metadata, true, changes) do
    if Map.has_key?(changes, :effort),
      do: metadata,
      else: Map.put(metadata, :effort, effective_effort(metadata))
  end

  defp apply_effort_default(metadata, false, _changes), do: metadata

  defp effective_effort(%{provider: provider, model: model} = settings) do
    case effort_preference(settings) do
      nil -> Brood.Server.Provider.Router.default_effort(provider, model)
      effort -> effort
    end
  end

  defp effective_fast_mode(%{provider: provider, model: model} = settings) do
    case fast_mode_preference(settings) do
      nil -> Brood.Server.Provider.Router.default_fast_mode(provider, model)
      value -> value
    end
  end

  # nil means "no user preference" so the provider default can apply.
  defp effort_preference(%{provider: provider, model: model}) do
    case read_defaults() do
      {:ok, settings} ->
        case Map.get(settings, @effort_preferences) do
          preferences when is_map(preferences) ->
            case Map.fetch(preferences, model_key(provider, model)) do
              {:ok, effort} when effort in ["low", "medium", "high", "xhigh", "max"] -> effort
              _ -> nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp save_effort_preference(metadata, effort) do
    defaults = defaults_file()
    preferences = Map.get(defaults, @effort_preferences, %{})
    preferences = if is_map(preferences), do: preferences, else: %{}

    save_defaults(
      Map.put(
        defaults,
        @effort_preferences,
        Map.put(preferences, model_key(metadata.provider, metadata.model), effort)
      )
    )
  end

  # nil means unset; false is an explicit user choice to leave Fast Mode off.
  defp fast_mode_preference(%{provider: provider, model: model}) do
    case read_defaults() do
      {:ok, settings} ->
        case Map.get(settings, @fast_mode_preferences) do
          preferences when is_map(preferences) ->
            case Map.fetch(preferences, model_key(provider, model)) do
              {:ok, value} when is_boolean(value) -> value
              _ -> nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp save_fast_mode_preference(metadata, fast_mode) do
    defaults = defaults_file()
    preferences = Map.get(defaults, @fast_mode_preferences, %{})
    preferences = if is_map(preferences), do: preferences, else: %{}

    save_defaults(
      Map.put(
        defaults,
        @fast_mode_preferences,
        Map.put(preferences, model_key(metadata.provider, metadata.model), fast_mode)
      )
    )
  end

  @doc """
  Remember or clear a `/limit` override for `provider`/`model`.

  Writes the same `context_limit_by_model` preference `/limit` stores. Does
  not switch any conversation onto this model. `limit` is a token count in
  the range `/limit` accepts, or `nil` to restore the catalog window.
  """
  def put_context_limit(provider, model, limit)
      when is_binary(provider) and is_binary(model) do
    cond do
      not Brood.Server.Provider.Router.supported?(provider) or model == "" ->
        {:error, "invalid provider or model"}

      not valid_context_limit?(limit) ->
        {:error, "invalid context limit"}

      true ->
        :ok = save_context_limit_preference(provider, model, limit)

        {:ok,
         %{
           provider: provider,
           model: model,
           context_limit: context_limit(provider, model),
           catalog_context_limit: Brood.Server.Provider.Router.context_limit(provider, model)
         }}
    end
  end

  @doc "Effective context window: user override when set, otherwise the catalog limit."
  def context_limit(provider, model) do
    case context_limit_override(provider, model) do
      limit when is_integer(limit) -> limit
      _ -> Brood.Server.Provider.Router.context_limit(provider, model)
    end
  end

  @doc "User override for this model, or nil when the catalog limit applies."
  def context_limit_override(provider, model)
      when is_binary(provider) and is_binary(model) do
    case read_defaults() do
      {:ok, settings} ->
        case Map.get(settings, @context_limit_preferences) do
          preferences when is_map(preferences) ->
            case Map.fetch(preferences, model_key(provider, model)) do
              {:ok, value} ->
                case coerce_context_limit(value) do
                  {:ok, limit} -> limit
                  :error -> nil
                end

              :error ->
                nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  def context_limit_override(_provider, _model), do: nil

  @doc "Automatic compaction threshold as a fraction of the effective context limit."
  def compact_ratio do
    case read_defaults() do
      {:ok, settings} ->
        case coerce_compact_ratio(Map.get(settings, @compact_ratio_key)) do
          {:ok, ratio} ->
            ratio

          :error ->
            case coerce_compact_ratio(Map.get(settings, @legacy_compact_ratio_key)) do
              {:ok, ratio} ->
                :ok =
                  save_defaults(
                    settings
                    |> Map.delete(@legacy_compact_ratio_key)
                    |> Map.put(@compact_ratio_key, ratio)
                  )

                ratio

              :error ->
                @default_compact_ratio
            end
        end

      _ ->
        @default_compact_ratio
    end
  end

  def valid_context_limit?(nil), do: true

  def valid_context_limit?(value) do
    match?({:ok, _}, coerce_context_limit(value))
  end

  def valid_compact_ratio?(nil), do: true

  def valid_compact_ratio?(value) do
    match?({:ok, _}, coerce_compact_ratio(value))
  end

  defp pop_compact_ratio(changes) do
    case Map.pop(changes, :compact_ratio, :absent) do
      {:absent, rest} -> Map.pop(rest, :handoff_ratio, :absent)
      {ratio, rest} -> {ratio, Map.delete(rest, :handoff_ratio)}
    end
  end

  defp normalize_compact_ratio_change(changes) do
    if Map.has_key?(changes, :compact_ratio) do
      Map.delete(changes, :handoff_ratio)
    else
      case Map.pop(changes, :handoff_ratio, :absent) do
        {:absent, rest} -> rest
        {ratio, rest} -> Map.put(rest, :compact_ratio, ratio)
      end
    end
  end

  defp save_context_limit_preference(%{provider: provider, model: model}, value) do
    save_context_limit_preference(provider, model, value)
  end

  defp save_context_limit_preference(provider, model, nil)
       when is_binary(provider) and is_binary(model) do
    defaults = defaults_file()
    preferences = Map.get(defaults, @context_limit_preferences, %{})
    preferences = if is_map(preferences), do: preferences, else: %{}
    key = model_key(provider, model)

    save_defaults(Map.put(defaults, @context_limit_preferences, Map.delete(preferences, key)))
  end

  defp save_context_limit_preference(provider, model, value)
       when is_binary(provider) and is_binary(model) do
    case coerce_context_limit(value) do
      {:ok, limit} ->
        defaults = defaults_file()
        preferences = Map.get(defaults, @context_limit_preferences, %{})
        preferences = if is_map(preferences), do: preferences, else: %{}

        save_defaults(
          Map.put(
            defaults,
            @context_limit_preferences,
            Map.put(preferences, model_key(provider, model), limit)
          )
        )

      :error ->
        :ok
    end
  end

  defp save_compact_ratio(nil) do
    save_defaults(
      defaults_file()
      |> Map.delete(@compact_ratio_key)
      |> Map.delete(@legacy_compact_ratio_key)
    )
  end

  defp save_compact_ratio(value) do
    case coerce_compact_ratio(value) do
      {:ok, ratio} ->
        save_defaults(
          defaults_file()
          |> Map.delete(@legacy_compact_ratio_key)
          |> Map.put(@compact_ratio_key, ratio)
        )

      :error ->
        :ok
    end
  end

  defp coerce_context_limit(n)
       when is_integer(n) and n >= @min_context_limit and n <= @max_context_limit,
       do: {:ok, n}

  defp coerce_context_limit(n) when is_float(n) and n == trunc(n),
    do: coerce_context_limit(trunc(n))

  defp coerce_context_limit(_), do: :error

  # Integers 50..99 are percents; floats in 0.50..0.99 are ratios.
  defp coerce_compact_ratio(n) when is_integer(n) and n >= 50 and n <= 99, do: {:ok, n / 100}

  defp coerce_compact_ratio(n) when is_float(n) and n >= 50 and n <= 99,
    do: coerce_compact_ratio(trunc(n))

  defp coerce_compact_ratio(n)
       when is_float(n) and n >= @min_compact_ratio and n <= @max_compact_ratio,
       do: {:ok, n}

  defp coerce_compact_ratio(_), do: :error

  defp model_key(provider, model), do: provider <> "/" <> model

  defp valid_defaults?(changes) do
    provider = changes[:provider]
    model = changes[:model]
    effort = changes[:effort]
    permission_mode = changes[:permission_mode]

    provider_ok =
      is_nil(provider) or Brood.Server.Provider.Router.supported?(provider)

    model_ok = is_nil(model) or (is_binary(model) and model != "")
    pair_ok = not xor_present?(provider, model)

    effort_ok = is_nil(effort) or effort in ["low", "medium", "high", "xhigh", "max"]

    mode_ok =
      is_nil(permission_mode) or Brood.Server.Permission.valid_mode?(permission_mode)

    fast_ok = not Map.has_key?(changes, :fast_mode) or is_boolean(changes[:fast_mode])

    limit_ok =
      not Map.has_key?(changes, :context_limit) or valid_context_limit?(changes[:context_limit])

    ratio_ok =
      not Map.has_key?(changes, :compact_ratio) or valid_compact_ratio?(changes[:compact_ratio])

    provider_ok and model_ok and pair_ok and effort_ok and mode_ok and fast_ok and
      limit_ok and ratio_ok
  end

  defp xor_present?(a, b), do: (is_nil(a) or a == "") != (is_nil(b) or b == "")

  defp stringify_seed(map) do
    Map.new(map, fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp defaults_file do
    case read_defaults() do
      {:ok, settings} -> settings
      :error -> %{}
    end
  end

  defp read_defaults do
    with {:ok, contents} <- File.read(defaults_path()),
         {:ok, metadata} when is_map(metadata) <- Jason.decode(contents) do
      {:ok, metadata}
    else
      _ -> :error
    end
  end

  defp save_defaults(settings) do
    settings = Map.drop(settings, Enum.map(@removed_public_keys, &Atom.to_string/1))
    :ok = File.mkdir_p(Path.dirname(defaults_path()))
    File.write(defaults_path(), Jason.encode!(settings) <> "\n")
  end

  def path(id), do: Path.join([root(), "agents", id, "metadata.json"])
  defp defaults_path, do: Path.join(root(), "defaults.json")
  defp root, do: Brood.Server.Paths.state_dir()

  defp migrate_permission_mode(metadata, decoded) do
    mode =
      cond do
        decoded[:permission_mode] in ["approve", "allow_all", "manual"] ->
          decoded.permission_mode

        true ->
          Brood.Server.Permission.default_mode()
      end

    metadata
    |> Map.put(:permission_mode, mode)
    |> Map.delete(:restrictive_repl)
  end

  defp migrate_antigravity_model(%{provider: "antigravity", model: model} = metadata, atomized)
       when is_binary(model) do
    {base, embedded} = Brood.Server.Antigravity.split_effort_suffix(model)

    if embedded != nil do
      metadata
      |> Map.put(:model, base)
      |> maybe_seed_migrated_effort(atomized[:effort], embedded)
    else
      metadata
    end
  end

  defp migrate_antigravity_model(metadata, _atomized), do: metadata

  defp maybe_seed_migrated_effort(metadata, nil, embedded),
    do: Map.put(metadata, :effort, embedded)

  defp maybe_seed_migrated_effort(metadata, "", embedded),
    do: Map.put(metadata, :effort, embedded)

  defp maybe_seed_migrated_effort(metadata, _existing, _embedded), do: metadata

  defp atomize(map) do
    keys = %{
      "id" => :id,
      "name" => :name,
      "description" => :description,
      "template" => :template,
      "description_from_template" => :description_from_template,
      "pinned" => :pinned,
      "archived" => :archived,
      "protected" => :protected,
      "created_at" => :created_at,
      "last_received_at" => :last_received_at,
      "provider" => :provider,
      "model" => :model,
      "effort" => :effort,
      "service_tier" => :service_tier,
      "fast_mode" => :fast_mode,
      "orchestrator" => :orchestrator,
      "auto_distill" => :auto_distill,
      "permission_mode" => :permission_mode,
      "allow_outside_workdir" => :allow_outside_workdir,
      "classifier_provider" => :classifier_provider,
      "classifier_model" => :classifier_model,
      "distill_provider" => :distill_provider,
      "distill_model" => :distill_model,
      "restrictive_repl" => :restrictive_repl,
      "goal" => :goal,
      "goal_status" => :goal_status,
      "goal_turns" => :goal_turns,
      "read_count" => :read_count,
      "unread" => :unread,
      "channel_owner" => :channel_owner,
      "subagent" => :subagent,
      "parent_id" => :parent_id,
      "handoff_predecessor_id" => :handoff_predecessor_id,
      "deleted" => :deleted,
      "project_root" => :project_root,
      "work_root" => :work_root,
      "lazy" => :lazy,
      "message_count" => :message_count,
      "preview" => :preview,
      "last_active_at" => :last_active_at
    }

    for {key, value} <- map, atom = keys[key], not is_nil(atom), into: %{}, do: {atom, value}
  end
end
