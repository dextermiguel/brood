defmodule Brood.Server.AgentRepl do
  @moduledoc """
  A stateful, supervised Elixir evaluation session owned by one conversation.

  It is deliberately not an IEx shell. Callers receive captured evaluation results
  through this process, which gives the runtime a lifecycle and a future policy
  boundary for model-facing REPL tools.
  """

  use GenServer

  require Logger

  alias Brood.Server.{
    AgentMetadata,
    BackgroundJobs,
    DangerClassifier,
    Paths,
    Permission,
    ReplBindings,
    ReplCheckpoint,
    ReplDiagnostics,
    ReplFailure,
    Skill,
    Soul,
    Spill,
    WorktreeLock
  }

  alias Brood.Server.Evaluator.Engine

  @eval_timeout :infinity
  @max_output_chars 65_536

  def start_link(options \\ []) do
    case Keyword.get(options, :name) do
      nil -> GenServer.start_link(__MODULE__, options)
      name -> GenServer.start_link(__MODULE__, options, name: name)
    end
  end

  # The caller waits indefinitely by default. Evaluation cancellation is tied to
  # the inference caller, and callers may still opt into a finite eval timeout. A
  # separate finite GenServer timeout would abandon live work and wedge the REPL.
  # on_output receives incremental captured IO while the eval runs, so the
  # harness can show live progress instead of a silent black box.
  def eval(server, source) when is_binary(source),
    do: eval(server, source, fn _chunk -> :ok end, [])

  def eval(server, source, on_output) when is_binary(source) and is_function(on_output, 1),
    do: eval(server, source, on_output, [])

  def eval(server, source, on_output, options)
      when is_binary(source) and is_function(on_output, 1) and is_list(options),
      do: GenServer.call(server, {:eval, source, on_output, options}, :infinity)

  @doc """
  Runs authorization concurrently over every candidate under this session's
  mode, returning verdicts in order.

  Candidates are `{source, event_context}` pairs so each inspection's
  `permission.approval.*` events carry the identity of the call that
  produced it — the terminal keys safety state by call id. Provider tool loops
  call this once per round, before any eval runs, so a later call's inspection
  never waits on an earlier call's execution.
  """
  def pre_classify(server, candidates, options \\ [])
      when is_list(candidates) and is_list(options),
      do: GenServer.call(server, {:pre_classify, candidates, options}, :infinity)

  # Hop updates must never block inbox commitment behind a busy REPL. The cast
  # is emitted before inference starts, so the next eval observes it in mailbox order.
  def set_hops(server, hops) do
    GenServer.cast(server, {:set_hops, hops})
    :ok
  end

  # A validated cast, deliberately not a call: settings reloads arrive from
  # Agents while the REPL may be blocked in a minutes-long evaluation, and the
  # running eval's authorization already happened - the new mode can only
  # apply to the next eval either way. A synchronous call here completes a
  # deadlock cycle: eval -> Brood.identify -> Agents.update_metadata ->
  # Conversation.reload_settings -> this REPL, which is busy running the eval.
  def set_permission_mode(server, mode) do
    if Permission.valid_mode?(mode) do
      GenServer.cast(server, {:set_permission_mode, mode})
    else
      {:error, :invalid_permission_mode}
    end
  end

  # Compaction summaries must describe surviving kernel bindings; read them
  # without running model-supplied code through eval.
  def binding_names(server), do: Enum.map(binding_digest(server), & &1.name)

  # Per-binding %{name, shape, bytes, portable?}: what the value is, roughly how
  # big it is, and whether it survives a restart. Computed from GenServer state,
  # never through eval.
  def binding_digest(server), do: GenServer.call(server, :binding_digest, 30_000)

  # Images Brood.see/2 stashed on the just-finished eval. Providers take them
  # once when building the elixir_repl tool result so they ride that call
  # instead of a fake user message.
  # An attachment fetch is optional and almost always empty, so it must never
  # fail — let alone crash — a tool call whose eval already succeeded. When the
  # REPL process is busy past the call timeout or already gone, the call exits;
  # degrade to no attachments rather than letting that exit propagate into the
  # provider's tool loop (or, on claude_code, the linked run process).
  def take_attachments(server) do
    GenServer.call(server, :take_attachments)
  catch
    :exit, _reason -> []
  end

  def peek_attachments(server) do
    GenServer.call(server, :peek_attachments)
  catch
    :exit, _reason -> []
  end

  def agent_id(server) do
    GenServer.call(server, :agent_id)
  catch
    :exit, _reason -> nil
  end

  @impl true
  def init(options) do
    agent_id = Keyword.get(options, :agent_id)
    Process.put(:brood_agent_id, agent_id)
    Process.put(:brood_hops, 8)

    checkpoint? = Keyword.get(options, :checkpoint?, false)
    checkpoint_agent_id = if checkpoint?, do: agent_id, else: nil

    {binding, env, declarations} =
      restore_checkpoint(checkpoint_agent_id, seed_binding(agent_id))

    binding = refresh_kernel_bindings(binding, agent_id)

    lost_bindings = lost_bindings(checkpoint_agent_id, binding)

    {:ok,
     %{
       agent_id: agent_id,
       binding: binding,
       # Bindings the previous session held that this one did not get back
       # (checkpoint missing, unreadable, or partially dropped). Kept so the
       # session can tell the agent once, in-band, instead of leaving it to
       # infer a daemon restart from a phantom "undefined variable" error.
       lost_bindings: lost_bindings,
       lost_notice_sent?: lost_bindings == [],
       # Binding names already reported as non-portable, and whether a failed
       # checkpoint write has been reported. Both are per-session so a warning
       # about the same value does not repeat on every eval.
       nonportable_reported: MapSet.new(),
       checkpoint_error_reported?: false,
       # Keep the compiler environment as well as values. This makes aliases,
       # imports, requires, and other interactive-shell context survive across
       # independent worker evaluations and supervised process replacements.
       env: env,
       declarations: declarations,
       checkpoint?: checkpoint?,
       detached: %{},
       eval_timeout: Keyword.get(options, :eval_timeout, @eval_timeout),
       unsafe_fun_bindings: false,
       permission_mode: permission_mode(options, agent_id),
       request: Keyword.get(options, :request)
     }}
  end

  @safe_read_brood_funs MapSet.new([
                          :whoami,
                          :read,
                          :grep,
                          :gather,
                          :agents,
                          :send,
                          :ask,
                          :ask_secret,
                          :todos,
                          :todo_add,
                          :todo_start,
                          :todo_complete,
                          :todo_remove,
                          :todo_clear,
                          :skills,
                          :templates,
                          :template,
                          :models,
                          :extensions,
                          :worktrees,
                          :inbox,
                          :secrets,
                          :repl_failures,
                          :job_output,
                          :mcp_reload
                        ])

  @safe_read_file_funs MapSet.new([
                         :read,
                         :read!,
                         :ls,
                         :ls!,
                         :stat,
                         :stat!,
                         :lstat,
                         :lstat!,
                         :exists?,
                         :dir?,
                         :regular?,
                         :cwd,
                         :cwd!,
                         :read_link,
                         :read_link!
                       ])

  @safe_pure_modules MapSet.new([
                       Path,
                       String,
                       List,
                       Map,
                       MapSet,
                       Keyword,
                       Tuple,
                       Integer,
                       Float,
                       Regex,
                       Jason,
                       Base,
                       URI,
                       Date,
                       Time,
                       DateTime,
                       NaiveDateTime,
                       Access,
                       Bitwise,
                       Range,
                       Version,
                       Inspect
                     ])

  @safe_data_structs MapSet.new([
                       MapSet,
                       Date,
                       Time,
                       DateTime,
                       NaiveDateTime,
                       Range,
                       URI,
                       Regex,
                       Version
                     ])

  # Note: `:<-` is intentionally omitted so `for ... into:` (which can write to
  # forged collectables) is never treated as side-effect-free. `:__aliases__` is
  # intentionally omitted so bare module values (`m = File`) cannot be assigned.
  @safe_local_funs MapSet.new([
                     :__block__,
                     :{},
                     :<<>>,
                     :=,
                     :^,
                     :|,
                     :->,
                     :&,
                     :|>,
                     :if,
                     :unless,
                     :case,
                     :cond,
                     :with,
                     :for,
                     :try,
                     :fn,
                     :"::",
                     :\\,
                     :..,
                     :..//,
                     :+,
                     :-,
                     :*,
                     :/,
                     :==,
                     :!=,
                     :===,
                     :!==,
                     :<,
                     :>,
                     :<=,
                     :>=,
                     :and,
                     :or,
                     :not,
                     :&&,
                     :||,
                     :!,
                     :<>,
                     :++,
                     :--,
                     :in,
                     :length,
                     :hd,
                     :tl,
                     :elem,
                     :put_elem,
                     :tuple_size,
                     :map_size,
                     :byte_size,
                     :bit_size,
                     :abs,
                     :div,
                     :rem,
                     :max,
                     :min,
                     :round,
                     :trunc,
                     :ceil,
                     :floor,
                     :inspect,
                     :to_string,
                     :to_charlist,
                     :is_atom,
                     :is_binary,
                     :is_bitstring,
                     :is_boolean,
                     :is_float,
                     :is_function,
                     :is_integer,
                     :is_list,
                     :is_map,
                     :is_map_key,
                     :is_nil,
                     :is_number,
                     :is_pid,
                     :is_port,
                     :is_reference,
                     :is_struct,
                     :is_tuple,
                     :get_in,
                     :put_in,
                     :update_in,
                     :get_and_update_in,
                     :pop_in,
                     :self,
                     :node,
                     :sigil_s,
                     :sigil_S,
                     :sigil_w,
                     :sigil_W,
                     :sigil_r,
                     :sigil_R,
                     :sigil_c,
                     :sigil_C,
                     :sigil_D,
                     :sigil_T,
                     :sigil_N,
                     :sigil_U
                   ])

  @safe_kernel_remote_funs MapSet.new([
                             :+,
                             :-,
                             :*,
                             :/,
                             :==,
                             :!=,
                             :===,
                             :!==,
                             :<,
                             :>,
                             :<=,
                             :>=,
                             :and,
                             :or,
                             :not,
                             :&&,
                             :||,
                             :!,
                             :<>,
                             :++,
                             :--,
                             :in,
                             :length,
                             :hd,
                             :tl,
                             :elem,
                             :put_elem,
                             :tuple_size,
                             :map_size,
                             :byte_size,
                             :bit_size,
                             :abs,
                             :div,
                             :rem,
                             :max,
                             :min,
                             :round,
                             :trunc,
                             :ceil,
                             :floor,
                             :inspect,
                             :to_string,
                             :to_charlist,
                             :is_atom,
                             :is_binary,
                             :is_bitstring,
                             :is_boolean,
                             :is_float,
                             :is_function,
                             :is_integer,
                             :is_list,
                             :is_map,
                             :is_map_key,
                             :is_nil,
                             :is_number,
                             :is_pid,
                             :is_port,
                             :is_reference,
                             :is_struct,
                             :is_tuple,
                             :get_in,
                             :put_in,
                             :update_in,
                             :get_and_update_in,
                             :pop_in
                           ])

  defp read_only_eval?(source, state) do
    not Map.get(state, :unsafe_fun_bindings, false) and
      default_env_only?(Map.get(state, :env)) and
      side_effect_free?(source)
  end

  defp default_env_only?(%Macro.Env{functions: fns, macros: macros, aliases: aliases}) do
    aliases == [] and
      Enum.all?(fns, fn {mod, _} -> mod == Kernel end) and
      Enum.all?(macros, fn {mod, _} -> mod in [Kernel, Kernel.SpecialForms] end)
  end

  defp default_env_only?(_), do: false

  defp side_effect_free?(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} -> safe_ast?(ast)
      _ -> false
    end
  end

  defp side_effect_free?(_), do: false

  # Strict fail-closed AST check for bypassing WorktreeLock / WorktreeStats.
  # Unlike DangerClassifier.review/1 (which governs approval), any unrecognised
  # call, struct literal, or dynamic dispatch returns false so mutating evals
  # always take the worktree lock and attribute changes.
  defp safe_ast?({:%, _meta, [mod_ast, {:%{}, _, kvs}]}) do
    case resolve_module_alias(mod_ast) do
      {:ok, mod} -> MapSet.member?(@safe_data_structs, mod) and safe_ast_list?(kvs)
      :error -> false
    end
  end

  defp safe_ast?({:%, _, _}), do: false

  # Reject map literals forging `:__struct__` keys (prevents Access/protocol
  # dispatch to arbitrary modules via forged struct maps).
  defp safe_ast?({:%{}, _meta, kvs}) when is_list(kvs) do
    not has_struct_key?(kvs) and safe_ast_list?(kvs)
  end

  # Function captures `&Mod.fun/arity` and `&local/arity` must resolve to an
  # allowlisted module/function rather than falling into the map-field branch.
  defp safe_ast?({:&, _meta, [{:/, _, [{{:., _, [target, fun]}, _, []}, arity]}]})
       when is_atom(fun) and is_integer(arity) and arity >= 0 do
    case resolve_module_alias(target) do
      {:ok, mod} -> safe_remote_call?(mod, fun, arity)
      :error -> false
    end
  end

  defp safe_ast?({:&, _meta, [{:/, _, [{fun, _, ctx}, arity]}]})
       when is_atom(fun) and is_atom(ctx) and is_integer(arity) and arity >= 0 do
    MapSet.member?(@safe_local_funs, fun)
  end

  defp safe_ast?({:&, _meta, [{:/, _, _}]}), do: false

  # Anonymous calls `f.(args)` are safe only when `read_only_eval?` has already
  # verified `unsafe_fun_bindings == false` (no closures/devices/module atoms from
  # non-read-only evals exist in bindings) and both `callee` and `args` are safe AST.
  defp safe_ast?({{:., _, [callee]}, _, args}) when is_list(args),
    do: safe_ast?(callee) and safe_ast_list?(args)

  # Remote call `Mod.fun(args)` or map field access `map.key` (0-arg with no_parens).
  defp safe_ast?({{:., dot_meta, [target, fun]}, call_meta, args})
       when is_atom(fun) and is_list(args) do
    case resolve_module_alias(target) do
      {:ok, mod} ->
        safe_remote_call?(mod, fun, length(args)) and safe_ast_list?(args)

      :error ->
        # Map field access `expr.field` parses as 0-arg dot call with `no_parens: true`.
        args == [] and
          (Keyword.get(call_meta, :no_parens, false) or Keyword.get(dot_meta, :no_parens, false)) and
          safe_ast?(target)
    end
  end

  # Local call or special form `name(args)`
  defp safe_ast?({name, _meta, args}) when is_atom(name) and is_list(args) do
    MapSet.member?(@safe_local_funs, name) and safe_ast_list?(args)
  end

  # Local variable reference `{var, meta, context}`
  defp safe_ast?({var, _meta, ctx}) when is_atom(var) and is_atom(ctx), do: true

  # 2-tuple (e.g. keyword pair or map entry in AST)
  defp safe_ast?({a, b}), do: safe_ast?(a) and safe_ast?(b)

  # Proper or improper list in AST
  defp safe_ast?(list) when is_list(list), do: safe_ast_list?(list)

  # Literals: reject standalone module atoms (e.g. `:init`, `:file`, `:"Elixir.File"`)
  # so a module atom cannot be bound and invoked via `x.fun` map-field syntax.
  defp safe_ast?(lit) when is_atom(lit), do: not module_atom?(lit)
  defp safe_ast?(lit) when is_number(lit) or is_binary(lit), do: true
  defp safe_ast?(_), do: false

  defp has_struct_key?(kvs) do
    Enum.any?(kvs, fn
      {:__struct__, _} -> true
      {"__struct__", _} -> true
      {:|, _, [_base, updates]} when is_list(updates) -> has_struct_key?(updates)
      _ -> false
    end)
  end

  defp module_atom?(atom) when atom in [nil, true, false], do: false

  defp module_atom?(atom) when is_atom(atom) do
    :erlang.module_loaded(atom) or :code.which(atom) != :non_existing
  end

  defp safe_ast_list?([]), do: true
  defp safe_ast_list?([h | t]), do: safe_ast?(h) and safe_ast_list?(t)
  defp safe_ast_list?(improper), do: safe_ast?(improper)

  defp resolve_module_alias({:__aliases__, _, parts}) when is_list(parts) do
    if Enum.all?(parts, &is_atom/1) do
      {:ok, Module.concat(parts)}
    else
      :error
    end
  end

  defp resolve_module_alias(mod) when is_atom(mod) and not is_nil(mod), do: {:ok, mod}
  defp resolve_module_alias(_), do: :error

  defp safe_remote_call?(Brood, :mcp, 0), do: true
  defp safe_remote_call?(Brood, fun, _arity), do: MapSet.member?(@safe_read_brood_funs, fun)
  defp safe_remote_call?(File, fun, _arity), do: MapSet.member?(@safe_read_file_funs, fun)
  defp safe_remote_call?(Enum, :into, _arity), do: false
  defp safe_remote_call?(Enum, _fun, _arity), do: true
  defp safe_remote_call?(Stream, fun, _arity), do: fun not in [:into, :run]
  defp safe_remote_call?(IO, :puts, 1), do: true
  defp safe_remote_call?(IO, :write, 1), do: true
  defp safe_remote_call?(IO, :inspect, arity) when arity in [1, 2], do: true
  defp safe_remote_call?(Kernel, fun, _arity), do: MapSet.member?(@safe_kernel_remote_funs, fun)
  defp safe_remote_call?(String, fun, _arity) when fun in [:to_atom, :to_existing_atom], do: false
  defp safe_remote_call?(List, fun, _arity) when fun in [:to_atom, :to_existing_atom], do: false
  defp safe_remote_call?(Jason, fun, arity) when fun in [:decode, :decode!], do: arity == 1
  defp safe_remote_call?(Access, :get, 2), do: true
  defp safe_remote_call?(mod, _fun, _arity), do: MapSet.member?(@safe_pure_modules, mod)

  defp next_unsafe_fun_bindings(prev_unsafe?, read_only?, binding) do
    has_unsafe? =
      try do
        Enum.any?(binding, fn {_k, v} -> contains_unsafe_val?(v, 0) end)
      rescue
        _ -> true
      end

    cond do
      not has_unsafe? -> false
      not read_only? -> true
      true -> prev_unsafe?
    end
  end

  # Flag closures, live IO devices/ports, module atoms, and File.Stream handles;
  # fail closed on depth limit.
  defp contains_unsafe_val?(val, _depth)
       when is_function(val) or is_pid(val) or is_port(val),
       do: true

  defp contains_unsafe_val?(%File.Stream{}, _depth), do: true
  defp contains_unsafe_val?(val, _depth) when is_atom(val), do: module_atom?(val)
  defp contains_unsafe_val?(_val, depth) when depth >= 6, do: true

  defp contains_unsafe_val?(list, depth) when is_list(list),
    do: list_contains_unsafe_val?(list, depth + 1)

  defp contains_unsafe_val?(tuple, depth) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> list_contains_unsafe_val?(depth + 1)

  defp contains_unsafe_val?(%_{} = struct, depth),
    do: struct |> Map.from_struct() |> Map.to_list() |> list_contains_unsafe_val?(depth + 1)

  defp contains_unsafe_val?(map, depth) when is_map(map),
    do: map |> Map.to_list() |> list_contains_unsafe_val?(depth + 1)

  defp contains_unsafe_val?(_val, _depth), do: false

  defp list_contains_unsafe_val?([], _depth), do: false

  defp list_contains_unsafe_val?([head | tail], depth),
    do: contains_unsafe_val?(head, depth) or list_contains_unsafe_val?(tail, depth)

  defp list_contains_unsafe_val?(improper_tail, depth),
    do: contains_unsafe_val?(improper_tail, depth)

  defp permission_mode(options, agent_id) do
    cond do
      Keyword.has_key?(options, :permission_mode) -> Keyword.fetch!(options, :permission_mode)
      is_binary(agent_id) -> AgentMetadata.load(agent_id).permission_mode
      true -> "allow_all"
    end
  end

  defp maybe_put(options, _key, nil), do: options
  defp maybe_put(options, key, value), do: Keyword.put(options, key, value)

  # The soul is edited through ordinary file IO on a seeded path — reads,
  # appends, and full rewrites are all just File calls, with no bespoke API.
  defp seed_binding(nil),
    do: [state_dir: Paths.state_dir(), project_root: Paths.project_root()]

  defp seed_binding(agent_id) do
    :ok = Soul.ensure(agent_id)
    :ok = Skill.ensure()

    [
      state_dir: Paths.state_dir(),
      agent_id: agent_id,
      project_root: Paths.agent_project_root(agent_id),
      soul_path: Soul.path(agent_id),
      skills_path: Skill.root(),
      project_skills_path: Skill.project_dir(agent_id),
      templates_path: Brood.Server.Template.root(),
      todo_path: Brood.Server.Todo.path(agent_id)
    ]
  end

  # Kernel bindings track durable metadata. A worktree attach updates
  # `work_root` mid-session; refresh so the next eval's `project_root` is
  # the working tree rather than the checkout the REPL first seeded.
  defp refresh_kernel_bindings(binding, nil), do: binding

  defp refresh_kernel_bindings(binding, agent_id) when is_binary(agent_id) do
    root = Paths.agent_project_root(agent_id)

    binding
    |> Keyword.put(:project_root, root)
    |> Keyword.put(:project_skills_path, Skill.project_dir(agent_id))
  end

  @impl true
  def handle_call(:take_attachments, _from, state) do
    attachments = List.wrap(Map.get(state, :eval_attachments, []))
    {:reply, attachments, Map.put(state, :eval_attachments, [])}
  end

  def handle_call(:peek_attachments, _from, state) do
    {:reply, List.wrap(Map.get(state, :eval_attachments, [])), state}
  end

  def handle_call(:binding_digest, _from, state) do
    {:reply, ReplBindings.digest(state.binding), state}
  end

  def handle_call(:agent_id, _from, state) do
    {:reply, state.agent_id, state}
  end

  # Evaluation runs in a killable worker process, never in this GenServer. A
  # hung eval (an external command waiting forever on stdin, an infinite
  # loop) previously wedged the REPL permanently: the caller's timeout only
  # abandoned the call, every later eval queued behind the stuck one, and
  # resetting the conversation blocked on stopping this process. Now the
  # worker is killed at the timeout and the REPL survives with its bindings.
  @output_poll_ms 250

  @impl true
  def handle_call({:eval, source, on_output, eval_options}, {caller, _tag} = from, state) do
    if caller_dead?(caller) do
      {:noreply, state}
    else
      handle_eval_call(source, on_output, eval_options, from, state)
    end
  end

  def handle_call({:pre_classify, candidates, eval_options}, _from, state) do
    options =
      [agent_id: Process.get(:brood_agent_id)]
      |> maybe_put(:request, Keyword.get(eval_options, :request, state.request))
      |> Keyword.merge(Keyword.take(eval_options, [:on_event, :authorization_context]))

    {:reply, authorize_many(candidates, state, options), state}
  end

  defp handle_eval_call(source, on_output, eval_options, from, state) do
    authorization_started_at = System.monotonic_time()

    options =
      [agent_id: Process.get(:brood_agent_id)]
      |> maybe_put(:request, Keyword.get(eval_options, :request, state.request))
      |> Keyword.merge(
        Keyword.take(eval_options, [
          :on_event,
          :event_context,
          :authorization_context
        ])
      )

    verdict =
      case DangerClassifier.hard_ban(source) do
        {:deny, reason} ->
          {:deny, :hard_banned, reason}

        :ok ->
          case Keyword.get(eval_options, :pre_authorized) do
            reason when is_binary(reason) ->
              pre_authorized(source, state.permission_mode, reason)

            _ ->
              Permission.authorize(source, state.permission_mode, options)
          end
      end

    case verdict do
      {:allow, _reason} ->
        eval_options |> Keyword.get(:on_authorized, fn -> :ok end) |> then(& &1.())

        evaluate(
          source,
          on_output,
          from,
          state,
          Keyword.get(eval_options, :request, state.request)
        )

      {:deny, kind, reason} ->
        message = "evaluation denied (#{kind}): " <> deny_text(reason)
        reply = {:reply, {:error, retain_failed_source(source, message)}, state}
        emit_denied_eval_stop(authorization_started_at, kind, message)
        reply
    end
    |> note_lost_bindings()
    |> note_checkpoint_gaps()
  end

  defp authorize_many([], _state, _options), do: []

  defp authorize_many(candidates, state, options) do
    {allowed, denied} =
      candidates
      |> Enum.with_index()
      |> Enum.reduce({[], %{}}, fn {{source, _context} = candidate, index}, {allowed, denied} ->
        case DangerClassifier.hard_ban(source) do
          {:deny, reason} ->
            {allowed, Map.put(denied, index, {:deny, :hard_banned, reason})}

          :ok ->
            {[{index, candidate} | allowed], denied}
        end
      end)

    allowed = Enum.reverse(allowed)

    verdicts =
      Permission.authorize_many(Enum.map(allowed, &elem(&1, 1)), state.permission_mode, options)

    permitted = allowed |> Enum.map(&elem(&1, 0)) |> Enum.zip(verdicts) |> Map.new()

    0..(length(candidates) - 1)
    |> Enum.map(fn index -> Map.get(denied, index) || Map.fetch!(permitted, index) end)
  end

  # This round already inspected the source in parallel with its siblings, so
  # the eval must not spend a second TypeSafe trip. Only the cheap local gates
  # can have moved in between — a hard ban or a newly warranted review — and
  # they still stop the eval: :pre_authorized skips the TypeSafe verdict,
  # never the permission boundary.
  defp pre_authorized(source, _mode, reason) do
    case DangerClassifier.hard_ban(source) do
      {:deny, banned} ->
        {:deny, :hard_banned, banned}

      :ok ->
        case DangerClassifier.review(source) do
          {:skip, skip_reason} ->
            {:allow, skip_reason}

          :required ->
            {:allow, reason}
        end
    end
  end

  @impl true
  def handle_cast({:set_hops, hops}, state) do
    Process.put(:brood_hops, hops)
    {:noreply, state}
  end

  def handle_cast({:set_permission_mode, mode}, state) do
    if Permission.valid_mode?(mode),
      do: {:noreply, %{state | permission_mode: mode}},
      else: {:noreply, state}
  end

  # Detached-eval bookkeeping. The worker still sends its result here (it was
  # spawned with this GenServer as parent), and this GenServer still holds the
  # worker monitor and the output capture. Whichever of {result, collector
  # registration} arrives first is stored; when both are present the payload is
  # forwarded to the background job and the entry is dropped.
  @impl true
  def handle_info({:detached_collector, ref, collector}, %{detached: detached} = state)
      when is_map_key(detached, ref) do
    case detached[ref] do
      %{outcome: nil} = entry ->
        {:noreply, %{state | detached: Map.put(detached, ref, %{entry | collector: collector})}}

      %{outcome: payload} ->
        send(collector, {:detached_eval, ref, payload})
        {:noreply, %{state | detached: Map.delete(detached, ref)}}
    end
  end

  def handle_info({ref, result, _attachments}, %{detached: detached} = state)
      when is_map_key(detached, ref) do
    handle_info({ref, result}, state)
  end

  def handle_info({ref, result}, %{detached: detached} = state) when is_map_key(detached, ref) do
    entry = detached[ref]
    Process.demonitor(entry.monitor, [:flush])
    output = read_and_close(entry.capture)
    {:noreply, resolve_detached(state, ref, detached_payload(result, output))}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Enum.find(state.detached, fn {_ref, entry} -> entry.monitor == monitor end) do
      nil ->
        {:noreply, state}

      {ref, entry} ->
        output = read_and_close(entry.capture)

        partial =
          if output == "", do: "", else: "\nOutput captured before the exit:\n" <> output

        {:noreply,
         resolve_detached(state, ref, "detached eval exited: #{inspect(reason)}" <> partial)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp resolve_detached(%{detached: detached} = state, ref, payload) do
    payload = bound_output(payload)
    entry = detached[ref]

    case entry.collector do
      nil ->
        entry = %{entry | outcome: payload, monitor: nil, capture: nil}
        %{state | detached: Map.put(detached, ref, entry)}

      collector ->
        send(collector, {:detached_eval, ref, payload})
        %{state | detached: Map.delete(detached, ref)}
    end
  end

  defp detached_payload({:ok, value, _binding, _env, _declarations}, output) do
    inspected = inspect(value, pretty: true, limit: 100_000, printable_limit: 262_144)
    rendered = if output == "", do: inspected, else: output <> inspected
    rendered <> "\n(bindings assigned by this detached eval were discarded)"
  end

  defp detached_payload({:error, _kind, reason}, output),
    do: detached_error_payload(reason, output)

  defp detached_payload({:error, :source_retained, _kind, reason}, output),
    do: detached_error_payload(reason, output)

  defp detached_error_payload(reason, output) do
    partial =
      if output == "", do: "", else: "\nOutput captured before the error:\n" <> output

    "detached eval failed: " <> reason <> partial
  end

  defp evaluate(source, on_output, {caller, _tag}, state, request) do
    started_at = System.monotonic_time()
    parent = self()
    ref = make_ref()
    agent_id = Process.get(:brood_agent_id)
    read_only? = read_only_eval?(source, state)
    hops = Process.get(:brood_hops)
    binding = refresh_kernel_bindings(state.binding, agent_id)
    env = state.env

    permission = %{
      mode: state.permission_mode,
      request: request
    }

    # The capture is owned by this GenServer, not the worker, so it survives
    # a timeout kill (partial output stays readable) and can be polled while
    # the eval runs to stream progress through on_output.
    {:ok, capture} = StringIO.open("")

    {worker, monitor} =
      spawn_monitor(fn ->
        # Evals read agent identity and hop budget from the process
        # dictionary (Brood.whoami/send), so the worker inherits both.
        Process.put(:brood_agent_id, agent_id)
        Process.put(:brood_hops, hops)
        # Brood.eval_file/1 runs inside this worker: it needs the live session
        # context to evaluate a file exactly as a fresh eval would, including
        # the permission mode the session enforces.
        Process.put(:brood_repl_binding, binding)
        Process.put(:brood_repl_env, env)
        Process.put(:brood_repl_permission, permission)
        Process.group_leader(self(), capture)

        run = fn ->
          case Engine.run(source, binding, env) do
            {:ok, value, evaluated, evaluated_env, declarations, _diagnostics} ->
              Engine.merge_eval_file_session({:ok, value, evaluated, evaluated_env, declarations})

            {:error, kind, message, diagnostics, _stacktrace} ->
              # Diagnostics are folded in only on failure, so a successful
              # eval that merely emitted warnings stays a success.
              if Process.get(:brood_repl_source_retained, false),
                do: {:error, :source_retained, kind, message},
                else: {:error, kind, ReplDiagnostics.annotate(source, message, diagnostics)}
          end
        end

        # Every REPL eval serializes its capture window per project root so
        # concurrent agents never see each other's changes in their diffs; the
        # stats are stashed for the tool.completed event and recorded in the
        # mutations index.
        root = Brood.Server.Paths.agent_project_root(agent_id)
        eval_id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

        result =
          if read_only? do
            send(parent, {:lock_acquired, ref})
            result = run.()
            WorktreeLock.put_stats(agent_id, %{files_changed: 0, lines_changed: 0, diff: []})
            result
          else
            WorktreeLock.with_lock(root, fn ->
              # Restarts the caller's timeout budget: everything before this
              # point was queueing, not evaluating.
              send(parent, {:lock_acquired, ref})
              before = Brood.Server.WorktreeStats.capture(root)
              result = run.()

              stats =
                Brood.Server.WorktreeStats.changes(
                  before,
                  Brood.Server.WorktreeStats.capture(root)
                )

              WorktreeLock.put_stats(agent_id, stats)
              Brood.Server.WorktreeStats.attribute_changes(root, stats, eval_id)
              result
            end)
          end

        send(parent, {ref, result, Process.get(:brood_eval_attachments, [])})
      end)

    # Monitor the caller directly inside await_eval so conversation cancellation
    # or a disconnected ReplBridge client kills the eval worker immediately,
    # closes any ports it owns (e.g. System.cmd), discards partial bindings, and
    # unblocks the next queued eval without writing a bogus failed script.
    caller_monitor = Process.monitor(caller)

    # A locked eval has no deadline until it holds the lock: the worker signals
    # acquisition and the budget starts there. Queueing is bounded separately
    # by WorktreeLock's acquire cap, which degrades open rather than hanging.
    deadline = :infinity

    {outcome, attachments} =
      case await_eval(
             ref,
             monitor,
             worker,
             caller_monitor,
             caller,
             capture,
             on_output,
             0,
             deadline,
             state.eval_timeout
           ) do
        {:done, result, seen} -> {{:done, result}, seen}
        other -> {other, []}
      end

    reply =
      case outcome do
        {:done, {:ok, value, binding, env, new_declarations}} ->
          output = read_and_close(capture)
          # Inspect limits sit above @max_output_chars so the spill path (with
          # its recovery file) governs truncation, not inspect's silent elision.
          inspected = inspect(value, pretty: true, limit: 100_000, printable_limit: 262_144)

          rendered =
            if output == "",
              do: inspected,
              else: output <> inspected

          declarations = Map.get(state, :declarations, []) ++ new_declarations

          checkpoint_agent_id = if Map.get(state, :checkpoint?, false), do: agent_id, else: nil

          case persist_checkpoint(checkpoint_agent_id, binding, declarations) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning("could not checkpoint agent REPL: #{inspect(reason)}")
          end

          unsafe_fun_bindings =
            next_unsafe_fun_bindings(
              Map.get(state, :unsafe_fun_bindings, false),
              read_only?,
              binding
            )

          {:reply, {:ok, bound_output(rendered)},
           state
           |> Map.merge(%{
             binding: binding,
             env: env,
             declarations: declarations,
             unsafe_fun_bindings: unsafe_fun_bindings
           })}

        {:done, {:error, _kind, reason}} ->
          _output = read_and_close(capture)
          {:reply, {:error, retain_failed_source(source, bound_output(reason))}, state}

        # A failed Brood.eval_file names the script it ran and left it on disk;
        # persisting the outer one-line call too would bury it in the failure
        # list without adding anything recoverable.
        {:done, {:error, :source_retained, _kind, reason}} ->
          _output = read_and_close(capture)
          {:reply, {:error, bound_output(reason)}, state}

        {:caller_down, _reason} ->
          Process.exit(worker, :kill)

          receive do
            {:DOWN, ^monitor, :process, ^worker, _down_reason} -> :ok
          after
            1_000 -> Process.demonitor(monitor, [:flush])
          end

          flush_eval_messages(ref)
          _output = read_and_close(capture)
          {:noreply, state}

        {:down, reason} ->
          _output = read_and_close(capture)

          {:reply,
           {:error,
            retain_failed_source(
              source,
              bound_output("REPL evaluation exited: #{inspect(reason)}")
            )}, state}

        :timeout ->
          case detach_eval(source, worker, monitor, ref, capture, state) do
            {:ok, job_id, state} ->
              seconds = div(state.eval_timeout, 1000)

              {:reply,
               {:ok,
                bound_output(
                  "evaluation exceeded #{seconds}s and was detached to background job " <>
                    "#{job_id}; it keeps running, and its final output and result will " <>
                    "appear on that job (poll Brood.background_jobs(), or cancel it with " <>
                    "Brood.cancel_background/1 to kill the detached eval). Bindings it " <>
                    "assigns are discarded; current bindings are unchanged."
                )}, state}

            :error ->
              Process.exit(worker, :kill)
              Process.demonitor(monitor, [:flush])
              output = read_and_close(capture)

              partial =
                if output == "",
                  do: "",
                  else: "\nOutput captured before the kill:\n" <> output

              {:reply,
               {:error,
                bound_output(
                  "evaluation timed out after #{div(state.eval_timeout, 1000)}s and was killed; " <>
                    "bindings are unchanged. If this ran an external command, it may have been " <>
                    "waiting for input - redirect stdin (e.g. `< /dev/null`) or use " <>
                    "non-interactive flags." <> partial
                )}, state}
          end
      end

    emit_eval_stop(started_at, outcome, reply, agent_id)
    put_eval_attachments(reply, attachments)
  end

  defp put_eval_attachments({:reply, payload, state}, attachments),
    do: {:reply, payload, Map.put(state, :eval_attachments, List.wrap(attachments))}

  defp put_eval_attachments({:noreply, state}, _attachments), do: {:noreply, state}

  defp emit_denied_eval_stop(started_at, kind, message) do
    :telemetry.execute(
      [:brood, :eval, :stop],
      %{
        duration: System.monotonic_time() - started_at,
        output_bytes: byte_size(message),
        truncated: false
      },
      %{
        agent_id: Process.get(:brood_agent_id),
        status: :denied,
        denial_kind: kind
      }
    )
  end

  # Eval duration is measured nowhere else in the daemon: the tool.completed
  # event carries no timing and `tool.started` is not persisted, so a slow
  # eval is unreconstructable after the fact. This is the one place that holds
  # the whole window (queueing for the worktree lock included) and the settled
  # outcome, so it is where the seam belongs.
  defp emit_eval_stop(started_at, outcome, reply, agent_id) do
    duration = System.monotonic_time() - started_at
    output = eval_reply_output(reply)

    :telemetry.execute(
      [:brood, :eval, :stop],
      %{
        duration: duration,
        output_bytes: byte_size(output),
        truncated: String.contains?(output, "[... output truncated at ")
      },
      %{agent_id: agent_id, status: eval_status(outcome, reply)}
    )
  end

  defp eval_reply_output({:reply, {_tag, output}, _state}) when is_binary(output), do: output
  defp eval_reply_output(_reply), do: ""

  # The reply alone cannot tell a detached eval from a killed one - both come
  # out of the :timeout branch - so the raw outcome classifies and the reply
  # only disambiguates that pair.
  defp eval_status({:done, {:ok, _value, _binding, _env, _declarations}}, _reply), do: :ok
  defp eval_status({:done, {:error, :compile_error, _reason}}, _reply), do: :compile_error
  defp eval_status({:done, {:error, :runtime_error, _reason}}, _reply), do: :runtime_error

  defp eval_status({:done, {:error, :source_retained, :compile_error, _reason}}, _reply),
    do: :compile_error

  defp eval_status({:done, {:error, :source_retained, :runtime_error, _reason}}, _reply),
    do: :runtime_error

  defp eval_status({:caller_down, _reason}, _reply), do: :cancelled
  defp eval_status({:down, _reason}, _reply), do: :crashed
  defp eval_status(:timeout, {:reply, {:ok, _output}, _state}), do: :detached
  defp eval_status(:timeout, _reply), do: :timeout
  defp eval_status(_outcome, _reply), do: :error

  defp deny_text(reason) when is_binary(reason), do: reason

  defp retain_failed_source(source, reason, agent_id \\ Process.get(:brood_agent_id)) do
    case ReplFailure.persist(agent_id, source) do
      {:ok, path} ->
        reason <> "\nFailed REPL script saved to: " <> path

      {:error, write_reason} ->
        reason <> "\nFailed REPL script could not be saved: " <> inspect(write_reason)
    end
  end

  # A timed-out eval is not killed when it can be detached: the still-running
  # worker becomes a tracked background job, the REPL replies immediately, and
  # the job records the final output and result. Bindings from a detached eval
  # are discarded - later evals may change the binding set concurrently, so
  # merging them back would race. Fails closed to the kill path (for example
  # with no agent id, or the jobs registry down).
  defp detach_eval(source, worker, monitor, ref, capture, state) do
    agent_id = Process.get(:brood_agent_id)
    repl = self()

    label =
      "detached eval: " <>
        (source |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 120))

    start =
      try do
        BackgroundJobs.start(agent_id, label, fn -> collect_detached(repl, worker, ref) end)
      catch
        _kind, _reason -> :error
      end

    case start do
      {:ok, job} ->
        # The worker keeps running, but a detached eval has already given up
        # its bindings and its stats window, so holding the per-root worktree
        # lock only wedges every other agent on this worktree. Release it here;
        # the worker's own release cast on exit is then a no-op.
        WorktreeLock.force_release(Brood.Server.Paths.agent_project_root(agent_id), worker)

        entry = %{
          worker: worker,
          monitor: monitor,
          capture: capture,
          collector: nil,
          outcome: nil
        }

        {:ok, job.id, %{state | detached: Map.put(state.detached, ref, entry)}}

      _ ->
        :error
    end
  end

  # Runs inside the background job task. Trapping exits first makes the link
  # to the (possibly already dead) worker safe; the link makes cancelling the
  # job kill the detached worker instead of leaking it. The REPL owns the
  # output capture and forwards the final payload; a worker :EXIT alone is not
  # a result, so it is ignored while waiting.
  defp collect_detached(repl, worker, ref) do
    Process.flag(:trap_exit, true)
    repl_monitor = Process.monitor(repl)

    try do
      Process.link(worker)
    catch
      _kind, _reason -> :ok
    end

    send(repl, {:detached_collector, ref, self()})
    await_detached(repl_monitor, ref)
  end

  defp await_detached(repl_monitor, ref) do
    receive do
      {:detached_eval, ^ref, payload} ->
        payload

      {:DOWN, ^repl_monitor, :process, _pid, reason} ->
        "detached eval abandoned: the REPL terminated (#{inspect(reason)}) " <>
          "before the result was collected"

      {:EXIT, _pid, _reason} ->
        await_detached(repl_monitor, ref)
    end
  end

  defp read_and_close(capture) do
    {_input, output} = StringIO.contents(capture)
    {:ok, _} = StringIO.close(capture)
    output
  end

  defp caller_dead?(pid) when is_pid(pid) and node(pid) == node(), do: not Process.alive?(pid)
  defp caller_dead?(_pid), do: false

  defp flush_eval_messages(ref) do
    receive do
      {^ref, _result} -> flush_eval_messages(ref)
      {^ref, _result, _attachments} -> flush_eval_messages(ref)
      {:lock_acquired, ^ref} -> flush_eval_messages(ref)
    after
      0 -> :ok
    end
  end

  # The deadline measures how long the eval *runs*, not how long it waited for
  # the worktree lock. A worker that queues behind a busy sibling used to burn
  # its whole budget waiting and then report "timed out after 300s" for code
  # that never executed a line - and detach, spawning a phantom background job
  # per waiter. The worker signals when it takes the lock; the budget restarts
  # from there.
  defp eval_deadline(:infinity), do: :infinity

  defp eval_deadline(timeout) when is_integer(timeout) and timeout >= 0 do
    System.monotonic_time(:millisecond) + timeout
  end

  defp await_eval(
         ref,
         monitor,
         worker,
         caller_monitor,
         caller,
         capture,
         on_output,
         emitted,
         deadline,
         timeout
       ) do
    remaining =
      case deadline do
        :infinity -> :infinity
        at -> at - System.monotonic_time(:millisecond)
      end

    if remaining != :infinity and remaining <= 0 do
      Process.demonitor(caller_monitor, [:flush])
      :timeout
    else
      receive do
        {^ref, result, attachments} when is_list(attachments) ->
          finalize_eval_result(monitor, caller_monitor, caller, result, attachments)

        {^ref, result} ->
          finalize_eval_result(monitor, caller_monitor, caller, result, [])

        {:lock_acquired, ^ref} ->
          await_eval(
            ref,
            monitor,
            worker,
            caller_monitor,
            caller,
            capture,
            on_output,
            emitted,
            eval_deadline(timeout),
            timeout
          )

        {:DOWN, ^caller_monitor, :process, ^caller, reason} ->
          {:caller_down, reason}

        {:DOWN, ^monitor, :process, ^worker, reason} ->
          Process.demonitor(caller_monitor, [:flush])
          {:down, reason}
      after
        min(@output_poll_ms, remaining) ->
          emitted = emit_new_output(capture, on_output, emitted)

          await_eval(
            ref,
            monitor,
            worker,
            caller_monitor,
            caller,
            capture,
            on_output,
            emitted,
            deadline,
            timeout
          )
      end
    end
  end

  # Check whether the caller already died before committing bindings/state from
  # a worker result that raced with caller exit. Keep the worker monitor active
  # on :caller_down so evaluate/5 reaps it cleanly without waiting for timeout.
  defp finalize_eval_result(monitor, caller_monitor, caller, result, attachments) do
    receive do
      {:DOWN, ^caller_monitor, :process, ^caller, reason} ->
        {:caller_down, reason}
    after
      0 ->
        Process.demonitor(caller_monitor, [:flush])

        if caller_dead?(caller) do
          {:caller_down, :noproc}
        else
          Process.demonitor(monitor, [:flush])
          {:done, result, attachments}
        end
    end
  end

  defp emit_new_output(capture, on_output, emitted) do
    {_input, output} = StringIO.contents(capture)

    if byte_size(output) > emitted do
      on_output.(binary_part(output, emitted, byte_size(output) - emitted))
      byte_size(output)
    else
      emitted
    end
  end

  # Records what the codec refused (or that the write failed) in this
  # GenServer's process dictionary, which note_checkpoint_gaps/1 drains when the
  # reply is assembled. Reporting it there keeps the warning out of the eval
  # reply path itself and preserves this function's :ok | {:error, reason}
  # contract for its caller.
  defp persist_checkpoint(agent_id, binding, declarations) do
    case ReplCheckpoint.save(agent_id, binding, declarations) do
      {:ok, %{dropped: dropped}} ->
        Process.put(:brood_checkpoint_gap, dropped)
        :ok

      {:error, reason} ->
        Process.put(:brood_checkpoint_gap, {:error, reason})
        {:error, reason}
    end
  rescue
    error -> {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # A brand-new agent has no manifest, so this is empty and the session stays
  # silent; only names the previous session actually held can be reported lost.
  defp lost_bindings(nil, _binding), do: []

  defp lost_bindings(agent_id, binding) do
    present = MapSet.new(Keyword.keys(binding), &Atom.to_string/1)

    agent_id
    |> ReplCheckpoint.previous_names()
    |> Enum.reject(&MapSet.member?(present, &1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # One session-level notice, plus best-effort attribution on any later eval
  # that trips over a specific lost name. Applied to the reply rather than
  # inside the error formatter so it composes with other diagnostics.
  defp note_lost_bindings({:noreply, state}), do: {:noreply, state}

  defp note_lost_bindings({:reply, reply, %{lost_bindings: []} = state}),
    do: {:reply, reply, state}

  defp note_lost_bindings({:reply, reply, state}) do
    {reply, state} = attribute_lost_binding(reply, state)

    if state.lost_notice_sent? do
      {:reply, reply, state}
    else
      {:reply, prepend_notice(reply, lost_bindings_notice(state.lost_bindings)),
       %{state | lost_notice_sent?: true}}
    end
  end

  defp lost_bindings_notice(names) do
    shown = Enum.take(names, 20)
    dropped = length(names) - length(shown)
    listed = Enum.join(shown, ", ") <> if dropped > 0, do: " (+#{dropped} more)", else: ""

    "Bindings from the previous REPL session did not survive " <>
      "(a daemon restart, or a checkpoint that was unreadable or could not " <>
      "hold every value). Missing: " <>
      listed <>
      ". Rebind what you still need before using it; aliases and " <>
      "imports from that session may be gone too. This notice appears once per session."
  end

  defp attribute_lost_binding({:error, reason}, state) when is_binary(reason) do
    named =
      Regex.scan(
        ~r/undefined (?:variable "([a-zA-Z_][a-zA-Z0-9_]*)"|function ([a-z_][a-zA-Z0-9_]*)\/0)/,
        reason
      )
      |> Enum.flat_map(fn matched -> matched |> tl() |> Enum.reject(&(&1 == "")) end)
      |> Enum.filter(&(&1 in state.lost_bindings))
      |> Enum.uniq()

    case named do
      [] ->
        {{:error, reason}, state}

      names ->
        attribution =
          "\n[brood] " <>
            Enum.map_join(names, ", ", &inspect/1) <>
            " was bound in the previous REPL session and did not survive a daemon " <>
            "restart; bindings did not survive - rebind and retry."

        {{:error, reason <> attribution}, %{state | lost_bindings: state.lost_bindings -- names}}
    end
  end

  defp attribute_lost_binding(reply, state), do: {reply, state}

  # Loss used to be reported only post-mortem: the agent learned a binding was
  # gone on the next session, after the value was unrecoverable. This reports it
  # at checkpoint time instead, while the session still holds the term and can
  # still convert it to something the codec accepts.
  defp note_checkpoint_gaps({:noreply, state}), do: {:noreply, state}

  defp note_checkpoint_gaps({:reply, reply, state}) do
    case Process.delete(:brood_checkpoint_gap) do
      {:error, reason} ->
        # Map.get, not state.field: a hot code reload can hand this function a
        # state map built by the previous version of init/1.
        if Map.get(state, :checkpoint_error_reported?, false) do
          {:reply, reply, state}
        else
          {:reply, prepend_notice(reply, checkpoint_error_notice(reason)),
           Map.put(state, :checkpoint_error_reported?, true)}
        end

      names when is_list(names) and names != [] ->
        reported = Map.get(state, :nonportable_reported, MapSet.new())
        fresh = Enum.reject(names, &MapSet.member?(reported, &1))

        if fresh == [] do
          {:reply, reply, state}
        else
          state = Map.put(state, :nonportable_reported, MapSet.union(reported, MapSet.new(names)))
          {:reply, prepend_notice(reply, nonportable_notice(fresh)), state}
        end

      _ ->
        {:reply, reply, state}
    end
  end

  defp nonportable_notice(names) do
    shown = Enum.take(names, 20)
    dropped = length(names) - length(shown)
    listed = Enum.join(shown, ", ") <> if dropped > 0, do: " (+#{dropped} more)", else: ""

    "These bindings are held in memory but were not checkpointed, so a " <>
      "daemon restart loses them: " <>
      listed <>
      ". The checkpoint codec takes plain data only — no structs, funs, pids, " <>
      "refs or ports — so convert what you need to keep (DateTime.to_iso8601/1, " <>
      "MapSet.to_list/1, Map.from_struct/1) or write it to a file. Each binding " <>
      "name is reported once per session."
  end

  defp checkpoint_error_notice(reason) do
    "The REPL checkpoint could not be written (#{inspect(reason)}), so no " <>
      "binding from this session survives a daemon restart. Persist anything you " <>
      "cannot rebuild to a file. Reported once per session."
  end

  defp prepend_notice({:ok, output}, notice),
    do: {:ok, Brood.Server.Reminder.wrap(notice) <> "\n" <> output}

  defp prepend_notice({:error, reason}, notice),
    do: {:error, Brood.Server.Reminder.wrap(notice) <> "\n" <> reason}

  defp prepend_notice(reply, _notice), do: reply

  defp restore_checkpoint(agent_id, seed_binding) do
    env = Code.env_for_eval(file: "brood_agent_repl")

    case ReplCheckpoint.load(agent_id) do
      {:ok, checkpoint} ->
        binding = Keyword.merge(checkpoint.bindings, seed_binding)

        Enum.reduce(checkpoint.declarations, {binding, env, []}, fn source,
                                                                    {binding, env, restored} ->
          try do
            quoted = Code.string_to_quoted!(source, file: "brood_agent_repl_checkpoint")

            {_value, binding, env} =
              Code.eval_quoted_with_env(
                quoted,
                binding,
                env,
                file: "brood_agent_repl_checkpoint"
              )

            {binding, env, restored ++ [source]}
          rescue
            error ->
              Logger.warning(
                "skipped invalid agent REPL declaration during restore: #{Exception.message(error)}"
              )

              {binding, env, restored}
          end
        end)

      {:error, reason} ->
        Logger.warning("ignored invalid agent REPL checkpoint: #{inspect(reason)}")
        {seed_binding, env, []}
    end
  end

  # Oversized output is truncated before it can enter (and be replayed in) the
  # model context forever; the full output spills to disk so the model can read
  # slices of it back through the REPL.
  defp bound_output(rendered),
    do: Spill.bound(rendered, Process.get(:brood_agent_id), "eval", @max_output_chars)
end
