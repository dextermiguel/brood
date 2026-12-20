defmodule Brood.Server.AgentMetadata do
  @moduledoc false

  require Logger

  alias Brood.Server.AgentMetadata.Lock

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
  @valid_efforts ["low", "medium", "high", "xhigh", "max", "persistent"]

  @doc "Whether an effort level name is accepted by Brood Agent."
  def valid_effort?(effort), do: effort in @valid_efforts

  @doc "Validates an effort selection against the target `{provider, model}` pair."
  def validate_effort(provider, model, effort),
    do: do_validate_effort(provider, model, effort, true)

  @doc false
  def validate_effort_cached(provider, model, effort),
    do: do_validate_effort(provider, model, effort, false)

  defp do_validate_effort("codex", model, "persistent", allow_discover?)
       when is_binary(model) and model != "" do
    if allow_discover? do
      Brood.Server.Codex.validate_persistent_effort(model)
    else
      case Brood.Server.Codex.supported_efforts(model) do
        levels when is_list(levels) ->
          if "persistent" in levels do
            :ok
          else
            {:error,
             "Codex model #{model} does not advertise persistent mode support; choose an ordinary effort"}
          end

        nil ->
          if Brood.Server.Codex.discovered_models_loaded?() do
            {:error,
             "Codex model #{model} does not advertise persistent mode support; choose an ordinary effort"}
          else
            {:error,
             "Codex model catalog is unavailable; cannot verify persistent mode support for #{model}"}
          end
      end
    end
  end

  defp do_validate_effort(provider, model, "persistent", _allow_discover?) do
    target =
      cond do
        is_binary(provider) and provider != "" and is_binary(model) and model != "" ->
          "#{provider}/#{model}"

        is_binary(provider) and provider != "" ->
          provider

        true ->
          "this model"
      end

    {:error,
     "persistent effort is only supported on Codex models that advertise it (got #{target})"}
  end

  defp do_validate_effort(_provider, _model, effort, _allow_discover?) do
    if valid_effort?(effort), do: :ok, else: {:error, "invalid effort"}
  end

  @doc false
  def warm_codex_for_agent(id, changes) when is_binary(id) and is_map(changes) do
    if Map.get(changes, :effort) == "persistent" do
      provider = Map.get(changes, :provider) || load(id).provider
      maybe_warm_codex_catalog(changes, provider)
    else
      :ok
    end
  end

  defp maybe_warm_codex_catalog(%{effort: "persistent"} = changes, fallback_provider) do
    provider = Map.get(changes, :provider) || fallback_provider

    if provider == "codex" do
      _ = Brood.Server.Codex.ensure_discovered_models()
    end

    :ok
  end

  defp maybe_warm_codex_catalog(_changes, _fallback_provider), do: :ok

  defp validate_routing_change?(changes) do
    Map.has_key?(changes, :provider) or Map.has_key?(changes, :model) or
      Map.has_key?(changes, :effort)
  end

  defp maybe_validate_merged_effort(metadata, changes) do
    if validate_routing_change?(changes) do
      validate_effort_cached(metadata[:provider], metadata[:model], metadata[:effort])
    else
      :ok
    end
  end

  @context_limit_preferences "context_limit_by_model"
  @compact_ratio_key "compact_ratio"
  @legacy_compact_ratio_key "handoff_ratio"
  @default_compact_ratio 0.9
  @min_context_limit 8_000
  @max_context_limit 10_000_000
  @min_compact_ratio 0.50
  @max_compact_ratio 0.99

  @doc """
  Strictly reads and decodes an agent's persisted metadata without falling back
  to synthetic defaults or mutating disk.
  """
  def load_strict(id) when is_binary(id) do
    case read_raw(id) do
      {:ok, raw} ->
        {_atomized, migrated} = normalize_loaded(raw, id)
        {:ok, migrated}

      {:error, _} = error ->
        error
    end
  end

  def load(id) when is_binary(id) do
    case read_raw(id) do
      {:ok, raw} ->
        {atomized, migrated} = normalize_loaded(raw, id)

        if needs_load_migration?(atomized, migrated) do
          case maybe_persist_load_migration(id) do
            {:error, :lock_unavailable} -> migrated
            result -> result
          end
        else
          migrated
        end

      {:error, :enoent} ->
        fallback_metadata(id)

      {:error, reason} ->
        Logger.warning(
          "AgentMetadata.load/1 failed to read #{path(id)}: #{inspect(reason)}; returning fallback without writing"
        )

        fallback_metadata(id)
    end
  end

  # New agents start unnamed on purpose: a name is a routing signal, and the
  # agent must earn it by declaring its lane via Brood.identify/2 on its first turn.
  # A generated placeholder would read as meaningful in the registry when it
  # is not.
  def create(id, initial \\ %{}) when is_binary(id) and is_map(initial) do
    with_agent_lock(id, fn ->
      write_metadata(id, Map.merge(new_record(id), initial))
    end)
  end

  @doc """
  Creates metadata for `id` only when no file exists yet (`:enoent`),
  serialized under the per-agent lock. Returns `:ok` if the file already
  exists and decodes cleanly or was freshly created; returns `{:error, reason}`
  without overwriting if the existing file is corrupt or unreadable.
  """
  def create_if_missing(id, initial \\ %{}) when is_binary(id) and is_map(initial) do
    with_agent_lock(id, fn ->
      case read_raw(id) do
        {:ok, _stored} ->
          :ok

        {:error, :enoent} ->
          write_metadata(id, Map.merge(new_record(id), initial))

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata.create_if_missing/2 refused to overwrite #{path(id)} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  @doc "Formats an AgentMetadata error reason into a JSON-safe string."
  def format_error({:corrupt_metadata, id, reason}),
    do: "corrupt metadata for agent #{id}: #{format_error(reason)}"

  def format_error({:metadata_error, id, reason}),
    do: "metadata error for agent #{id}: #{format_error(reason)}"

  def format_error({:corrupt, {:invalid_id, _}}),
    do: "corrupt metadata: missing or mismatched agent id"

  def format_error({:corrupt, :not_a_map}),
    do: "corrupt metadata: expected a JSON object"

  def format_error({:corrupt, %Jason.DecodeError{} = error}),
    do: "corrupt metadata: #{Exception.message(error)}"

  def format_error({:corrupt, reason}),
    do: "corrupt metadata: #{inspect(reason)}"

  def format_error(reason) when is_binary(reason), do: reason

  def format_error(reason) when is_atom(reason) do
    formatted = reason |> :file.format_error() |> List.to_string()

    if String.starts_with?(formatted, "unknown POSIX error"),
      do: Atom.to_string(reason),
      else: formatted
  end

  def format_error(reason), do: inspect(reason)

  @doc """
  The agent's effective role: "agent" or "subagent". The subagent flag is
  the only distinction - a subagent owes its parent a report.
  """
  def role(metadata) when is_map(metadata) do
    if metadata[:subagent] == true, do: "subagent", else: "agent"
  end

  def role(id) when is_binary(id), do: role(load(id))

  def save(id, metadata) when is_binary(id) and is_map(metadata) do
    with_agent_lock(id, fn ->
      write_metadata(id, metadata)
    end)
  end

  defp strip_global_keys(metadata) when is_map(metadata) do
    Map.drop(metadata, @removed_public_keys ++ Enum.map(@removed_public_keys, &Atom.to_string/1))
  end

  def update(id, changes_or_fun, opts \\ [])

  def update(id, changes, opts) when is_binary(id) and is_map(changes) and is_list(opts) do
    if Keyword.get(opts, :discover?, true) do
      warm_codex_for_agent(id, changes)
    end

    update(id, fn _current -> changes end, opts)
  end

  def update(id, fun, _opts) when is_binary(id) and is_function(fun, 1) do
    with_agent_lock(id, fn ->
      case read_for_mutation(id) do
        {:ok, current, existed?} ->
          raw_changes = fun.(current)

          if not is_map(raw_changes) do
            {:error, :invalid_changes}
          else
            {changes, prefs} = prepare_update_changes(raw_changes)

            cond do
              map_size(changes) == 0 and prefs.context_limit == :absent and
                  prefs.compact_ratio == :absent ->
                :ok

              existed? and map_size(changes) == 0 ->
                persist_update_preferences(current, changes, prefs)

              true ->
                model_changed? =
                  Map.has_key?(changes, :provider) or Map.has_key?(changes, :model)

                metadata =
                  current
                  |> Map.merge(changes)
                  |> apply_fast_mode_default(model_changed?, changes)
                  |> apply_effort_default(model_changed?, changes)

                with :ok <- maybe_validate_merged_effort(metadata, changes) do
                  commit_metadata_and_preferences(
                    id,
                    current,
                    existed?,
                    metadata,
                    changes,
                    prefs
                  )
                end
            end
          end

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata.update/2 refused to overwrite #{path(id)} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  defp prepare_update_changes(changes) do
    changes =
      if Map.has_key?(changes, :description) and
           not Map.has_key?(changes, :description_from_template) do
        Map.put(changes, :description_from_template, false)
      else
        changes
      end

    {context_limit, changes} = Map.pop(changes, :context_limit, :absent)
    {compact_ratio, changes} = pop_compact_ratio(changes)
    {changes, %{context_limit: context_limit, compact_ratio: compact_ratio}}
  end

  defp has_preference_writes?(changes, prefs) do
    Map.has_key?(changes, :fast_mode) or
      Map.has_key?(changes, :effort) or
      prefs.context_limit != :absent or
      prefs.compact_ratio != :absent
  end

  defp commit_metadata_and_preferences(id, current, existed?, metadata, changes, prefs) do
    if has_preference_writes?(changes, prefs) do
      # Hold defaults_lock inside agent_lock (strict agent -> defaults order):
      # strictly validate defaults.json BEFORE writing metadata.json, then
      # write metadata.json first so a metadata write failure never leaves
      # defaults.json half-committed, and roll back metadata.json if saving
      # defaults.json fails unexpectedly.
      with_defaults_lock(fn ->
        case read_defaults_for_mutation() do
          {:ok, existing_defaults} ->
            updated_defaults =
              apply_update_preferences(existing_defaults, metadata, changes, prefs)

            with :ok <- write_metadata(id, metadata) do
              case save_defaults(updated_defaults) do
                :ok ->
                  :ok

                {:error, _} = error ->
                  if existed?, do: _ = write_metadata(id, current)
                  error
              end
            end

          {:error, _} = error ->
            error
        end
      end)
    else
      write_metadata(id, metadata)
    end
  end

  defp persist_update_preferences(metadata, changes, prefs) do
    if has_preference_writes?(changes, prefs) do
      update_defaults_file(&apply_update_preferences(&1, metadata, changes, prefs))
    else
      :ok
    end
  end

  defp apply_update_preferences(defaults, metadata, changes, prefs) do
    defaults
    |> maybe_put_fast_mode_preference(changes, metadata)
    |> maybe_put_effort_preference(changes, metadata)
    |> then(fn acc ->
      if prefs.context_limit != :absent,
        do:
          put_context_limit_preference(
            acc,
            metadata.provider,
            metadata.model,
            prefs.context_limit
          ),
        else: acc
    end)
    |> then(fn acc ->
      if prefs.compact_ratio != :absent,
        do: put_compact_ratio(acc, prefs.compact_ratio),
        else: acc
    end)
  end

  defp read_defaults_for_mutation do
    case read_defaults_strict() do
      {:ok, settings} ->
        {:ok, settings}

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} = error ->
        Logger.warning(
          "AgentMetadata refused to overwrite #{defaults_path()} after read error: #{inspect(reason)}"
        )

        error
    end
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
        maybe_warm_codex_catalog(allowed, defaults().provider)

        with_defaults_lock(fn ->
          case read_defaults_strict() do
            {:ok, existing} ->
              do_update_defaults(existing, allowed, existing)

            {:error, :enoent} ->
              do_update_defaults(%{}, allowed, nil)

            {:error, reason} ->
              Logger.warning(
                "AgentMetadata.update_defaults/1 refused to overwrite #{defaults_path()} after read error: #{inspect(reason)}"
              )

              {:error, reason}
          end
        end)
    end
  end

  def update_defaults(_), do: {:error, "invalid defaults"}

  defp do_update_defaults(_existing, %{effort: "persistent"}, _seed_source) do
    {:error, "persistent effort is per-agent only and cannot be saved as a global default"}
  end

  defp do_update_defaults(existing, allowed, seed_source) do
    current = defaults_from(seed_source)
    model_changed? = Map.has_key?(allowed, :provider) or Map.has_key?(allowed, :model)

    merged =
      current
      |> Map.merge(allowed)
      |> apply_effort_default(model_changed?, allowed)

    updated =
      existing
      |> Map.merge(stringify_seed(Map.take(merged, @seed_defaults)))
      |> maybe_put_effort_preference(allowed, merged)
      |> maybe_put_fast_mode_preference(allowed, merged)
      |> maybe_put_context_limit_preference(allowed, merged)
      |> maybe_put_compact_ratio(allowed)

    with :ok <- maybe_validate_merged_effort(merged, allowed),
         :ok <- save_defaults(updated) do
      {:ok, payload()}
    end
  end

  @doc "Whether new conversations are funneled to the durable orchestrator."
  def funnel? do
    defaults_file()["funnel"] == true
  end

  @doc "Elect or decline install-wide funneling of new conversations."
  def set_funnel(enabled) when is_boolean(enabled) do
    update_defaults_file(&Map.put(&1, "funnel", enabled))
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
  def pin_model(id, settings, opts \\ [])

  def pin_model(id, %{provider: provider, model: model} = settings, opts)
      when is_binary(id) and is_binary(provider) and is_binary(model) and is_list(opts) do
    if Keyword.get(opts, :discover?, true) do
      maybe_warm_codex_catalog(settings, provider)
    end

    with_agent_lock(id, fn ->
      case read_for_mutation(id) do
        {:ok, current, _existed?} ->
          metadata =
            current
            |> Map.merge(settings)
            |> apply_fast_mode_default(true, settings)
            |> apply_effort_default(true, settings)

          with :ok <-
                 validate_effort_cached(metadata[:provider], metadata[:model], metadata[:effort]) do
            write_metadata(id, metadata)
          end

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata.pin_model/2 refused to overwrite #{path(id)} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  def pin_model(id, %{effort: effort} = settings, opts)
      when is_binary(id) and is_binary(effort) and not is_map_key(settings, :provider) and
             not is_map_key(settings, :model) and is_list(opts) do
    if Keyword.get(opts, :discover?, true) do
      warm_codex_for_agent(id, settings)
    end

    with_agent_lock(id, fn ->
      case read_for_mutation(id) do
        {:ok, current, _existed?} ->
          with :ok <- validate_effort_cached(current[:provider], current[:model], effort) do
            write_metadata(id, Map.put(current, :effort, effort))
          end

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata.pin_model/2 refused to overwrite #{path(id)} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  @doc "Whether this agent has a finalized turn the terminal user has not opened."
  def unread(id) when is_binary(id), do: unread(load(id))

  def unread(metadata) when is_map(metadata),
    do: if(metadata[:unread] == true, do: 1, else: 0)

  @doc "Clear the per-agent unread state when its transcript is opened."
  def mark_read(id), do: update(id, %{unread: false})

  @doc "Legacy metadata predates per-agent unread state and therefore starts read."
  def ensure_read_marker(id) when is_binary(id) do
    with_agent_lock(id, fn ->
      case read_raw(id) do
        {:ok, stored} ->
          if Map.has_key?(stored, "unread") do
            :ok
          else
            {_atomized, current} = normalize_loaded(stored, id)
            write_metadata(id, Map.put(current, :unread, false))
          end

        {:error, :enoent} ->
          :ok

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata.ensure_read_marker/1 skipped #{path(id)} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  @doc """
  Legacy metadata predates directory scoping. Those agents carried no concrete
  scope (a missing key or an explicit nil), so on load they self-heal to the
  daemon's resolved project root - the same root every fresh agent now persists
  at creation - keeping project-scope isolation a plain equality on concrete
  roots with no permissive nil.
  """
  def ensure_project_root_marker(id) when is_binary(id) do
    with_agent_lock(id, fn ->
      case read_raw(id) do
        {:ok, stored} ->
          if is_binary(stored["project_root"]) and stored["project_root"] != "" do
            :ok
          else
            {_atomized, current} = normalize_loaded(stored, id)

            write_metadata(
              id,
              Map.put(current, :project_root, Brood.Server.Paths.project_root())
            )
          end

        {:error, :enoent} ->
          :ok

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata.ensure_project_root_marker/1 skipped #{path(id)} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  def defaults do
    case read_defaults() do
      {:ok, metadata} -> defaults_from(metadata)
      :error -> defaults_from(nil)
    end
  end

  defp defaults_from(nil) do
    settings = environment_defaults()

    settings
    |> Map.put(:effort, effective_effort(settings))
    |> Map.put(:fast_mode, effective_fast_mode(settings))
    |> migrate_permission_mode(settings)
  end

  defp defaults_from(metadata) when is_map(metadata) do
    settings = Map.merge(@defaults, Map.take(atomize(metadata), @seed_defaults))

    effort =
      if settings[:effort] == "persistent", do: "persistent", else: effective_effort(settings)

    settings
    |> Map.put(:effort, effort)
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
              {:ok, effort} when effort in @valid_efforts and effort != "persistent" -> effort
              _ -> nil
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp put_effort_preference(defaults, _metadata, "persistent"), do: defaults

  defp put_effort_preference(defaults, metadata, effort) do
    preferences = Map.get(defaults, @effort_preferences, %{})
    preferences = if is_map(preferences), do: preferences, else: %{}

    Map.put(
      defaults,
      @effort_preferences,
      Map.put(preferences, model_key(metadata.provider, metadata.model), effort)
    )
  end

  defp maybe_put_effort_preference(defaults, allowed, merged) do
    # Only an explicit effort choice records a per-model preference. A bare
    # model default change must not clobber a previously remembered effort.
    if Map.has_key?(allowed, :effort),
      do: put_effort_preference(defaults, merged, merged.effort),
      else: defaults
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

  defp put_fast_mode_preference(defaults, metadata, fast_mode) do
    preferences = Map.get(defaults, @fast_mode_preferences, %{})
    preferences = if is_map(preferences), do: preferences, else: %{}

    Map.put(
      defaults,
      @fast_mode_preferences,
      Map.put(preferences, model_key(metadata.provider, metadata.model), fast_mode)
    )
  end

  defp maybe_put_fast_mode_preference(defaults, allowed, merged) do
    if Map.has_key?(allowed, :fast_mode),
      do: put_fast_mode_preference(defaults, merged, merged.fast_mode),
      else: defaults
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
        with :ok <- save_context_limit_preference(provider, model, limit) do
          {:ok,
           %{
             provider: provider,
             model: model,
             context_limit: context_limit(provider, model),
             catalog_context_limit: Brood.Server.Provider.Router.context_limit(provider, model)
           }}
        end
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
                _ =
                  update_defaults_file(fn current ->
                    case coerce_compact_ratio(Map.get(current, @compact_ratio_key)) do
                      {:ok, _} ->
                        current

                      :error ->
                        case coerce_compact_ratio(Map.get(current, @legacy_compact_ratio_key)) do
                          {:ok, legacy_ratio} ->
                            current
                            |> Map.delete(@legacy_compact_ratio_key)
                            |> Map.put(@compact_ratio_key, legacy_ratio)

                          :error ->
                            current
                        end
                    end
                  end)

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

  defp save_context_limit_preference(provider, model, nil)
       when is_binary(provider) and is_binary(model) do
    update_defaults_file(&put_context_limit_preference(&1, provider, model, nil))
  end

  defp save_context_limit_preference(provider, model, value)
       when is_binary(provider) and is_binary(model) do
    case coerce_context_limit(value) do
      {:ok, limit} ->
        update_defaults_file(&put_context_limit_preference(&1, provider, model, limit))

      :error ->
        :ok
    end
  end

  defp put_context_limit_preference(defaults, provider, model, nil) do
    preferences = Map.get(defaults, @context_limit_preferences, %{})
    preferences = if is_map(preferences), do: preferences, else: %{}
    key = model_key(provider, model)

    Map.put(defaults, @context_limit_preferences, Map.delete(preferences, key))
  end

  defp put_context_limit_preference(defaults, provider, model, value) do
    case coerce_context_limit(value) do
      {:ok, limit} ->
        preferences = Map.get(defaults, @context_limit_preferences, %{})
        preferences = if is_map(preferences), do: preferences, else: %{}

        Map.put(
          defaults,
          @context_limit_preferences,
          Map.put(preferences, model_key(provider, model), limit)
        )

      :error ->
        defaults
    end
  end

  defp maybe_put_context_limit_preference(defaults, allowed, merged) do
    if Map.has_key?(allowed, :context_limit),
      do:
        put_context_limit_preference(
          defaults,
          merged.provider,
          merged.model,
          allowed.context_limit
        ),
      else: defaults
  end

  defp put_compact_ratio(defaults, nil) do
    defaults
    |> Map.delete(@compact_ratio_key)
    |> Map.delete(@legacy_compact_ratio_key)
  end

  defp put_compact_ratio(defaults, value) do
    case coerce_compact_ratio(value) do
      {:ok, ratio} ->
        defaults
        |> Map.delete(@legacy_compact_ratio_key)
        |> Map.put(@compact_ratio_key, ratio)

      :error ->
        defaults
    end
  end

  defp maybe_put_compact_ratio(defaults, allowed) do
    if Map.has_key?(allowed, :compact_ratio),
      do: put_compact_ratio(defaults, allowed.compact_ratio),
      else: defaults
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

    effort_ok = is_nil(effort) or valid_effort?(effort)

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

  defp read_raw(id) do
    case read_json_map(path(id)) do
      {:ok, raw} ->
        case Map.get(raw, "id") do
          ^id -> {:ok, raw}
          invalid -> {:error, {:corrupt, {:invalid_id, invalid}}}
        end

      {:error, _} = error ->
        error
    end
  end

  defp read_for_mutation(id) do
    case read_raw(id) do
      {:ok, raw} ->
        {_atomized, migrated} = normalize_loaded(raw, id)
        {:ok, migrated, true}

      {:error, :enoent} ->
        {:ok, new_record(id), false}

      {:error, _} = error ->
        error
    end
  end

  defp normalize_loaded(raw, id) when is_map(raw) do
    atomized = atomize(raw) |> strip_global_keys()

    migrated =
      defaults()
      |> Map.merge(atomized)
      |> Map.put_new(:id, id)
      |> Map.put_new(:name, "")
      |> migrate_permission_mode(atomized)
      |> migrate_antigravity_model(atomized)
      |> Map.update(:allow_outside_workdir, false, &(&1 == true))
      |> Map.update(:orchestrator, false, &(&1 == true))

    {atomized, migrated}
  end

  defp needs_load_migration?(atomized, migrated) do
    migrated.permission_mode != atomized[:permission_mode] or
      migrated.model != atomized[:model] or
      Map.has_key?(atomized, :restrictive_repl)
  end

  defp maybe_persist_load_migration(id) do
    with_agent_lock(id, fn ->
      case read_raw(id) do
        {:ok, raw} ->
          {atomized, migrated} = normalize_loaded(raw, id)

          if needs_load_migration?(atomized, migrated) do
            case write_metadata(id, migrated) do
              :ok ->
                migrated

              {:error, reason} ->
                Logger.warning(
                  "AgentMetadata.load/1 failed to persist migration for #{id}: #{inspect(reason)}"
                )

                migrated
            end
          else
            migrated
          end

        {:error, :enoent} ->
          fallback_metadata(id)

        {:error, reason} ->
          Logger.warning(
            "AgentMetadata.load/1 skipped migration for #{id} after read error: #{inspect(reason)}"
          )

          fallback_metadata(id)
      end
    end)
  end

  defp new_record(id) do
    defaults()
    |> Map.merge(%{
      id: id,
      name: "",
      created_at: DateTime.utc_now() |> DateTime.to_iso8601()
    })
  end

  defp fallback_metadata(id) do
    defaults() |> Map.put(:id, id) |> Map.put(:name, id)
  end

  defp write_metadata(id, metadata) do
    metadata =
      metadata
      |> strip_global_keys()
      |> ensure_persisted_id(id)

    atomic_write(path(id), Jason.encode!(metadata) <> "\n")
  end

  defp ensure_persisted_id(metadata, id) do
    metadata
    |> Map.delete("id")
    |> Map.put(:id, id)
  end

  @doc """
  Serializes `fun` under the per-agent FIFO metadata lock.

  Used by `ConversationStore` so roster-affecting journal appends and their
  corresponding `metadata.json` count/preview updates execute in the same
  serialized order.
  """
  def with_agent_lock(id, fun) when is_binary(id) and is_function(fun, 0) do
    with_lock({__MODULE__, Path.expand(root()), id}, fun)
  end

  defp with_defaults_lock(fun) when is_function(fun, 0) do
    with_lock({__MODULE__, Path.expand(root()), :defaults}, fun)
  end

  defp with_lock(lock_key, fun) do
    Lock.with_lock(lock_key, fun)
  end

  defp atomic_write(destination, content) do
    dir = Path.dirname(destination)
    target_mode = existing_file_mode(destination) || 0o600

    with :ok <- File.mkdir_p(dir),
         {:ok, tmp} <- write_exclusive_temp(destination, content, target_mode),
         :ok <- rename_temp(tmp, destination) do
      :ok
    end
  end

  defp existing_file_mode(file_path) do
    case File.stat(file_path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o7777)
      _ -> nil
    end
  end

  defp write_exclusive_temp(destination, content, mode) do
    tmp =
      "#{destination}.tmp.#{System.pid()}.#{System.unique_integer([:positive, :monotonic])}"

    case :file.open(tmp, [:write, :binary, :exclusive]) do
      {:ok, io} ->
        # Apply restrictive permissions BEFORE writing any JSON contents.
        result =
          with :ok <- File.chmod(tmp, mode),
               :ok <- :file.write(io, content) do
            :ok
          end

        close_result = :file.close(io)

        case {result, close_result} do
          {:ok, :ok} ->
            {:ok, tmp}

          {{:error, _} = error, _} ->
            File.rm(tmp)
            error

          {:ok, {:error, _} = error} ->
            File.rm(tmp)
            error
        end

      {:error, _} = error ->
        error
    end
  end

  defp rename_temp(tmp, destination) do
    case File.rename(tmp, destination) do
      :ok ->
        :ok

      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  defp read_json_map(file_path) do
    case File.read(file_path) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, data} when is_map(data) -> {:ok, data}
          {:ok, _non_map} -> {:error, {:corrupt, :not_a_map}}
          {:error, reason} -> {:error, {:corrupt, reason}}
        end

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp defaults_file do
    case read_defaults() do
      {:ok, settings} -> settings
      :error -> %{}
    end
  end

  defp read_defaults do
    case read_defaults_strict() do
      {:ok, metadata} -> {:ok, metadata}
      {:error, _} -> :error
    end
  end

  defp read_defaults_strict do
    read_json_map(defaults_path())
  end

  defp update_defaults_file(fun) when is_function(fun, 1) do
    with_defaults_lock(fn ->
      case read_defaults_strict() do
        {:ok, settings} ->
          save_defaults(fun.(settings))

        {:error, :enoent} ->
          save_defaults(fun.(%{}))

        {:error, reason} = error ->
          Logger.warning(
            "AgentMetadata refused to overwrite #{defaults_path()} after read error: #{inspect(reason)}"
          )

          error
      end
    end)
  end

  defp save_defaults(settings) do
    settings = Map.drop(settings, Enum.map(@removed_public_keys, &Atom.to_string/1))
    atomic_write(defaults_path(), Jason.encode!(settings) <> "\n")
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
