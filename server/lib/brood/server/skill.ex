defmodule Brood.Server.Skill do
  require Logger

  @moduledoc """
  The skills registry: reusable procedures stored as plain files.

  Harness-wide skills live under `$BROOD_STATE_DIR/skills/<name>/SKILL.md`.
  Project skills live under `<project_root>/.agents/skills/<name>/SKILL.md`
  and win on name collision so a repo can override a harness procedure.

  Agents and the daemon both author skills with ordinary filesystem writes.
  This module is the small pure surface for pathing, validation, backup, and
  the bounded registry rendered into prompts — not a MemoryStore.
  """

  @description_limit 120
  @max_bytes 12_288
  @name_re ~r/^[a-z0-9][a-z0-9\-_]*$/
  @usage_file "usage.json"

  # Built-in skills ship inside the compiled server and are seeded into the
  # registry on boot when absent. Contents are embedded at compile time so
  # packaged releases need no priv directory at runtime. Track the directory
  # as well as known files so adding a new built-in invalidates incremental builds.
  @builtin_root Path.join([__DIR__, "..", "..", "..", "priv", "skills"])
  @external_resource @builtin_root
  @builtin_sources Path.wildcard(Path.join(@builtin_root, "*/SKILL.md"))
  for source <- @builtin_sources, do: @external_resource(source)

  @builtins Map.new(@builtin_sources, fn source ->
              {source |> Path.dirname() |> Path.basename(), File.read!(source)}
            end)

  @project_rel Path.join(".agents", "skills")

  def root do
    state_dir = Brood.Server.Paths.state_dir()
    Path.join(state_dir, "skills")
  end

  @doc "Absolute `.agents/skills` directory for this agent’s project."
  def project_dir(agent_id \\ nil) do
    Path.join(Brood.Server.Paths.agent_project_root(agent_id), @project_rel)
  end

  def ensure, do: File.mkdir_p(root())

  @doc "Names and contents of the skills compiled into the server."
  def builtins, do: @builtins

  @doc """
  Seed built-in skills into the registry when absent.

  A skill directory that already has a SKILL.md is never touched, so user
  edits (or deliberate stubs) always win over the shipped copy. Individual
  failures are reported but never raise: seeding must not block boot.
  """
  def ensure_builtins(root \\ root()) do
    Enum.each(@builtins, fn {name, contents} ->
      if not File.regular?(path(name, root)) do
        case write(name, contents, root) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("could not seed built-in skill #{name}: #{inspect(reason)}")
        end
      end
    end)

    :ok
  end

  def max_bytes, do: @max_bytes

  @doc "True when name is a slug-safe skill id with no path separators."
  def valid_name?(name) when is_binary(name) do
    name != "" and String.length(name) <= 64 and Regex.match?(@name_re, name) and
      not String.contains?(name, "..")
  end

  def valid_name?(_), do: false

  @doc "Lowercase and replace unsafe runs so a rough title becomes a slug."
  def normalize_name(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\-_]+/u, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
    |> String.slice(0, 64)
  end

  def normalize_name(_), do: ""

  @doc "Absolute path to skills/<name>/SKILL.md under root (or a given root)."
  def path(name, root \\ root())

  def path(name, root) when is_binary(name) and is_binary(root) do
    Path.join([root, name, "SKILL.md"])
  end

  def read(name, root \\ root()) do
    with true <- valid_name?(name),
         path = path(name, root),
         true <- safe_path?(path, root),
         {:ok, contents} <- File.read(path) do
      {:ok, contents}
    else
      false -> {:error, :invalid_name}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Load a skill through the harness and durably increment its usage counters."
  def load(name, agent_id, root \\ root()) do
    with {:ok, contents} <- read(name, root),
         :ok <- record_load(name, agent_id, root) do
      {:ok, contents}
    end
  end

  @doc """
  Write a skill file after validating name and contents. Existing files are
  copied to SKILL.md.bak first. Rejects empty bodies, oversize files, and
  path traversal.
  """
  def write(name, contents, root \\ root())

  def write(name, contents, root) when is_binary(name) and is_binary(contents) do
    with :ok <- validate_name(name),
         :ok <- validate_contents(contents),
         path = path(name, root),
         true <- safe_path?(path, root),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- maybe_backup(path),
         :ok <- File.write(path, contents) do
      {:ok, %{name: name, path: path, description: description_of(contents)}}
    else
      false -> {:error, :path_traversal}
      {:error, reason} -> {:error, reason}
    end
  end

  def write(_, _, _), do: {:error, :invalid}

  @doc "Remove a skill directory under root after name/path checks."
  def remove(name, root \\ root()) do
    with :ok <- validate_name(name),
         dir = Path.join(root, name),
         true <- safe_path?(Path.join(dir, "SKILL.md"), root) do
      case File.rm_rf(dir) do
        {:ok, _} -> :ok
        {:error, reason, _path} -> {:error, reason}
      end
    else
      false -> {:error, :path_traversal}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Replace an obsolete skill with a short stub that points at the canonical
  skill, keeping the name discoverable without duplicating procedure text.
  """
  def stub(name, canonical, root \\ root()) when is_binary(name) and is_binary(canonical) do
    body =
      "description: Merged into #{canonical}\n" <>
        "# merged\n\n" <>
        "This skill was consolidated into `#{canonical}`. Read that SKILL.md instead.\n"

    write(name, body, root)
  end

  def index(root \\ root()) do
    case File.ls(root) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.map(&%{name: &1, path: Path.join([root, &1, "SKILL.md"])})
        |> Enum.filter(&File.regular?(&1.path))
        |> Enum.map(fn skill ->
          usage = usage(skill.name, root)

          skill
          |> Map.put(:description, description(skill.path))
          |> Map.put(:loads, usage.loads)
          |> Map.put(:last_loaded_at, usage.last_loaded_at)
        end)

      _ ->
        []
    end
  end

  @doc "Merged registry: project .agents/skills first, then harness skills."
  def index_for(agent_id) do
    merge_indexes(
      Enum.map(index(project_dir(agent_id)), &Map.put(&1, :scope, "project")),
      Enum.map(index(root()), &Map.put(&1, :scope, "global"))
    )
  end

  @doc "Project entries first; a project name hides the harness copy."
  def merge_indexes(project, global) when is_list(project) and is_list(global) do
    hidden = MapSet.new(project, & &1.name)
    project ++ Enum.reject(global, &MapSet.member?(hidden, &1.name))
  end

  @doc "Load preferring the in-repo copy. Project loads do not write usage.json."
  def load_for(name, agent_id) do
    case load_with_meta_for(name, agent_id) do
      {:ok, %{contents: contents}} -> {:ok, contents}
      error -> error
    end
  end

  @doc "Load a skill with its resolved path, directory, and scope (:project or :global)."
  def load_with_meta_for(name, agent_id) do
    project = project_dir(agent_id)

    if valid_name?(name) and File.regular?(path(name, project)) do
      skill_path = path(name, project)

      with {:ok, contents} <- read(name, project) do
        {:ok,
         %{
           name: name,
           scope: :project,
           path: skill_path,
           dir: Path.dirname(skill_path),
           contents: contents
         }}
      end
    else
      global_root = root()
      skill_path = path(name, global_root)

      with {:ok, contents} <- load(name, agent_id, global_root) do
        {:ok,
         %{
           name: name,
           scope: :global,
           path: skill_path,
           dir: Path.dirname(skill_path),
           contents: contents
         }}
      end
    end
  end

  def validate_name(name) do
    if valid_name?(name), do: :ok, else: {:error, :invalid_name}
  end

  def usage(name, root \\ root()) do
    path = Path.join([root, name, @usage_file])

    with true <- valid_name?(name),
         true <- safe_path?(path, root),
         {:ok, encoded} <- File.read(path),
         {:ok, decoded} <- Jason.decode(encoded) do
      %{
        loads: decoded["loads"] || 0,
        last_loaded_at: decoded["last_loaded_at"],
        by_agent: decoded["by_agent"] || %{}
      }
    else
      _ -> %{loads: 0, last_loaded_at: nil, by_agent: %{}}
    end
  end

  def validate_contents(contents) when is_binary(contents) do
    cond do
      String.trim(contents) == "" -> {:error, :empty}
      byte_size(contents) > @max_bytes -> {:error, :too_long}
      true -> :ok
    end
  end

  def validate_contents(_), do: {:error, :invalid}

  defp maybe_backup(path) do
    if File.regular?(path) do
      File.cp(path, path <> ".bak")
    else
      :ok
    end
  end

  defp record_load(name, agent_id, root) do
    path = Path.join([root, name, @usage_file])

    if safe_path?(path, root) do
      :global.trans({__MODULE__, Path.expand(path)}, fn ->
        current = usage(name, root)
        loader = if is_binary(agent_id) and agent_id != "", do: agent_id, else: "harness"

        updated = %{
          "loads" => current.loads + 1,
          "last_loaded_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "by_agent" => Map.update(current.by_agent, loader, 1, &(&1 + 1))
        }

        temp = path <> ".tmp-#{System.unique_integer([:positive])}"

        with :ok <- File.write(temp, Jason.encode!(updated)),
             :ok <- File.rename(temp, path) do
          :ok
        else
          {:error, reason} ->
            File.rm(temp)
            {:error, reason}
        end
      end)
    else
      {:error, :path_traversal}
    end
  end

  defp safe_path?(path, root) do
    abs_path = Path.expand(path)
    abs_root = Path.expand(root)
    String.starts_with?(abs_path, abs_root <> "/") or abs_path == abs_root
  end

  defp description(path) do
    case File.read(path) do
      {:ok, contents} -> description_of(contents)
      _ -> ""
    end
  end

  defp description_of(contents) do
    lines = contents |> String.split("\n") |> Enum.map(&String.trim/1)

    described =
      Enum.find_value(lines, fn
        "description:" <> rest -> String.trim(rest)
        _ -> nil
      end) || Enum.find(lines, &(&1 != "" and not String.starts_with?(&1, "#"))) || ""

    truncate(described)
  end

  defp truncate(text) do
    if String.length(text) > @description_limit,
      do: String.slice(text, 0, @description_limit) <> "…",
      else: text
  end
end
