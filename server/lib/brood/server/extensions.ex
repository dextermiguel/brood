defmodule Brood.Server.Extensions do
  @moduledoc """
  Manages userland Elixir extensions (`*.ex` files) for Brood Agent.

  Harness-wide extensions live under `$BROOD_STATE_DIR/extensions/*.ex`.
  Project-local extensions live under `<project_root>/.agents/extensions/*.ex`
  and override same-name harness extensions.

  Built-in extensions from `priv/extensions/*.ex` are embedded at compile time
  and seeded into the harness extensions directory on boot when absent.
  """

  use GenServer
  require Logger

  alias Brood.Server.Paths

  @builtin_root Path.join([__DIR__, "..", "..", "..", "priv", "extensions"])
  @external_resource @builtin_root
  @builtin_sources Path.wildcard(Path.join(@builtin_root, "*.ex"))
  for source <- @builtin_sources, do: @external_resource(source)

  @builtins Map.new(@builtin_sources, fn source ->
              {Path.basename(source), File.read!(source)}
            end)

  @project_rel Path.join(".agents", "extensions")

  # --- Public API ---

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Absolute path to the harness-wide extensions directory."
  def harness_dir do
    Path.join(Paths.state_dir(), "extensions")
  end

  @doc "Absolute path to `<project_root>/.agents/extensions`."
  def project_dir(project_root) when is_binary(project_root) and project_root != "" do
    Path.join(project_root, @project_rel)
  end

  def project_dir(_), do: nil

  @doc "Returns the list of loaded extension entries."
  def list(opts \\ []) when is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    project_root = normalize_root(Keyword.get(opts, :project_root))
    GenServer.call(server, {:list, project_root})
  end

  @doc "Loads or reloads extensions from disk and returns `{:ok, entries}`."
  def load_all(opts \\ []) when is_list(opts) do
    reload(opts)
  end

  @doc "Reloads extensions from disk and returns `{:ok, entries}`."
  def reload(opts \\ []) when is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)
    project_root = normalize_root(Keyword.get(opts, :project_root))
    GenServer.call(server, {:reload, project_root}, 30_000)
  end

  @doc """
  Invokes a function on an extension module dynamically without creating a
  compile-time dependency from core server modules to userland extensions.
  """
  def invoke(mod, fun, args \\ [], default \\ {:error, :extension_not_loaded})
      when is_atom(mod) and is_atom(fun) and is_list(args) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) do
      apply(mod, fun, args)
    else
      default
    end
  end

  @doc "Compact list of healthy (`status == :ok`) extensions for prompt composition."
  def digest(opts \\ []) when is_list(opts) do
    opts
    |> list()
    |> Enum.filter(&(&1.status == :ok))
    |> Enum.map(fn entry ->
      %{
        name: entry.name,
        module: entry.module,
        description: entry.description,
        exports: entry.exports,
        scope: entry.scope
      }
    end)
  end

  @doc "Names and contents of built-in extensions compiled into the server."
  def builtins, do: @builtins

  @doc "Seeds missing built-in extension files into `dir`."
  def ensure_builtins(dir \\ harness_dir()) when is_binary(dir) do
    with :ok <- File.mkdir_p(dir) do
      Enum.each(@builtins, fn {filename, contents} ->
        dest = Path.join(dir, filename)

        if not File.regular?(dest) do
          case File.write(dest, contents) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning("could not seed built-in extension #{filename}: #{inspect(reason)}")
          end
        end
      end)

      :ok
    else
      {:error, reason} ->
        Logger.warning("could not create extensions dir #{dir}: #{inspect(reason)}")
        :ok
    end
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    harness = Keyword.get(opts, :harness_dir) || harness_dir()

    dynamic_supervisor =
      Keyword.get(opts, :dynamic_supervisor, Brood.Server.Extensions.DynamicSupervisor)

    seed_builtins? = Keyword.get(opts, :seed_builtins?, true)
    project_root = normalize_root(Keyword.get(opts, :project_root))

    if seed_builtins? do
      ensure_builtins(harness)
    end

    state = %{
      harness_dir: harness,
      dynamic_supervisor: dynamic_supervisor,
      seed_builtins?: seed_builtins?,
      entries: [],
      loaded_projects: MapSet.new()
    }

    state = do_reload(state, project_root)
    {:ok, state}
  end

  @impl true
  def handle_call({:list, project_root}, _from, state) do
    state = maybe_load_project(state, project_root)
    state = refresh_pids(state)
    {:reply, public_entries(state, project_root), state}
  end

  def handle_call({:reload, project_root}, _from, state) do
    state = do_reload(state, project_root)
    {:reply, {:ok, public_entries(state, project_root)}, state}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.entries, &unload_entry(&1, state.dynamic_supervisor))
    :ok
  end

  # --- Internal ---

  defp maybe_load_project(state, nil), do: state

  defp maybe_load_project(state, project_root) do
    if MapSet.member?(state.loaded_projects, project_root) do
      state
    else
      project_files = list_ex_files(project_dir(project_root))

      if project_files == [] do
        %{state | loaded_projects: MapSet.put(state.loaded_projects, project_root)}
      else
        project_basenames = MapSet.new(project_files, &Path.basename/1)

        {shadowed, kept} =
          Enum.split_with(state.entries, fn entry ->
            entry.scope == :harness and MapSet.member?(project_basenames, entry.basename)
          end)

        Enum.each(shadowed, &unload_entry(&1, state.dynamic_supervisor))

        new_entries =
          Enum.flat_map(project_files, fn path ->
            load_file(path, :project, project_root, state.dynamic_supervisor)
          end)

        # If a project extension with a different filename overrides a harness
        # extension by info().name, unload the shadowed harness entry too.
        project_names =
          new_entries
          |> Enum.map(& &1.name)
          |> MapSet.new()

        {name_shadowed, kept} =
          Enum.split_with(kept, fn entry ->
            entry.scope == :harness and MapSet.member?(project_names, entry.name)
          end)

        Enum.each(name_shadowed, &unload_entry(&1, state.dynamic_supervisor))

        %{
          state
          | entries: kept ++ new_entries,
            loaded_projects: MapSet.put(state.loaded_projects, project_root)
        }
      end
    end
  end

  defp do_reload(state, project_root) do
    Enum.each(state.entries, &unload_entry(&1, state.dynamic_supervisor))

    harness_files = list_ex_files(state.harness_dir)

    project_files =
      case project_root do
        nil -> []
        root -> list_ex_files(project_dir(root))
      end

    project_basenames = MapSet.new(project_files, &Path.basename/1)

    effective_harness_files =
      Enum.reject(harness_files, fn path ->
        MapSet.member?(project_basenames, Path.basename(path))
      end)

    harness_entries =
      Enum.flat_map(effective_harness_files, fn path ->
        load_file(path, :harness, nil, state.dynamic_supervisor)
      end)

    project_entries =
      Enum.flat_map(project_files, fn path ->
        load_file(path, :project, project_root, state.dynamic_supervisor)
      end)

    project_names =
      project_entries
      |> Enum.map(& &1.name)
      |> MapSet.new()

    {name_shadowed, kept_harness} =
      Enum.split_with(harness_entries, fn entry ->
        MapSet.member?(project_names, entry.name)
      end)

    Enum.each(name_shadowed, &unload_entry(&1, state.dynamic_supervisor))

    loaded_projects =
      case project_root do
        nil -> MapSet.new()
        root -> MapSet.new([root])
      end

    %{
      state
      | entries: kept_harness ++ project_entries,
        loaded_projects: loaded_projects
    }
  end

  defp list_ex_files(nil), do: []

  defp list_ex_files(dir) do
    if File.dir?(dir) do
      dir
      |> Path.join("*.ex")
      |> Path.wildcard()
      |> Enum.sort_by(&Path.basename/1)
    else
      []
    end
  end

  defp load_file(path, scope, project_root, dynamic_supervisor) do
    case compile_file_safely(path) do
      {:ok, compiled_modules} ->
        modules = Enum.map(compiled_modules, fn {mod, _bin} -> mod end)

        ext_modules =
          Enum.filter(modules, fn mod ->
            Code.ensure_loaded?(mod) and function_exported?(mod, :info, 0)
          end)

        case ext_modules do
          [] ->
            []

          [first | rest] ->
            first_entry =
              activate_module(first, modules, path, scope, project_root, dynamic_supervisor)

            rest_entries =
              Enum.map(rest, fn mod ->
                activate_module(mod, [], path, scope, project_root, dynamic_supervisor)
              end)

            [first_entry | rest_entries]
        end

      {:error, message} ->
        [
          %{
            name: Path.basename(path, ".ex"),
            module: nil,
            description: "",
            exports: [],
            path: path,
            scope: scope,
            project_root: project_root,
            basename: Path.basename(path),
            compiled_modules: [],
            start_module: nil,
            status: :error,
            error: message,
            pid: nil
          }
        ]
    end
  end

  defp compile_file_safely(path) do
    prev_conflict = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      {:ok, Code.compile_file(path)}
    rescue
      e in [
        CompileError,
        SyntaxError,
        TokenMissingError,
        ArgumentError,
        File.Error,
        Code.LoadError
      ] ->
        {:error, Exception.message(e)}

      e ->
        {:error, Exception.message(e)}
    catch
      kind, reason ->
        {:error, "#{kind}: #{inspect(reason)}"}
    after
      Code.put_compiler_option(:ignore_module_conflict, prev_conflict)
    end
  end

  defp activate_module(mod, compiled_modules, path, scope, project_root, dynamic_supervisor) do
    basename = Path.basename(path)

    with {:ok, info} <- fetch_info(mod),
         {:ok, pid, start_module} <- maybe_start_child(mod, dynamic_supervisor),
         :ok <- maybe_on_load(mod, pid, dynamic_supervisor) do
      %{
        name: info.name,
        module: mod,
        description: info.description,
        exports: info.exports,
        path: path,
        scope: scope,
        project_root: project_root,
        basename: basename,
        compiled_modules: compiled_modules,
        start_module: start_module,
        status: :ok,
        error: nil,
        pid: pid
      }
    else
      {:error, message} ->
        %{
          name: Path.basename(path, ".ex"),
          module: mod,
          description: "",
          exports: [],
          path: path,
          scope: scope,
          project_root: project_root,
          basename: basename,
          compiled_modules: compiled_modules,
          start_module: nil,
          status: :error,
          error: message,
          pid: nil
        }
    end
  end

  defp fetch_info(mod) do
    case mod.info() do
      %{name: name, description: desc} = info
      when is_binary(name) and name != "" and is_binary(desc) ->
        exports =
          case Map.get(info, :exports, []) do
            list when is_list(list) -> Enum.map(list, &to_string/1)
            _ -> []
          end

        {:ok, %{name: name, description: desc, exports: exports}}

      other ->
        {:error, "invalid info/0 return value: #{inspect(other)}"}
    end
  rescue
    e -> {:error, "info/0 failed: #{Exception.message(e)}"}
  catch
    kind, reason -> {:error, "info/0 failed: #{kind} #{inspect(reason)}"}
  end

  defp maybe_start_child(mod, dynamic_supervisor) do
    if function_exported?(mod, :child_spec, 1) do
      spec = mod.child_spec([])
      start_module = extract_start_module(spec, mod)

      case DynamicSupervisor.start_child(dynamic_supervisor, spec) do
        {:ok, pid} ->
          {:ok, pid, start_module}

        {:ok, pid, _info} ->
          {:ok, pid, start_module}

        {:error, {:already_started, pid}} ->
          {:ok, pid, start_module}

        {:error, reason} ->
          {:error, "child_spec failed to start: #{inspect(reason)}"}
      end
    else
      {:ok, nil, nil}
    end
  rescue
    e -> {:error, "child_spec/1 failed: #{Exception.message(e)}"}
  catch
    kind, reason -> {:error, "child_spec/1 failed: #{kind} #{inspect(reason)}"}
  end

  defp extract_start_module(%{start: {m, _f, _a}}, _fallback) when is_atom(m), do: m
  defp extract_start_module(_, fallback), do: fallback

  defp maybe_on_load(mod, pid, dynamic_supervisor) do
    if function_exported?(mod, :on_load, 0) do
      case mod.on_load() do
        :ok ->
          :ok

        {:error, reason} ->
          terminate_pid(pid, dynamic_supervisor)
          {:error, "on_load/0 returned error: #{inspect(reason)}"}

        other ->
          terminate_pid(pid, dynamic_supervisor)
          {:error, "on_load/0 returned unexpected value: #{inspect(other)}"}
      end
    else
      :ok
    end
  rescue
    e ->
      terminate_pid(pid, dynamic_supervisor)
      {:error, "on_load/0 raised: #{Exception.message(e)}"}
  catch
    kind, reason ->
      terminate_pid(pid, dynamic_supervisor)
      {:error, "on_load/0 failed: #{kind} #{inspect(reason)}"}
  end

  defp unload_entry(entry, dynamic_supervisor) do
    if entry.status == :ok and is_atom(entry.module) and Code.ensure_loaded?(entry.module) and
         function_exported?(entry.module, :on_unload, 0) do
      try do
        entry.module.on_unload()
      rescue
        e ->
          Logger.warning("extension #{entry.name} on_unload/0 raised: #{Exception.message(e)}")
      catch
        kind, reason ->
          Logger.warning("extension #{entry.name} on_unload/0 failed: #{kind} #{inspect(reason)}")
      end
    end

    live_pid = resolve_live_pid(entry, dynamic_supervisor)
    terminate_pid(live_pid, dynamic_supervisor)

    Enum.each(entry.compiled_modules, fn mod ->
      :code.soft_purge(mod)
      :code.delete(mod)
      :code.soft_purge(mod)
    end)

    :ok
  end

  defp terminate_pid(nil, _dynamic_supervisor), do: :ok

  defp terminate_pid(pid, dynamic_supervisor) when is_pid(pid) do
    if Process.alive?(pid) do
      DynamicSupervisor.terminate_child(dynamic_supervisor, pid)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp refresh_pids(state) do
    entries =
      Enum.map(state.entries, fn entry ->
        %{entry | pid: resolve_live_pid(entry, state.dynamic_supervisor)}
      end)

    %{state | entries: entries}
  end

  defp resolve_live_pid(%{pid: nil, start_module: nil}, _dynamic_supervisor), do: nil

  defp resolve_live_pid(%{pid: pid, start_module: start_module}, dynamic_supervisor) do
    cond do
      is_pid(pid) and Process.alive?(pid) ->
        pid

      is_atom(start_module) and not is_nil(start_module) ->
        find_child_pid(dynamic_supervisor, start_module)

      true ->
        nil
    end
  end

  defp find_child_pid(dynamic_supervisor, start_module) do
    dynamic_supervisor
    |> DynamicSupervisor.which_children()
    |> Enum.find_value(fn
      {_, child_pid, _, modules} when is_pid(child_pid) and is_list(modules) ->
        if start_module in modules and Process.alive?(child_pid), do: child_pid, else: nil

      _ ->
        nil
    end)
  catch
    :exit, _ -> nil
  end

  defp public_entries(state, project_root) do
    project_entries =
      case project_root do
        nil -> []
        root -> Enum.filter(state.entries, &(&1.scope == :project and &1.project_root == root))
      end

    project_basenames = MapSet.new(project_entries, & &1.basename)
    project_names = MapSet.new(project_entries, & &1.name)

    harness_entries =
      Enum.filter(state.entries, fn entry ->
        entry.scope == :harness and
          not MapSet.member?(project_basenames, entry.basename) and
          not MapSet.member?(project_names, entry.name)
      end)

    (harness_entries ++ project_entries)
    |> Enum.sort_by(&String.downcase(&1.name))
    |> Enum.map(fn entry ->
      %{
        name: entry.name,
        module: entry.module,
        description: entry.description,
        exports: entry.exports,
        path: entry.path,
        scope: entry.scope,
        status: entry.status,
        error: entry.error,
        pid: entry.pid
      }
    end)
  end

  defp normalize_root(root) when is_binary(root) do
    trimmed = String.trim(root)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_root(_), do: nil
end
