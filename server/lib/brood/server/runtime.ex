defmodule Brood.Server.Runtime do
  @moduledoc """
  Eval-adjacent Brood operations that belong with the project runtime:
  identity, bindings, targeted edits, and file evaluation against the live
  REPL session.

  Host operations (send, spawn, credentials, conversation) stay on `Brood`.
  """

  alias Brood.Server.{
    ControlledWrite,
    Paths,
    Permission,
    ProjectFiles,
    ReplBindings,
    ReplDiagnostics,
    ReplFailure,
    WorkdirGate
  }

  alias Brood.Server.Evaluator.Engine

  def whoami, do: Process.get(:brood_agent_id)

  def bindings, do: ReplBindings.digest(Process.get(:brood_repl_binding, []))

  def read(path) when is_binary(path) do
    root = Paths.agent_project_root(whoami())

    with {:ok, relative_path} <- project_relative_path(path, root) do
      ProjectFiles.read(root, relative_path)
    end
  end

  @doc false
  def warm_reads(paths) when is_list(paths) do
    root = Paths.agent_project_root(whoami())

    rel_paths =
      Enum.flat_map(paths, fn
        path when is_binary(path) ->
          case project_relative_path(path, root) do
            {:ok, rel} -> [rel]
            _ -> []
          end

        _ ->
          []
      end)

    if rel_paths != [] do
      ProjectFiles.warm_read_cache(root, rel_paths)
    end

    :ok
  end

  defp project_relative_path(path, root) when is_binary(root) and root != "" do
    expanded = Path.expand(path, root)

    if WorkdirGate.inside?(expanded, root) do
      {:ok, Path.relative_to(expanded, root)}
    else
      {:error, :path_outside_project}
    end
  end

  defp project_relative_path(_path, _root), do: {:error, :no_project_scope}

  def edit(path, needle, replacement, opts \\ [])
      when is_binary(path) and is_binary(needle) and is_binary(replacement) and is_list(opts) do
    global? = Keyword.get(opts, :global, false)

    with {:ok, path} <- resolve_edit_path(path),
         {:ok, source} <- File.read(path) do
      occurrences = length(String.split(source, needle)) - 1

      cond do
        occurrences == 0 ->
          {:error, :needle_not_found}

        occurrences > 1 and not global? ->
          {:error, {:ambiguous_needle, occurrences}}

        needle == replacement ->
          {:error, :no_change}

        true ->
          updated = String.replace(source, needle, replacement, global: global?)
          ControlledWrite.record_preimage(path, follow_leaf: true, known_bytes: source)

          case File.write(path, updated) do
            :ok -> {:ok, %{path: path, replaced: if(global?, do: occurrences, else: 1)}}
            error -> error
          end
      end
    end
  end

  def eval_file(path) when is_binary(path) do
    agent_id = whoami()
    path = Path.expand(path, Paths.agent_project_root())

    with {:ok, source} <- File.read(path),
         :ok <- authorize_eval_file(source) do
      evaluate_source(agent_id, path, source)
    end
  end

  # Attached agents edit the worktree, never the checkout they were spawned
  # from. Relative paths expand against work_root; a checkout-absolute path
  # is rewritten to the same relative file under the worktree. Anything else
  # is refused.
  defp resolve_edit_path(path) do
    agent_id = whoami()
    work = Paths.agent_project_root(agent_id)
    expanded = Path.expand(path, work)

    cond do
      not WorkdirGate.attached?(agent_id) ->
        {:ok, expanded}

      WorkdirGate.inside?(expanded, work) ->
        {:ok, expanded}

      WorkdirGate.inside?(expanded, Paths.agent_scope_root(agent_id)) ->
        {:ok, join_under(work, relative_to_root(expanded, Paths.agent_scope_root(agent_id)))}

      true ->
        {:error, :outside_workdir}
    end
  end

  defp relative_to_root(path, root) do
    norm_path = Paths.normalize_root(path)
    norm_root = Paths.normalize_root(root)

    cond do
      norm_path == norm_root ->
        "."

      is_binary(norm_path) and is_binary(norm_root) and
          String.starts_with?(norm_path, norm_root <> "/") ->
        String.replace_prefix(norm_path, norm_root <> "/", "")

      true ->
        path
    end
  end

  defp join_under(root, "."), do: root
  defp join_under(root, rel), do: Path.join(root, rel)

  # A file's contents never went through this session's permission gate, so
  # they are authorized under the live mode before they run.
  defp authorize_eval_file(source) do
    case Process.get(:brood_repl_permission) do
      nil ->
        :ok

      %{mode: mode} = permission ->
        options =
          [agent_id: whoami()]
          |> then(
            &if permission.request,
              do: [{:request, permission.request} | &1],
              else: &1
          )

        case Permission.authorize(source, mode, options) do
          {:allow, _reason} -> :ok
          {:deny, kind, reason} -> {:error, {:denied, "eval_file denied (#{kind}): " <> reason}}
        end
    end
  end

  # Runs inside the REPL worker process: the session context stashed by
  # AgentRepl is used so the file evaluates exactly as a fresh eval would,
  # and the resulting bindings are handed back through the eval_file session
  # for the REPL to keep. A second eval_file in the same eval continues from
  # the first one's session.
  defp evaluate_source(agent_id, path, source) do
    {binding, env, declarations} =
      case Process.get(:brood_repl_eval_file_session) do
        nil ->
          {Process.get(:brood_repl_binding, []),
           Process.get(:brood_repl_env) || Code.env_for_eval(file: "brood_agent_repl"), []}

        session ->
          {session.binding, session.env, session.declarations}
      end

    case Engine.run(source, binding, env) do
      {:ok, value, new_binding, new_env, new_declarations, _diagnostics} ->
        Process.put(:brood_repl_eval_file_session, %{
          binding: new_binding,
          env: new_env,
          declarations: declarations ++ new_declarations
        })

        # Only this agent's own saved failures are consumed, and only once
        # the source has actually run: ordinary project files are never
        # removed.
        if ReplFailure.own_failure?(agent_id, path), do: ReplFailure.consume(path)
        value

      {:error, _kind, message, diagnostics, stacktrace} ->
        annotated = ReplDiagnostics.annotate(source, message, diagnostics)

        # The source is already on disk at `path`, unchanged and still
        # readable, so nothing is re-persisted: fix that file and evaluate it
        # again. Suppressing the outer call's own failure record keeps the
        # broken script at the head of Brood.repl_failures/1.
        Process.put(:brood_repl_source_retained, true)

        reraise RuntimeError.exception("eval_file of #{path} failed: " <> annotated),
                stacktrace
    end
  end
end
