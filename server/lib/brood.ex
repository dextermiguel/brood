defmodule Brood do
  @moduledoc "Agent-to-agent operations available inside an agent REPL."

  # Brood.spawn/3 (template, brief, model opts) shadows Kernel.spawn/3.
  import Kernel, except: [spawn: 3]

  alias Brood.Server.{
    AgentMetadata,
    Agents,
    Attachments,
    BackgroundJobs,
    Channels,
    CommandSandbox,
    ConversationStore,
    DaemonCLI,
    Extensions,
    GatewayClient,
    GitWorktree,
    MCP,
    Mesh,
    Mutations,
    Paths,
    Permission,
    ReplFailure,
    Runtime,
    Secrets,
    Skill,
    Spill,
    Template,
    Todo,
    WorktreeLock
  }

  @type agent_id :: String.t()

  @doc """
  This agent's own id string, the value peers address with `Brood.send/2`.

  Returns `nil` only when the current process has no claimed agent identity. It
  does not return a roster map; use `Brood.agents/0` for agent metadata.
  """
  @spec whoami() :: agent_id() | nil
  defdelegate whoami(), to: Runtime

  @doc """
  This agent's context accounting: how much of the model's context window the
  next run will send, and how close automatic compaction is.

  Returns a map with `:used`, `:limit`, `:headroom` and `:used_pct` for the
  window itself; `:compacts_at`, `:compact_ratio` and `:headroom_to_compact`
  for the automatic compaction threshold, with `:compact_imminent` true when
  the next user request triggers compaction; and `:source` describing where `:used`
  came from. `:limit` is the catalog window unless a custom `/limit` (or
  `Brood.set_limit/2`) is set for this model; `:compact_ratio` is the automatic
  compaction (or `Brood.set_auto_compact/2`) fraction.

  `:source` is `:measured` when the figure is the provider's own usage report,
  `:estimated` when it is this server's chars/4 estimate over the in-memory
  transcript (which is what happens after a model switch, a reset, or before
  the first provider usage report), and `:unknown` for a figure recorded before provenance was
  tracked. `:measured` and `:estimated` are also returned separately so the two
  can be compared. Providers disagree about what input tokens include
  (anthropic excludes cache reads, claude_code sums them), so treat `:used` as
  an accounting of this provider's own view, not an absolute.

  ## Examples

      context = Brood.context()
      context.used_pct
      #=> 34.2

      # Budget a large print against the remaining window.
      if Brood.context().headroom_to_compact < 20_000 do
        IO.puts("summarize instead of printing the whole file")
      end
  """
  def context, do: Agents.context(whoami())

  @doc """
  Removes settled tool calls from future provider context while preserving the
  canonical JSONL transcript. Calls can be addressed by their stable `call_id`
  or by keeping only the most recent `n` settled tool calls:

      Brood.prune(tool_calls: ["call_abc", "call_def"])
      Brood.prune(keep_last: 2)
  """
  def prune(opts) when is_list(opts) do
    cond do
      Keyword.has_key?(opts, :tool_calls) ->
        Agents.prune_tool_calls(whoami(), Keyword.fetch!(opts, :tool_calls))

      Keyword.has_key?(opts, :keep_last) ->
        Agents.prune_keep_last(whoami(), Keyword.fetch!(opts, :keep_last))

      true ->
        {:error, :tool_calls_required}
    end
  end

  def prune(_), do: {:error, :tool_calls_required}

  @doc "Restores previously pruned tool calls to future provider context."
  def unprune(opts) when is_list(opts) do
    case Keyword.fetch(opts, :tool_calls) do
      {:ok, call_ids} -> Agents.restore_tool_calls(whoami(), call_ids)
      :error -> {:error, :tool_calls_required}
    end
  end

  def unprune(_), do: {:error, :tool_calls_required}

  @doc """
  Requests in-place compaction of this conversation, optionally focused on a
  specific goal or topic. During a live tool turn the request is deferred until
  that tool round settles.
  """
  def compact(focus \\ nil), do: Agents.request_agent_compact(whoami(), focus)

  @doc """
  This agent's REPL bindings described one by one, sorted by name.

  Each entry is `%{name: name, shape: shape, bytes: bytes, portable?: portable?}`
  where `shape` is a short type description ("map(4 keys)", "%DateTime{}",
  "list(120)"), `bytes` is a size estimate, and `portable?` says whether
  the value survives a daemon restart: the checkpoint codec stores plain data
  only, so a struct, fun, pid, ref or port binding is live now and gone after a
  restart. Nothing is evaluated to build this - the description comes from the
  terms themselves.

  Bindings are read as of the start of the current evaluation, so a variable
  assigned earlier in this same eval is not listed yet.

  ## Examples

      bindings = Brood.bindings()
      Enum.map(bindings, & &1.name)
      #=> ["project_root", "report", "started_at"]

      # What would not come back after a restart?
      volatile = Enum.reject(bindings, & &1.portable?)
      Enum.map(volatile, &{&1.name, &1.shape})
      #=> [{"started_at", "%DateTime{}"}]

      # Which binding is holding the memory?
      bindings |> Enum.max_by(& &1.bytes || 0) |> Map.take([:name, :bytes])
      #=> %{name: "report", bytes: 918_400}
  """
  defdelegate bindings(), to: Runtime

  @doc """
  This agent's current plan as structured items, newest read from `todo_path`.

  Each item is `%{task, status, done, priority}` where `status` is
  `:pending | :in_progress | :completed` and `done` mirrors `:completed`.

  ## Examples

      Brood.todos()
      #=> [%{task: "wire supervisor", status: :in_progress, done: false, priority: "P1"}]
  """
  def todos, do: Todo.read(whoami())

  @doc """
  Appends a pending item to this agent's plan, creating `todo_path` if absent.

  `opts` accepts `:priority` (`"P0" | "P1" | "P2"`). Returns `{:ok, items}` with
  the refreshed list, or `{:error, :empty_task}`. Prefer this and the other
  discrete moves over rewriting the whole file: they flip a single line so a
  finished step can be closed without re-emitting the plan.

  ## Examples

      Brood.todo_add("wire supervisor", priority: "P1", depth: 1)
      #=> {:ok, [%{task: "wire supervisor", status: :pending, ...}]}
  """
  def todo_add(task, opts \\ []) when is_binary(task) and is_list(opts),
    do: Todo.add(whoami(), task, opts)

  @doc """
  Marks the item at 1-based `index` or matching task text as `:in_progress` — the start-of-step touch.

  Multiple items may be `:in_progress` concurrently (for parallel subagent
  tracks or a parent task with active subtasks). Starting an item already in
  progress is idempotent. Returns `{:ok, items}`.

  ## Examples

      Brood.todo_start(2)
      #=> {:ok, [...]}                         # item 2 now in_progress
      Brood.todo_start(3)
      #=> {:ok, [...]}                         # item 3 also in_progress
  """
  def todo_start(index_or_task) when is_integer(index_or_task) or is_binary(index_or_task),
    do: Todo.start(whoami(), index_or_task)

  @doc """
  Marks the item at 1-based `index` or matching task text as `:completed`.
  Completing a parent cascades completion to all nested descendants, and
  completing the last open child automatically completes its parent.
  Returns `{:ok, items}`.

  Complete a step the moment its work is done — do not batch completions to the
  end of the run — and never complete a step whose work is only partial or whose
  tests are failing.
  """
  def todo_complete(index_or_task) when is_integer(index_or_task) or is_binary(index_or_task),
    do: Todo.complete(whoami(), index_or_task)

  @doc "Removes the item at 1-based `index` or matching task text (and any nested descendants) from this agent's plan. Returns `{:ok, items}`."
  def todo_remove(index_or_task) when is_integer(index_or_task) or is_binary(index_or_task),
    do: Todo.remove(whoami(), index_or_task)

  @doc "Clears this agent's TODO.md plan. Returns `{:ok, []}`."
  def todo_clear, do: Todo.clear(whoami())

  @doc """
  Replaces the whole plan at once, the way TodoWrite authors one.

  `items` is a list of strings (each a pending task) or maps with `:task`,
  optional `:status` (`:pending | :in_progress | :completed`), optional
  `:priority`, optional `:depth`, and optional `:children` (nested subtasks).
  Multiple `:in_progress` items are allowed. Use it to lay down or
  re-sequence a plan; use the single-item moves to advance it. Returns
  `{:ok, items}`.

  ## Examples

      Brood.todo_write([
        %{task: "map the code", status: :completed},
        %{task: "write the fix", status: :in_progress},
        "add a regression test"
      ])
  """
  def todo_write(items) when is_list(items), do: Todo.write(whoami(), items)

  @doc "The running Brood Agent server release version, e.g. \"v0.2.1\"."
  def version, do: Brood.Server.Update.current_version()

  @doc """
  Fail-closed targeted file edit: replaces `needle` with `replacement` in the
  file at `path` without writing anything unless the edit is unambiguous.
  Fails when the needle is missing, matches more than once (unless
  `global: true`), or the replacement equals the needle.

  Relative paths resolve against the agent's project root (the attached
  worktree when one is set). A path that sits in the checkout the terminal
  opened is relocated into that worktree so an edit cannot spill into the
  user's open tree. Returns {:ok, %{path: path, replaced: count}} or
  {:error, reason} where reason is :needle_not_found, {:ambiguous_needle, count},
  :no_change, :outside_workdir, or a File posix error.
  """
  defdelegate edit(path, needle, replacement, opts \\ []), to: Runtime

  @doc """
  Reads one regular text file from this agent's project or attached worktree.

  Relative paths resolve against the active project root. Absolute paths are
  accepted only when they remain inside that root. Symlinks, ignored or
  unlisted files, binary files, and files larger than the project preview limit
  are rejected.

  Returns `{:ok, %{path: relative_path, content: content, bytes: size}}` or
  `{:error, reason}`. Prefer this tagged API to `File.read!/1` for inspection.
  """
  @spec read(String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate read(path), to: Runtime

  @doc """
  Evaluates a file's source in this agent's live REPL session, exactly as if
  its contents had been submitted as a fresh eval: it sees the session's
  current bindings, and the bindings, aliases, imports, and requires it
  creates persist afterwards. `Code.eval_file/1` cannot do this - it returns
  its own binding list and leaves the session untouched.

  The intended use is re-running a failed eval after fixing it: failures are
  saved to disk and listed by `Brood.repl_failures/1`, so edit that file with
  ordinary tooling (`Brood.edit/4`, or read/replace/write) and evaluate it
  here, rather than re-emitting a large script to fix one slip. Relative
  paths resolve against the project root.

  The source is authorized under the live permission mode first, since a
  file's current contents never passed this session's gate. A failed
  evaluation leaves the file alone so it can be fixed and evaluated again; a
  successful evaluation of one of this agent's own failure scripts consumes
  that record, so it cannot be silently re-run later.

  Returns the evaluated value, or `{:error, posix}` for an unreadable file
  or `{:error, {:denied, reason}}` when the permission gate refuses.
  """
  defdelegate eval_file(path), to: Runtime

  @doc """
  This agent's recent failed REPL evaluations, newest first, as
  `%{path: path, failed_at: DateTime, preview: first_two_lines}` - the
  newest entry is the one a bare fix-and-rerun cycle usually targets: edit
  the file, then `Brood.eval_file/1` it.
  """
  def repl_failures(limit \\ 5), do: ReplFailure.list(whoami(), limit)

  @doc """
  Hot-loads an edited Elixir source file belonging to the Brood Agent server itself
  into this running BEAM without a restart: compiles the file and swaps its
  modules atomically, keeping every agent's conversation, REPL bindings, and
  background jobs intact. Fails closed - a compile error loads nothing and
  returns the compiler message. This applies only when the project being
  worked on is the Brood Agent server; it is not a way to load an unrelated
  project's code.

  Returns {:ok, [Module, ...]} or {:error, message}. Relative paths resolve
  against the project root. Note the swap is in-memory only: commit the file
  and restart normally for it to survive a daemon restart, and prefer a full
  restart when the change alters supervision tree shape or application env.
  """
  def reload(path) when is_binary(path) do
    path = Path.expand(path, Paths.agent_project_root())
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      modules = path |> Code.compile_file() |> Enum.map(&elem(&1, 0))
      # Clear lingering old code when no process still runs it; never kill.
      Enum.each(modules, &:code.soft_purge/1)
      {:ok, modules}
    rescue
      error in [
        CompileError,
        SyntaxError,
        TokenMissingError,
        ArgumentError,
        File.Error,
        Code.LoadError
      ] ->
        {:error, Exception.message(error)}
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end

  @doc """
  Runs a shell command non-interactively: stdin is redirected from /dev/null
  so prompting tools fail fast instead of hanging the evaluation, stderr is
  merged into stdout, and the working directory defaults to the project root.

  Commands run inline in the foreground to completion up to `timeout:` (default 60s,
  configurable via `timeout: ms` or `:infinity`). When a command exceeds its timeout,
  its process group is killed cleanly and `{message, 124}` is returned.

  For long-running tasks, test suites, or services, pass `background: true`
  (e.g. `Brood.sh(cmd, background: true)`). This immediately returns a background job ID
  and runs the command under `BackgroundJobs.TaskSupervisor`. Manage background jobs with
  `Brood.await_job/2` to synchronously wait for completion, `Brood.job_output/2` to inspect
  output, and `Brood.stop_job/1` to cancel. Completed jobs also arrive as a `[background job]`
  message when the turn finishes.

  Options: `cd:` working directory, `env:` list of {"VAR", "value"} pairs
  (values may contain `${NAME}`, expanded from the vault then the process
  environment), `secrets:` list of names to inject into the child
  environment, `timeout:` wall-clock cap in milliseconds, `background: true` to run
  in background immediately.

  `${NAME}` is expanded only in `env:` values and `secrets:` — never in the
  command string, which is echoed in timeout notices. Missing names fail closed
  without launching the command. Injected values are redacted from output returned
  to the agent as `[redacted:NAME]`.

  Returns {output, exit_status} like System.cmd/3.
  Output past 16,384 chars
  is capped: the full output is saved to a file and the returned string ends
  with a marker naming its path, so large command output never floods the
  model context or gets lost.
  """
  @sh_max_output_chars 16_384

  # Default foreground command timeout. An eval runs inline up to this budget
  # (or an explicit timeout: option). For long-running commands, callers pass
  # background: true or Brood.background/2.
  @sh_timeout :timer.seconds(60)

  def sh(command, opts \\ []) when is_binary(command) and is_list(opts) do
    # Resolve a relative cd: against the project root so "cd: server" means
    # project_root/server no matter where the daemon's own cwd happens to be.
    # System.cmd cd: requires an absolute path (relative ones fail with exit 2).
    root = Paths.agent_project_root()

    cd =
      case Keyword.get(opts, :cd, root) do
        nil -> root
        path when is_binary(path) -> Path.expand(path, root)
        path -> path
      end

    env = Keyword.get(opts, :env, [])
    secrets = Keyword.get(opts, :secrets, [])

    case Secrets.child_env(env, secrets) do
      {:error, reason} ->
        {sh_env_error(reason), 1}

      {:ok, env, redactions} ->
        timeout = resolve_sh_timeout(opts)

        background? =
          Keyword.get(opts, :background, false) == true and
            Process.get(:brood_background_job, false) != true

        if background? do
          run_background_shell(command, cd, env, timeout, redactions)
        else
          # Foreground shell commands (tests, builds, SSH, scripts) can run for
          # minutes. Release the worktree lock across the subprocess wait so
          # peer agents on the same project root are never starved.
          WorktreeLock.without_lock(root, fn ->
            run_foreground_shell(command, cd, env, timeout, redactions)
          end)
        end
    end
  end

  defp resolve_sh_timeout(opts) do
    explicit? = Keyword.has_key?(opts, :timeout)
    in_job? = Process.get(:brood_background_job, false) == true
    background? = Keyword.get(opts, :background, false) == true

    cond do
      explicit? -> Keyword.get(opts, :timeout)
      in_job? or background? -> :infinity
      true -> sh_timeout()
    end
  end

  defp run_foreground_shell(command, cd, env, timeout, redactions) do
    case run_shell(command, cd, env, timeout) do
      {:ok, output, status} ->
        {sh_bound(Secrets.redact(output, redactions)), status}

      {:timeout, output} ->
        message =
          "command timed out after #{timeout}ms and was killed: #{command}\n" <>
            "[brood] For long-running commands, pass background: true (e.g. Brood.sh(cmd, background: true)) or an explicit timeout:.\n" <>
            if(output == "", do: "", else: "--- partial output ---\n" <> output)

        {sh_bound(Secrets.redact(message, redactions)), 124}
    end
  end

  defp run_background_shell(command, cd, env, timeout, redactions) do
    agent_id = Process.get(:brood_agent_id)
    label = "sh: " <> (command |> String.replace(~r/\s+/, " ") |> String.slice(0, 120))

    if is_binary(agent_id) do
      case BackgroundJobs.start(agent_id, label, fn job_id ->
             execute_shell_job(job_id, command, cd, env, timeout, redactions)
           end) do
        {:ok, job} ->
          message =
            "[brood] Started as background job #{job.id} immediately (background: true), so this eval " <>
              "returned without waiting out the inline budget or holding the worktree lock. The command " <>
              "was NOT killed and is NOT restarted; its output and exit status will be delivered to " <>
              "you as a [background job] message unless consumed with await_job or job_output. Do not re-run it. " <>
              "$ #{command}"

          {sh_bound(Secrets.redact(message, redactions)), 124}

        {:error, reason} ->
          {sh_bound("[brood] could not start background job: #{inspect(reason)}"), 1}
      end
    else
      {sh_bound("[brood] cannot start background job outside of an agent context"), 1}
    end
  end

  defp execute_shell_job(job_id, command, cd, env, timeout, redactions) do
    sh = System.find_executable("sh")
    {executable, args} = CommandSandbox.wrap(sh, ["-lc", "exec </dev/null\n" <> command])

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args,
        cd: cd,
        env: Enum.map(env, fn {name, value} -> {to_charlist(name), to_charlist(value)} end)
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} ->
          BackgroundJobs.register_os_pid(job_id, pid)
          pid

        _ ->
          nil
      end

    deadline =
      case timeout do
        :infinity -> :infinity
        ms when is_integer(ms) -> System.monotonic_time(:millisecond) + ms
        _ -> :infinity
      end

    case collect_shell_job(job_id, port, os_pid, deadline, new_output()) do
      {:ok, output, status} ->
        %BackgroundJobs.ShellResult{
          exit_status: status,
          output: Secrets.redact("$ #{command}\nexit status #{status}\n" <> output, redactions)
        }

      {:timeout, output} ->
        %BackgroundJobs.ShellResult{
          exit_status: 124,
          output:
            Secrets.redact("$ #{command}\n[timed out after #{timeout}ms]\n" <> output, redactions)
        }
    end
  end

  defp collect_shell_job(job_id, port, os_pid, deadline, acc) do
    remaining =
      case deadline do
        :infinity -> :infinity
        at -> max(at - System.monotonic_time(:millisecond), 0)
      end

    receive do
      {^port, {:data, data}} ->
        BackgroundJobs.append_output(job_id, data)
        acc = retain(acc, data)

        if expired?(deadline) do
          kill_process_group(os_pid)
          drain_port(port)
          {:timeout, output_binary(acc)}
        else
          collect_shell_job(job_id, port, os_pid, deadline, acc)
        end

      {^port, {:exit_status, status}} ->
        {:ok, output_binary(acc), status}
    after
      remaining ->
        kill_process_group(os_pid)
        drain_port(port)
        {:timeout, output_binary(acc)}
    end
  end

  defp sh_bound(output),
    do: Spill.bound(output, Process.get(:brood_agent_id), "sh", @sh_max_output_chars)

  defp sh_env_error({:missing, name}),
    do: "[brood] secret or environment variable #{inspect(name)} is not set"

  defp sh_env_error({:invalid_name, name}),
    do: "[brood] secrets: #{inspect(name)} is not an env-style name"

  defp sh_env_error(_reason),
    do: "[brood] env: must be a list of {name, value} pairs; secrets: must be a list of names"

  defp run_shell(command, cd, env, timeout) do
    sh = System.find_executable("sh")
    {executable, args} = CommandSandbox.wrap(sh, ["-lc", "exec </dev/null\n" <> command])

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args,
        cd: cd,
        env: Enum.map(env, fn {name, value} -> {to_charlist(name), to_charlist(value)} end)
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    deadline =
      case timeout do
        :infinity -> :infinity
        ms -> System.monotonic_time(:millisecond) + ms
      end

    collect_shell(port, os_pid, deadline, new_output())
  end

  # An upper bound on output held in memory for one command.
  @sh_max_retained_bytes 8 * 1024 * 1024

  defp new_output, do: {[], 0, 0}

  defp retain({acc, kept, dropped}, data) do
    size = byte_size(data)

    cond do
      kept >= @sh_max_retained_bytes ->
        {acc, kept, dropped + size}

      kept + size <= @sh_max_retained_bytes ->
        {[data | acc], kept + size, dropped}

      true ->
        room = @sh_max_retained_bytes - kept
        {[binary_part(data, 0, room) | acc], @sh_max_retained_bytes, dropped + size - room}
    end
  end

  defp output_binary({acc, _kept, dropped}) do
    text = acc |> Enum.reverse() |> IO.iodata_to_binary()

    if dropped == 0 do
      text
    else
      text <>
        "\n[brood] #{dropped} further bytes were discarded: this command printed more than " <>
        "#{@sh_max_retained_bytes} bytes, so only the first #{@sh_max_retained_bytes} were kept."
    end
  end

  defp collect_shell(port, os_pid, deadline, acc) do
    remaining =
      case deadline do
        :infinity -> :infinity
        at -> max(at - System.monotonic_time(:millisecond), 0)
      end

    receive do
      {^port, {:data, data}} ->
        acc = retain(acc, data)

        if expired?(deadline) do
          kill_process_group(os_pid)
          drain_port(port)
          {:timeout, output_binary(acc)}
        else
          collect_shell(port, os_pid, deadline, acc)
        end

      {^port, {:exit_status, status}} ->
        {:ok, output_binary(acc), status}
    after
      remaining ->
        kill_process_group(os_pid)
        drain_port(port)
        {:timeout, output_binary(acc)}
    end
  end

  defp expired?(:infinity), do: false
  defp expired?(at), do: System.monotonic_time(:millisecond) >= at

  defp kill_process_group(nil), do: :ok

  defp kill_process_group(os_pid) do
    # Negative pid means "the whole process group". Fall back to the single
    # process when the group kill fails (the child was reaped already, or the
    # platform did not put it in its own group).
    case System.cmd("kill", ["-9", "-#{os_pid}"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      _ -> System.cmd("kill", ["-9", "#{os_pid}"], stderr_to_stdout: true)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp drain_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Default foreground timeout in milliseconds for `Brood.sh/2`."
  def sh_timeout,
    do: Application.get_env(:brood_server, :sh_inline_timeout, @sh_timeout)

  @doc """
  Sweeps the project for `pattern`, skipping what git ignores and never
  touching provider endpoints.

  In a git work tree the file set is exactly `git ls-files --cached --others
  --exclude-standard`: tracked plus untracked-not-ignored, so .gitignore
  rules at any depth, .git/info/exclude, and global excludes apply for free.
  Outside a git tree a recursive walk skips the common build/vendor
  directories (`_build`, `deps`, `node_modules`, `dist`, ...).

  Pattern may be a binary (a regex) or a precompiled `Regex`.

  Options:

    * `:cd` - directory to search; relative paths resolve against the
      project root (default: the project root itself)
    * `:path` - file or directory to search, or a list of them; matches stay
      relative to the searched base, and a missing path is an error
    * `:i` - case-insensitive match
    * `:include` - comma-separated string or list of basename globs to keep
      (e.g. `"*.ex,*.go"` or `"*.{ex,go}"`); a glob containing "/" matches
      the relative path
    * `:exclude` - comma-separated string or list of basename globs to skip
    * `:limit` - stop after this many matches

  Any other option is an error.

  Returns `{:ok, matches}` where each match is `%{path, line, text}` with
  `path` relative to the searched base, or `{:error, reason}`.

      {:ok, handler_matches} = Brood.grep("def handle_call", include: "*.ex")
      #=> {:ok, [%{path: "server/lib/brood.ex", line: 1, text: "..."}]}
  """
  def grep(pattern, opts \\ []) when is_list(opts) do
    Brood.Server.Grep.run(pattern, opts, Paths.agent_project_root())
  end

  @typedoc "A read-only operation supported by `gather/1`."
  @type gather_operation ::
          :whoami
          | :agents
          | :background_jobs
          | {:read, String.t()}
          | {:grep, String.t() | Regex.t()}
          | {:grep, String.t() | Regex.t(), keyword()}

  @doc """
  Runs named, read-only operations sequentially and isolates each result.

  The input is a keyword list with unique names. Supported operations are
  `:whoami`, `:agents`, `:background_jobs`, `{:read, path}`,
  `{:grep, pattern}`, and `{:grep, pattern, options}`. Arbitrary functions are
  intentionally unsupported so this API cannot hide mutations inside a batch.

  Raw return values become `{:ok, value}`. Existing `{:ok, value}` and
  `{:error, reason}` results are preserved. An exception, throw, or exit in one
  operation becomes an error under that name without preventing later reads.

      Brood.gather(
        identity: :whoami,
        handlers: {:grep, "def handle_call", [include: "*.ex"]},
        prompt: {:read, "server/priv/prompts/api.md"}
      )
  """
  @spec gather(keyword(gather_operation())) ::
          %{optional(atom()) => {:ok, term()} | {:error, term()}}
  def gather(operations) when is_list(operations) do
    read_paths =
      for {_name, {:read, path}} <- operations, is_binary(path), do: path

    if match?([_, _ | _], read_paths) do
      Runtime.warm_reads(read_paths)
    end

    Enum.reduce(operations, %{}, fn {name, operation}, results when is_atom(name) ->
      Map.put(results, name, gather_one(operation))
    end)
  end

  defp gather_one(operation) do
    try do
      operation
      |> run_gather_operation()
      |> normalize_gather_result()
    rescue
      exception ->
        {:error, {:exception, exception.__struct__, Exception.message(exception)}}
    catch
      kind, reason -> {:error, {kind, reason}}
    end
  end

  defp run_gather_operation(:whoami), do: whoami()
  defp run_gather_operation(:agents), do: agents()
  defp run_gather_operation({:agents, opts}) when is_list(opts), do: agents(opts)
  defp run_gather_operation(:background_jobs), do: background_jobs()
  defp run_gather_operation({:read, path}) when is_binary(path), do: read(path)
  defp run_gather_operation({:grep, pattern}), do: grep(pattern)

  defp run_gather_operation({:grep, pattern, options}) when is_list(options),
    do: grep(pattern, options)

  defp run_gather_operation(operation), do: {:error, {:unsupported_operation, operation}}

  defp normalize_gather_result({:ok, _value} = result), do: result
  defp normalize_gather_result({:error, _reason} = result), do: result
  defp normalize_gather_result(value), do: {:ok, value}

  @doc """
  File mutation events for `path` in this agent's project, oldest first.

  Actor kinds are `agent`, `gateway`, `daemon`, and `mcp`. Events are
  ordered by `ts_us` ascending.
  """
  def attribution(path) when is_binary(path),
    do: Mutations.attribution(mutations_project_root(), path)

  @doc """
  File mutation events for each of `paths` in this agent's project.

  Returns `%{path => [event, ...]}` for paths that have events. Actor kinds
  are `agent`, `gateway`, `daemon`, and `mcp`. Events under each path are
  ordered by `ts_us` ascending.
  """
  def who_touched(paths) when is_list(paths),
    do: Mutations.who_touched(mutations_project_root(), paths)

  @doc """
  File mutation events for `actor_id` at or after `since_ts_us` in this
  agent's project, oldest first.

  Actor kinds are `agent`, `gateway`, `daemon`, and `mcp`. Events are
  ordered by `ts_us` ascending.
  """
  def mutations_since(actor_id, since_ts_us)
      when is_binary(actor_id) and is_integer(since_ts_us),
      do: Mutations.mutations_since(mutations_project_root(), actor_id, since_ts_us)

  defp mutations_project_root do
    case whoami() do
      nil ->
        Paths.project_root()

      id ->
        case AgentMetadata.load(id)[:project_root] do
          root when is_binary(root) and root != "" -> root
          _ -> Paths.project_root()
        end
    end
  end

  @doc """
  The routing registry: peer agents with id, name, description, and status.

  By default, returns non-archived agents in the caller's project scope.

  ## Options

    * `:cross_project` — when `true`, includes agents from all projects on this
      daemon (default `false`; matches `Brood.send/3`'s `cross_project: true`).
    * `:include_archived` — when `true`, includes archived agents (default `false`).
    * `:cross_machine` — when `true`, also includes agents on mesh-connected
      daemons on other machines. Each remote entry carries `node`,
      `remote: true`, and `address: "<node>/<id>"` — the exact string
      `Brood.send/2` takes.
    * `:node` — only agents on that mesh node (implies `cross_machine: true`).

  ## Examples

      peers = Brood.agents()
      all_peers = Brood.agents(cross_project: true)
      everywhere = Brood.agents(cross_machine: true)
      laptop = Brood.agents(node: "work-laptop")
      routable = Enum.filter(peers, &is_nil(&1.channel_owner))
      payments_owner = Enum.find(peers, &(&1.name == "payments-api"))
  """
  def agents(opts \\ []) when is_list(opts) do
    WorktreeLock.without_lock(Paths.agent_project_root(), fn ->
      cross_project? =
        Keyword.get(opts, :cross_project, false) or Keyword.get(opts, :all_projects, false)

      include_archived? = Keyword.get(opts, :include_archived, false)
      caller_root = caller_project_root()

      local =
        Agents.list()
        |> then(fn list ->
          if include_archived?, do: list, else: Enum.reject(list, & &1.archived)
        end)
        |> then(fn list ->
          if cross_project?,
            do: list,
            else: Enum.filter(list, &Agents.same_project?(&1[:project_root], caller_root))
        end)

      case Keyword.get(opts, :node) do
        # Naming a node means "that machine's agents", not "that machine's plus
        # mine": a caller that asked for one node and got its own roster mixed
        # in would address the wrong agent the first time two nodes ran the same
        # lane name.
        node when is_binary(node) ->
          if node == Mesh.node_name(),
            do: local,
            else: remote_agents(node, include_archived?)

        _ ->
          if Keyword.get(opts, :cross_machine, false) == true,
            do: local ++ remote_agents(nil, include_archived?),
            else: local
      end
    end)
  end

  # The default roster stays strictly local and project-scoped: a prompt that
  # routes by `Brood.agents/0` must not start addressing another machine
  # because someone configured a mesh. Reaching across machines is an explicit
  # ask, and naming a node is itself that ask.
  defp remote_agents(node, include_archived?) do
    Mesh.remote_agents()
    |> then(fn list ->
      if is_binary(node), do: Enum.filter(list, &(&1.node == node)), else: list
    end)
    |> then(fn list ->
      if include_archived?, do: list, else: Enum.reject(list, & &1.archived)
    end)
  end

  # The caller's project namespace: nil (unscoped) unless metadata pins a root.
  # A nil agent id (no bound whoami) reads as the unscoped view.
  defp caller_project_root do
    case whoami() do
      nil -> nil
      id -> AgentMetadata.load(id)[:project_root]
    end
  end

  @doc """
  Lists git worktrees of this agent's repository.

  Each entry is `%{path, head, branch, bare?, detached?, locked?, prunable?,
  current?, managed?, pr}`. `current?` is the tree this agent is working in;
  `managed?` is a worktree Brood Agent created under the state directory. `pr` is
  the open GitHub pull request for that branch when `gh` can see one, else
  `nil`. Returns `[]` when the project is not a git work tree.

  ## Examples

      Brood.worktrees()
      #=> [%{path: "/home/you/proj", branch: "main", current?: true, managed?: false},
      #    %{path: ".../worktrees/ab12/feat-foo", branch: "feat/foo", current?: false, managed?: true}]
  """
  def worktrees do
    root = Paths.agent_git_root()

    case GitWorktree.list(root) do
      {:ok, trees} ->
        trees
        |> then(&Extensions.invoke(Brood.Server.PullRequest, :attach, [&1, root], &1))
        |> Enum.map(&annotate_worktree(&1, root))

      {:error, _} ->
        []
    end
  end

  @doc """
  The GitHub pull request for this agent's current worktree, if `gh` can see one.

  Uses the installed `gh` CLI and existing `gh auth` — no extra OAuth flow.
  Returns `%{number, title, url, state, branch}` or `nil` when `gh` is
  missing, unauthenticated, or the checked-out branch has no pull request.

  ## Examples

      Brood.pull_request()
      #=> %{number: 3556, title: "Native git worktree support",
      #    url: "https://github.com/org/repo/pull/3556", state: "OPEN",
      #    branch: "feat/worktrees"}
  """
  def pull_request do
    root = Paths.agent_project_root()
    Extensions.invoke(Brood.Server.PullRequest, :lookup, [root], nil)
  end

  @doc """
  Creates a git worktree and points this agent at it.

  `branch` is created from `:base` (default: this agent's current HEAD) when
  it does not exist. An existing branch is reused; if some worktree already
  has it checked out, that worktree is attached instead of failing.

  The agent's roster scope stays the original project root, so it remains
  visible in the terminal that opened the repo. File, grep, and shell
  commands then run in the new worktree. The `project_root` binding updates
  on the next eval; assign `project_root = result.path` in this one.

  `opts`:
    * `:base` - start point for a new branch (default `"HEAD"`)
    * `:path` - explicit worktree directory (default: Brood Agent-managed location)
    * `:attach` - switch this agent onto the worktree (default `true`)

  Returns `{:ok, %{path, branch, created?, attached?}}` or `{:error, reason}`.

  ## Examples

      {:ok, wt} = Brood.worktree_add("feat/narrow-checkout")
      project_root = wt.path
  """
  def worktree_add(branch, opts \\ [])

  def worktree_add(branch, opts) when is_binary(branch) and is_list(opts) do
    attach? = Keyword.get(opts, :attach, true)
    root = Paths.agent_git_root()

    cond do
      String.trim(branch) == "" ->
        {:error, "branch is required"}

      attach? and is_nil(whoami()) ->
        {:error, "no agent to attach"}

      true ->
        case GitWorktree.add(root, branch, Keyword.take(opts, [:base, :path])) do
          {:ok, tree} ->
            attached? =
              if attach? do
                case attach_work_root(tree.path) do
                  :ok -> true
                  {:error, reason} -> throw({:worktree_error, reason})
                end
              else
                false
              end

            {:ok,
             %{
               path: tree.path,
               branch: tree.branch,
               created?: tree[:created?] == true,
               attached?: attached?
             }}

          {:error, reason} ->
            {:error, format_worktree_error(reason)}
        end
    end
  catch
    {:worktree_error, reason} -> {:error, format_worktree_error(reason)}
  end

  def worktree_add(_branch, _opts), do: {:error, "branch is required"}

  @doc """
  Points this agent at an existing worktree of the same repository.

  `target` is a worktree path or a branch name. Pass `:root` to return to
  the checkout the terminal opened (the roster scope). The `project_root`
  binding updates on the next eval.

  Returns `{:ok, %{path, branch}}` or `{:error, reason}`.
  """
  def use_worktree(target)

  def use_worktree(:root) do
    case attach_work_root(:root) do
      :ok ->
        root = Paths.agent_scope_root()
        {:ok, %{path: root, branch: GitWorktree.current_branch(root)}}

      {:error, reason} ->
        {:error, format_worktree_error(reason)}
    end
  end

  def use_worktree(target) when is_binary(target) do
    root = Paths.agent_git_root()

    case GitWorktree.resolve(root, target) do
      {:ok, tree} ->
        case attach_work_root(tree.path) do
          :ok -> {:ok, %{path: tree.path, branch: tree.branch}}
          {:error, reason} -> {:error, format_worktree_error(reason)}
        end

      {:error, reason} ->
        {:error, format_worktree_error(reason)}
    end
  end

  def use_worktree(_target), do: {:error, "worktree path or branch is required"}

  @doc """
  Removes a Brood Agent-managed worktree.

  Refuses the repository's main checkout and any path Brood Agent did not create.
  Agents still attached are moved back to the scope root first.

  `target` is a path or branch name. `opts` accepts `force: true` to remove
  a dirty worktree.

  Returns `{:ok, %{path, branch}}` or `{:error, reason}`.
  """
  def worktree_remove(target, opts \\ [])

  def worktree_remove(target, opts) when is_binary(target) and is_list(opts) do
    root = Paths.agent_git_root()

    case GitWorktree.resolve(root, target) do
      {:ok, tree} ->
        cond do
          GitWorktree.primary?(root, tree.path) ->
            {:error, "cannot remove the repository's main worktree"}

          not GitWorktree.managed_path?(tree.path) ->
            {:error, "refusing to remove a worktree Brood Agent did not create"}

          true ->
            detach_agents_from(tree.path)

            case GitWorktree.remove(root, tree.path, Keyword.take(opts, [:force])) do
              :ok -> {:ok, %{path: tree.path, branch: tree.branch}}
              {:error, reason} -> {:error, format_worktree_error(reason)}
            end
        end

      {:error, reason} ->
        {:error, format_worktree_error(reason)}
    end
  end

  def worktree_remove(_target, _opts), do: {:error, "worktree path or branch is required"}

  defp annotate_worktree(tree, root) do
    current = Paths.normalize_root(Paths.agent_project_root())
    path = Paths.normalize_root(tree.path) || tree.path

    tree
    |> Map.put(:current?, current != nil and path == current)
    |> Map.put(:managed?, GitWorktree.managed_path?(tree.path))
    |> Map.put(:primary?, GitWorktree.primary?(root, tree.path))
  end

  defp attach_work_root(:root) do
    case whoami() do
      nil -> {:error, "no agent to attach"}
      id -> persist_work_root(id, nil)
    end
  end

  defp attach_work_root(path) when is_binary(path) do
    case whoami() do
      nil ->
        {:error, "no agent to attach"}

      id ->
        scope = AgentMetadata.load(id)[:project_root]
        normalized = Paths.normalize_root(path)

        cond do
          is_nil(normalized) ->
            {:error, "invalid worktree path"}

          not File.dir?(normalized) ->
            {:error, "worktree path does not exist"}

          is_binary(scope) and scope != "" and
              not GitWorktree.same_repository?(scope, normalized) ->
            {:error, "worktree is not in this agent's repository"}

          true ->
            work_root =
              if is_binary(scope) and Paths.normalize_root(scope) == normalized,
                do: nil,
                else: normalized

            persist_work_root(id, work_root)
        end
    end
  end

  defp persist_work_root(id, work_root) do
    case Agents.update_metadata(id, %{work_root: work_root}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp detach_agents_from(path) do
    normalized = Paths.normalize_root(path)

    Agents.list()
    |> Enum.filter(&(Paths.normalize_root(&1[:work_root]) == normalized))
    |> Enum.each(fn agent ->
      _ = Agents.update_metadata(agent.id, %{work_root: nil})
    end)
  end

  defp format_worktree_error(:not_a_git_repository), do: "not a git repository"
  defp format_worktree_error(:not_found), do: "worktree not found"
  defp format_worktree_error(:invalid_branch), do: "branch is required"
  defp format_worktree_error(:invalid_path), do: "invalid worktree path"
  defp format_worktree_error(:path_exists), do: "worktree path already exists"
  defp format_worktree_error(:git_unavailable), do: "git is not available"
  defp format_worktree_error(:git_failed), do: "git worktree command failed"

  defp format_worktree_error(:ambiguous_remote_branch),
    do: "branch exists on multiple remotes"

  defp format_worktree_error(reason) when is_binary(reason), do: reason
  defp format_worktree_error(reason), do: inspect(reason)

  @doc """
  Pending peer dispatches for this agent, oldest first, as `{:ok, messages}`.

  Peer reports land here rather than interrupting a run, so an agent supervising
  delegated work reads this instead of blocking on a reply.

  The user's own queued messages are deliberately absent. Queuing is how the
  user decides when this agent reads something: text typed during a run waits
  until the run settles, or until they steer it in early, and it is visible to
  them in the terminal's queue the whole time. Reading it here would answer
  something they have not released - and it arrives again on delivery, so the
  work lands twice. There is nothing to poll for: a queued message becomes an
  ordinary user turn by itself.

  Note the `{:ok, _}` wrapper: matching a bare list against the result raises
  a MatchError.

  ## Examples

      {:ok, pending} = Brood.inbox()
      #=> {:ok, [%{id: "RAVd...", sender: "A8Us...", text: "...", hops: 7}]}

      {:ok, [worker_report | _]} = Brood.inbox()
  """
  def inbox, do: Agents.inbox(whoami())

  @doc """
  Replay an agent's journal events. The log is the source of truth: a
  reconnecting client (or an operator) rebuilds its view from this, not
  from live memory. `opts` may carry `:after` (last-seen event `at`) and
  `:limit`.
  """
  def journal(agent_id \\ nil, opts \\ [])

  def journal(opts, []) when is_list(opts), do: journal(whoami(), opts)

  def journal(agent_id, opts) when is_binary(agent_id) and is_list(opts),
    do: ConversationStore.events(agent_id, opts)

  def journal(nil, opts) when is_list(opts) do
    case whoami() do
      id when is_binary(id) -> ConversationStore.events(id, opts)
      _ -> {:error, "no agent"}
    end
  end

  @doc """
  Available subagent personas, selectable as the first argument of
  `Brood.spawn/3`.
  """
  def templates, do: Template.index()

  @doc """
  Returns a template's full definition (`:id`, `:name`, `:description`,
  `:prompt`, and any pinned `:provider`, `:model`, `:effort`, `:service_tier`,
  or `:orchestrator` flag).
  """
  def template(id) when is_binary(id), do: Template.load(id)

  @doc """
  Creates or updates a template under `templates_path/<id>/`.

  Accepts a map or keyword list with any subset of `:name`, `:description`,
  `:prompt`, `:provider`, `:model`, `:effort`, `:service_tier`, and boolean
  `:orchestrator` (`orchestrator: true` enables Orchestrator Mode automatically
  on spawn or creation). Omitted fields keep their existing values; pass `nil`
  or `""` to clear an optional routing field (`:provider`, `:model`, `:effort`,
  `:service_tier`), or `nil` to clear an `:orchestrator` override (restoring the built-in default on built-in templates).
  """
  def save_template(id, attrs) when is_binary(id), do: Template.save(id, attrs)

  @doc """
  Asks the user clarifying questions and ends the turn.

  Takes a question map or list of question maps: `:question` text, 2–4
  `:options` (`%{label: ..., description: ...}`), optional `:header` and
  `:multi_select`. To recommend an option, place it first and suffix its
  label with " (Recommended)". The turn stops after the current tool round;
  the user's answer arrives as the next user message.
  """
  def ask(questions, opts \\ [])

  def ask(question, opts) when is_binary(question) do
    ask(
      [
        %{
          question: question,
          header: Keyword.get(opts, :header),
          options: Keyword.get(opts, :options, []),
          multi_select: Keyword.get(opts, :multi_select, false)
        }
      ],
      []
    )
  end

  def ask(questions, _opts) do
    case Brood.Server.Question.normalize(questions) do
      {:ok, payload} ->
        WorktreeLock.without_lock(Paths.agent_project_root(), fn ->
          case Agents.post_question(whoami(), payload) do
            :ok -> {:ok, :awaiting_user}
            {:error, _} = error -> error
          end
        end)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Asks the user for a secret (API key, token) through a channel-specific form the
  agent never sees, and ends the turn. The terminal masks local input. Telegram
  warns that Telegram receives the message, accepts it only in a private chat,
  and fails closed unless the source message can be deleted first.

  Takes a name (`"EXA_API_KEY"`) or a map with `:name`, optional `:prompt`
  and `:hint`. The value is stored in `$BROOD_STATE_DIR/secrets.json` (0600)
  and can be referenced from `mcp.json` or `Brood.sh` as `${NAME}`. After the user
  submits or declines, a notice without the value arrives as the next
  user message.

  ## Examples

      Brood.ask_secret(%{
        name: "EXA_API_KEY",
        prompt: "Exa API key for web search",
        hint: "https://dashboard.exa.ai/api-keys"
      })
      #=> {:ok, :awaiting_user}
  """
  def ask_secret(request, opts \\ [])

  def ask_secret(name, opts) when is_binary(name) do
    ask_secret(
      %{
        name: name,
        prompt: Keyword.get(opts, :prompt),
        hint: Keyword.get(opts, :hint)
      },
      []
    )
  end

  def ask_secret(request, _opts) do
    case Brood.Server.SecretRequest.normalize(request) do
      {:ok, payload} ->
        WorktreeLock.without_lock(Paths.agent_project_root(), fn ->
          case Agents.post_secret(whoami(), payload) do
            :ok -> {:ok, :awaiting_user}
            {:error, _} = error -> error
          end
        end)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Lists stored secret names and metadata. Values are never returned.
  """
  def secrets do
    Brood.Server.Secrets.list()
  end

  @doc """
  Starts tracked work owned by the calling agent and returns its job id.

  The job runs outside the eval, so it holds no worktree lock: an eval that
  launches one returns immediately and stops blocking peers sharing the tree.

  **Do not poll it.** When the job settles, its label, status and output are
  delivered to this agent as a `[background job]` message - waking it if it is
  idle, arriving at the next tool break if it is mid-run. Jobs finishing
  together are batched into one message. So the way to wait for a background
  job is to end the turn; `Process.sleep/1` inside an eval only holds the
  worktree lock for the duration of the sleep and starves every other agent.

  ## Examples

      suite_job = Brood.background("full e2e", fn -> Brood.sh("bun run e2e") end)
      #=> "In2AA0ORjvsfV4Dg"

      # Nothing else to do here - end the turn and read the result when it lands.
  """
  def background(label, fun, options \\ [])
      when is_binary(label) and is_function(fun, 0) and is_list(options) do
    case BackgroundJobs.start(whoami(), label, fun, options) do
      {:ok, job} -> job.id
      error -> error
    end
  end

  @doc """
  Tracked work owned by the calling agent, including jobs that already settled.

  Each entry is a map with `:id`, `:label`, `:status` ("running", "completed",
  "failed" or "cancelled"), `:started_at`, `:finished_at`, and `:result` or
  `:error` for a job that settled. Reach for this to check on work in flight;
  a job that finishes reports itself, so this is not a polling loop.

  ## Examples

      running_jobs = Enum.filter(Brood.background_jobs(), &(&1.status == "running"))
      Enum.map(running_jobs, & &1.label)
      #=> ["full e2e"]
  """
  def background_jobs, do: BackgroundJobs.list(whoami())

  @doc """
  Tracked work across this project's agents, so long work is a swarm fact
  rather than a private one.

  `Brood.background_jobs(:swarm)` returns every peer's jobs in addition to this
  agent's, each entry carrying `:agent_id` and `:agent_name` alongside the
  fields `background_jobs/0` returns. Scoped to the calling agent's project, so
  it never exposes work from another codebase. `Brood.background_jobs(:mine)`
  is the same list `background_jobs/0` returns.

  Reach for it before starting expensive work a peer may already be running,
  and to see what is in flight across the swarm. Only the owner is notified
  when a job settles, and only the owner can cancel it.

  ## Examples

      suite_runs = Enum.filter(Brood.background_jobs(:swarm), &(&1.status == "running"))
      Enum.map(suite_runs, &{&1.agent_name, &1.label})
      #=> [{"observability", "full e2e"}]
  """
  def background_jobs(:mine), do: background_jobs()

  def background_jobs(:swarm) do
    owners =
      agents()
      |> Enum.concat(Enum.filter(Agents.list(), &(&1.id == whoami())))
      |> Map.new(&{&1.id, &1.name})

    BackgroundJobs.list_all()
    |> Enum.filter(&Map.has_key?(owners, &1.agent_id))
    |> Enum.map(&Map.put(&1, :agent_name, Map.get(owners, &1.agent_id, "")))
  end

  @doc "Cancels tracked work owned by the calling agent."
  def cancel_background(job_id) when is_binary(job_id),
    do: stop_job(job_id)

  @doc "Waits up to `timeout` ms for a background job and returns its result."
  def await_job(job_id, timeout \\ 30_000)
      when is_binary(job_id) and
             (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) do
    BackgroundJobs.await(whoami(), job_id, timeout)
  end

  @doc "Stops a background job owned by the calling agent."
  def stop_job(job_id) when is_binary(job_id),
    do: BackgroundJobs.cancel(whoami(), job_id)

  @doc "Returns the last `lines` lines of a background job's output."
  def job_output(job_id, lines \\ 50)
      when is_binary(job_id) and is_integer(lines) and lines > 0 do
    case BackgroundJobs.tail_output(whoami(), job_id, lines) do
      {:ok, tail} -> tail
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Shared skills with their descriptions, paths, and durable load counts."
  def skills, do: Skill.index_for(whoami())

  @doc "Loads a shared skill with its path header and increments its durable harness usage counter."
  def skill(name) when is_binary(name) do
    case Skill.load_with_meta_for(name, whoami()) do
      {:ok, %{name: skill_name, scope: scope, path: path, dir: dir, contents: contents}} ->
        "Skill: #{skill_name} (#{scope})\nPath: #{path}\nDirectory: #{dir}\n\n" <> contents

      error ->
        error
    end
  end

  @doc "Configured MCP servers with their status and tool definitions."
  def mcp do
    Enum.map(MCP.status(), fn server ->
      tools =
        case MCP.tools(server.id) do
          {:ok, tools} -> tools
          _ -> []
        end

      Map.put(server, :tools, tools)
    end)
  end

  @doc "Calls an MCP tool; returns {:ok, text} or {:error, reason}."
  def mcp(server_id, tool_name, arguments \\ %{}),
    do: MCP.call(server_id, tool_name, arguments)

  @doc """
  Re-reads $BROOD_STATE_DIR/mcp.json and reconciles running MCP servers.

  The file is read only at boot, so an edit to it has no effect until this is
  called; a newly added server stays absent from `Brood.mcp/0` until then.
  """
  def mcp_reload do
    WorktreeLock.without_lock(Paths.agent_project_root(), fn ->
      Brood.Server.MCP.Manager.reload()
    end)
  end

  @doc """
  Loaded userland Elixir extensions, including project-local extensions for
  the calling agent's project root.
  """
  def extensions do
    Extensions.list(project_root: Paths.agent_project_root(whoami()))
  end

  @doc """
  Recompiles and reloads userland Elixir extensions from disk
  (`$BROOD_STATE_DIR/extensions/*.ex` and `<project_root>/.agents/extensions/*.ex`)
  without restarting the daemon.
  """
  def extensions_reload do
    Extensions.reload(project_root: Paths.agent_project_root(whoami()))
  end

  @doc """
  The project's board of canonical user asks, grouped into columns.

  Returns %{backlog: [...], active: [...], done: [...], dropped: [...]} where
  each card carries id, title, status, owner_agent, timestamps, resurrection
  count, and turns_count (the full turn history lives in `board_card/1`).
  The board is scoped to the calling agent's project root.
  """
  def board do
    %{cards: cards} =
      Extensions.invoke(Brood.Server.Board, :snapshot, [board_root()], %{cards: []})

    statuses =
      Extensions.invoke(Brood.Server.Board, :statuses, [], ~w(backlog active done dropped))

    columns = Map.new(statuses, &{String.to_atom(&1), []})

    cards
    |> Enum.group_by(& &1.status)
    |> Enum.reduce(columns, fn {status, cards}, columns ->
      Map.put(columns, String.to_atom(status), cards)
    end)
  end

  @doc """
  Opens a card for work the swarm needs to do. The board is written by agents:
  nothing is recorded from a user turn automatically, so a card exists because
  an agent decided the work is real.

  Returns %{card: card, similar: [...]} where `similar` lists existing cards
  that resemble the title, strongest first. Duplicate detection belongs here,
  at the moment a card is opened - not in the middle of a conversation. When
  `similar` names the same work, drop the new card and use the existing one
  (`board_move/2` resurrects a done card).

  `opts` accepts `status:` (default "backlog") and `claim: true` to take
  ownership immediately.

  ## Examples

      %{card: checkout_card, similar: look_alikes} =
        Brood.board_open("Narrow-viewport checkout", claim: true)

      case look_alikes do
        [%{id: existing_id} | _] -> Brood.board_move(existing_id, "active")
        [] -> Brood.board_move(checkout_card.id, "active")
      end
  """
  def board_open(title, opts \\ []) when is_binary(title) and is_list(opts) do
    root = board_root()
    similar = recall(title, limit: 3)
    {claim?, opts} = Keyword.pop(opts, :claim, false)

    case Extensions.invoke(Brood.Server.Board, :open, [root, title, opts]) do
      {:ok, card} ->
        card =
          if claim? do
            case Extensions.invoke(Brood.Server.Board, :claim, [card.id, whoami()]) do
              {:ok, claimed} -> claimed
              _ -> card
            end
          else
            card
          end

        %{card: card, similar: similar}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "One board card with its full turn history, or nil when the id is unknown."
  def board_card(card_id) when is_binary(card_id),
    do: Extensions.invoke(Brood.Server.Board, :card, [card_id], nil)

  @doc """
  Takes ownership of a card, first claim wins. Returns {:ok, card} or
  {:error, {:assigned, other_agent_id}} when a peer already owns it.
  """
  def board_claim(card_id) when is_binary(card_id),
    do: Extensions.invoke(Brood.Server.Board, :claim, [card_id, whoami()])

  @doc "Reassigns a card to `agent_id` regardless of its current owner."
  def board_assign(card_id, agent_id) when is_binary(card_id) and is_binary(agent_id),
    do: Extensions.invoke(Brood.Server.Board, :assign, [card_id, agent_id])

  @doc """
  Moves a card along the guarded lifecycle: backlog -> active -> done |
  dropped, plus "active" from a done/dropped card, which resurrects it and
  counts the recurrence. Illegal moves return
  {:error, {:invalid_transition, from, to}}.
  """
  def board_move(card_id, status) when is_binary(card_id) and is_binary(status) do
    case {Extensions.invoke(Brood.Server.Board, :card, [card_id], nil), status} do
      {%{status: from}, "active"} when from in ["done", "dropped"] ->
        Extensions.invoke(Brood.Server.Board, :resurrect, [card_id])

      _ ->
        Extensions.invoke(Brood.Server.Board, :move, [card_id, status])
    end
  end

  @doc "Renames a card (titles are trimmed to ~80 characters)."
  def board_retitle(card_id, title) when is_binary(card_id) and is_binary(title),
    do: Extensions.invoke(Brood.Server.Board, :retitle, [card_id, title])

  @doc """
  Fuzzy recall over the project's cards: has this been asked before?

  Returns [%{score, strength, id, title, status, owner_agent, resurrected,
  turns_count}] strongest first, including weak (suggestion-grade) matches
  with their scores. `opts` accepts `limit:` (default 5).
  """
  def recall(text, opts \\ []) when is_binary(text) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 5)
    strong_threshold = Extensions.invoke(Brood.Server.Board, :strong_threshold, [], 0.6)

    Extensions.invoke(Brood.Server.Board, :match, [board_root(), text], [])
    |> Enum.take(limit)
    |> Enum.map(fn {score, card} ->
      %{
        score: Float.round(score, 3),
        strength: if(score >= strong_threshold, do: :strong, else: :weak),
        id: card.id,
        title: card.title,
        status: card.status,
        owner_agent: card.owner_agent,
        resurrected: card.resurrected,
        turns_count: length(card.turns)
      }
    end)
  end

  defp board_root, do: Paths.agent_scope_root(whoami())

  @doc "Lists configured channel summaries without exposing credentials."
  def channels, do: Channels.list()

  @doc "Returns one channel summary."
  def channel_status(channel) when is_binary(channel), do: Channels.status(channel)

  @doc "Persists channel display config and reconciles it without a daemon restart."
  def configure_channel(channel, config) when is_binary(channel) and is_map(config),
    do: Channels.configure(channel, config)

  @doc "Disables and stops a channel without a daemon restart."
  def disable_channel(channel) when is_binary(channel), do: Channels.disable(channel)

  @doc """
  Pull an on-disk image (png, jpeg, gif, or webp — e.g. a simulator
  screenshot) into the current elixir_repl tool result.

  The bytes are stored durably. They ride back on this evaluation — not as a
  user message — so the model sees the picture with the call that loaded it.
  `caption` is optional context included alongside the image.

  Returns {:ok, %{media_type, sha256, bytes}} or {:error, reason} for a
  missing file, a non-image, or an oversize file.

  Examples:
      Brood.see("/tmp/simulator.png")
      Brood.see("shot.png", "What is on this screen?")
  """
  def see(path, caption \\ "") when is_binary(path) and is_binary(caption) do
    with agent_id when is_binary(agent_id) <- whoami() || {:error, :no_agent},
         {:ok, stored} <- Attachments.intake(Path.expand(path), agent_id) do
      attachment =
        stored
        |> Map.take([:path, :media_type, :sha256])
        |> then(fn att ->
          case String.trim(caption) do
            "" -> att
            text -> Map.put(att, :caption, text)
          end
        end)

      # The eval worker is the only process that can attach these to the
      # in-flight elixir_repl result. Called outside an eval the stash is
      # simply unused: the file is still stored, and the caller still gets
      # the metadata.
      Process.put(
        :brood_eval_attachments,
        Process.get(:brood_eval_attachments, []) ++ [attachment]
      )

      {:ok, Map.take(stored, [:media_type, :sha256, :bytes])}
    end
  end

  @doc """
  Search agent transcripts for a substring.

  Examples:
      Brood.search("goal")
      Brood.search("provider switch", limit: 10, include_retired: true)
      Brood.search("elixir_repl", include_tools: true, agent_id: "agent-9")
  """
  def search(query, opts \\ []) when is_binary(query),
    do: ConversationStore.search(query, opts)

  @doc """
  Admin method, deliberately absent from the agent system prompt: removes an
  agent from the conversation list once its current run settles. The data
  stays on disk but the agent never appears anywhere again. Use to reap
  agents from the archives; pass no argument to delete yourself.
  """
  def delete(agent_id \\ nil), do: Agents.retire(agent_id || whoami())

  @doc """
  Configures an OpenAI-compatible provider's reachable endpoint, persisting it
  after a live probe — **without touching this conversation's model**.

  `provider` is `"llamacpp"` (llama-server), `"ollama"`, or a custom slug
  (`"vllm"`, `"lmstudio"`, …). `host` is the URL the **daemon** can reach —
  a URL, `host:port`, or empty for a local provider's default
  (`http://127.0.0.1:8080` / `http://127.0.0.1:11434`). Custom providers
  require a host. Pass `key:` for a gated gateway. The daemon probes the
  endpoint before storing; a miss is refused with a reachability hint, so a
  Docker daemon cannot silently aim at its own loopback.

  Configuration is durable and model-neutral: the provider's models join the
  catalog, but the agent keeps running whatever model it was on. Running this
  conversation on the endpoint is a separate, deliberate step — call
  `set_model/3`, for example to point a debugging session at a gateway.

  ## Examples

      Brood.configure_provider("llamacpp", "http://127.0.0.1:8081")
      #=> {:ok, %{provider: "llamacpp", host: "http://127.0.0.1:8081",
      #          default_model: "Qwen2.5-Coder-14B", models: [...]}}

      Brood.configure_provider("vllm", "http://127.0.0.1:8000")

      # Opt into running on it, as its own explicit gesture:
      Brood.set_model("llamacpp", "Qwen2.5-Coder-14B")
  """
  def configure_provider(provider, host \\ "", opts \\ [])
      when is_binary(provider) and is_binary(host) and is_list(opts) do
    if Brood.Server.Local.known?(provider) do
      Brood.Server.Local.configure(provider, host, opts)
    else
      Brood.Server.CustomProvider.configure(provider, host, opts)
    end
  end

  @doc """
  Lists available models across providers.

  To keep large catalogs (like OpenRouter) readable, returns up to 10 models per
  provider (curated first) and 50 total by default, alongside per-provider counts.
  Pass a provider name, a search string, or options to narrow or expand:

      Brood.models()
      Brood.models("claude_code")
      Brood.models("opus")
      Brood.models("openrouter", query: "sonnet", limit: 25)
      Brood.models(live: false)
      Brood.models(all: true)

  Options:
    * `:provider` — filter to a single provider id
    * `:query` — case-insensitive substring match on provider, model, or hint
    * `:live` — query live provider catalogs (default `true`; `false` uses offline `known_models/0`)
    * `:all` — include unauthenticated/unavailable providers when `:live` is `true` (default `false`)
    * `:per_provider` — max models per provider (default `10`, or `:all` when `:provider` or `:query` is set)
    * `:limit` — overall max models returned (default `50`, or `:all`)
    * `:timeout` — live catalog timeout in ms (default `5_000`)
  """
  def models(filter_or_opts \\ [])

  def models(filter) when is_binary(filter) do
    trimmed = String.trim(filter)

    if Brood.Server.Provider.Router.supported?(trimmed),
      do: models(provider: trimmed),
      else: models(query: trimmed)
  end

  def models(opts) when is_list(opts) do
    live? = Keyword.get(opts, :live, true)
    all? = Keyword.get(opts, :all, false)
    provider_filter = Keyword.get(opts, :provider)
    query_filter = Keyword.get(opts, :query)
    filtered? = is_binary(provider_filter) or is_binary(query_filter)
    per_provider = Keyword.get(opts, :per_provider, if(filtered?, do: :all, else: 10))
    limit = Keyword.get(opts, :limit, 50)
    timeout = Keyword.get(opts, :timeout, 5_000)

    raw =
      if live? do
        Brood.Server.Provider.Router.available_models(timeout: timeout)
      else
        Brood.Server.Provider.Router.known_models()
      end

    entries =
      raw
      |> maybe_filter_available(live? and not all?)
      |> maybe_filter_provider(provider_filter)
      |> maybe_filter_query(query_filter)

    provider_order = entries |> Enum.map(& &1.provider) |> Enum.uniq()
    grouped = Enum.group_by(entries, & &1.provider)

    {selected, provider_summary} =
      Enum.reduce(provider_order, {[], %{}}, fn provider, {acc, summary} ->
        list =
          grouped
          |> Map.fetch!(provider)
          |> Enum.sort_by(fn entry ->
            {if(entry[:curated] == true, do: 0, else: 1), entry.model}
          end)

        taken =
          case per_provider do
            :all -> list
            n when is_integer(n) and n >= 0 -> Enum.take(list, n)
            _ -> Enum.take(list, 10)
          end

        {acc ++ taken, Map.put(summary, provider, %{total: length(list), shown: length(taken)})}
      end)

    capped =
      case limit do
        :all -> selected
        n when is_integer(n) and n >= 0 -> Enum.take(selected, n)
        _ -> Enum.take(selected, 50)
      end

    provider_summary =
      if length(capped) < length(selected) do
        shown_counts = Enum.frequencies_by(capped, & &1.provider)

        Map.new(provider_summary, fn {p, stats} ->
          {p, %{stats | shown: Map.get(shown_counts, p, 0)}}
        end)
      else
        provider_summary
      end

    %{
      models: Enum.map(capped, &compact_model_entry(&1, all?)),
      providers: provider_summary
    }
  end

  def models(provider, opts) when is_binary(provider) and is_list(opts) do
    models(Keyword.put(opts, :provider, provider))
  end

  defp maybe_filter_available(entries, true), do: Enum.filter(entries, &(&1[:available] == true))
  defp maybe_filter_available(entries, false), do: entries

  defp maybe_filter_provider(entries, provider) when is_binary(provider) and provider != "" do
    Enum.filter(entries, &(&1.provider == provider))
  end

  defp maybe_filter_provider(entries, _), do: entries

  defp maybe_filter_query(entries, query) when is_binary(query) do
    needle = query |> String.trim() |> String.downcase()

    if needle == "" do
      entries
    else
      Enum.filter(entries, fn entry ->
        Enum.any?([entry[:provider], entry[:model], entry[:hint]], fn val ->
          is_binary(val) and String.contains?(String.downcase(val), needle)
        end)
      end)
    end
  end

  defp maybe_filter_query(entries, _), do: entries

  defp compact_model_entry(entry, include_available?) do
    base = %{
      provider: entry.provider,
      model: entry.model,
      context_limit: entry[:context_limit]
    }

    base =
      if is_binary(entry[:hint]) and entry[:hint] != "",
        do: Map.put(base, :hint, entry.hint),
        else: base

    if include_available? and Map.has_key?(entry, :available),
      do: Map.put(base, :available, entry.available),
      else: base
  end

  @doc "Switches an agent's provider/model through the exact path the terminal's /model command uses: context-fit guarded, with a durable system marker delimiting the change."
  def set_model(provider, model, agent_id \\ nil)
      when is_binary(provider) and is_binary(model) do
    Agents.update_metadata(agent_id || whoami(), %{provider: provider, model: model})
  end

  @doc """
  Sets a context window through the exact path the terminal's `/limit`
  command uses. The value is remembered per provider/model.

  `limit` is a token count between 8_000 and 10_000_000, or `nil` to restore
  the catalog window.

  * `set_limit(limit)` — this conversation's current model
  * `set_limit(limit, agent_id)` — that conversation's current model
  * `set_limit(limit, provider, model)` — that model, without switching anyone

  ## Examples

      Brood.set_limit(200_000)
      Brood.set_limit(nil, worker_id)
      Brood.set_limit(200_000, "xai", "grok-4.6")
  """
  def set_limit(limit, agent_id \\ nil)

  def set_limit(limit, agent_id) when is_binary(agent_id) or is_nil(agent_id) do
    Agents.update_metadata(agent_id || whoami(), %{context_limit: limit})
  end

  @doc """
  `Brood.set_limit/3` — remember a `/limit` override for `provider`/`model`
  without switching any conversation onto that model.
  """
  def set_limit(limit, provider, model)
      when is_binary(provider) and is_binary(model) do
    Agents.put_context_limit(provider, model, limit)
  end

  @doc """
  Sets the automatic compaction threshold used before the next run. The ratio is
  install-wide: every live conversation picks it up.

  Accepts a fraction (`0.50`–`0.99`), a percent (`50`–`99`), or `nil` to
  restore the default 90%. Pass `agent_id` to name the conversation whose
  settings are reloaded first; omit it to target this one.

  ## Examples

      Brood.set_auto_compact(0.8)
      Brood.set_auto_compact(70, worker_id)
      Brood.set_auto_compact(nil)
  """
  def set_auto_compact(ratio, agent_id \\ nil) do
    Agents.update_metadata(agent_id || whoami(), %{compact_ratio: ratio})
  end

  @doc """
  Sets an agent's permission mode through the exact path the terminal's
  `/settings` change uses. The live REPL picks the new mode up on the next
  evaluation, not just the metadata file.

  `mode` is `"allow_all"`, `"approve"`, or `"manual"`. Pass `agent_id` to
  target a peer; omit it to set this conversation.

  ## Examples

      Brood.set_permission_mode("allow_all")
      Brood.set_permission_mode("approve", worker_id)
      Brood.set_permission_mode("manual")
  """
  def set_permission_mode(mode, agent_id \\ nil) do
    Agents.update_metadata(agent_id || whoami(), %{permission_mode: mode})
  end

  @doc """
  This conversation's permission mode, or a peer's when `agent_id` is given.
  """
  def permission_mode(agent_id \\ nil), do: Permission.get_mode(agent_id || whoami())

  @doc """
  Sets up the supported Docker daemon through the installed Brood terminal.

  Options are `:project`, `:address`, `:image`, and boolean `:with_clis`. The
  terminal remains the single owner of Docker hardening, gateway profiles, and
  readiness checks; this API does not duplicate that logic.
  """
  def setup_docker_daemon(opts \\ []) when is_list(opts) do
    project = Keyword.get_lazy(opts, :project, fn -> Paths.agent_project_root(whoami()) end)

    args =
      ["daemon", "setup", "docker", "--project", project]
      |> append_cli_option("--address", Keyword.get(opts, :address))
      |> append_cli_option("--image", Keyword.get(opts, :image))
      |> then(fn args ->
        if Keyword.get(opts, :with_clis, false), do: args ++ ["--with-clis"], else: args
      end)

    DaemonCLI.run(args, cd: project)
  end

  @doc """
  Calls one authenticated protocol method on a foreign Brood daemon.

  The gateway protocol is authenticated but not encrypted. Use loopback, a
  private trusted network, or an encrypted tunnel. The token value is read from
  `token_file` and is never returned.
  """
  def remote_daemon_call(address, token_file, method, params \\ %{}),
    do: GatewayClient.call(address, token_file, method, params)

  @doc "Configures a channel on a foreign daemon without editing its state files."
  def configure_remote_channel(address, token_file, channel, config)
      when is_binary(channel) and is_map(config) do
    remote_daemon_call(address, token_file, "channels.configure", %{
      "channel" => channel,
      "config" => config
    })
  end

  defp append_cli_option(args, _flag, nil), do: args

  defp append_cli_option(args, flag, value) when is_binary(value) and value != "",
    do: args ++ [flag, value]

  @doc "Halts a peer's live process mid-run without archiving it; the next message wakes it."
  def stop(agent_id) when is_binary(agent_id), do: Agents.stop(agent_id)

  @doc """
  Archives an agent: hidden from the routing registry and shown as inactive
  in the terminal, kept so the user can revisit the conversation. Peers can
  no longer reach it; only a new message from the user unarchives it.

  With no argument, archives the calling agent - valid only after a handoff
  that left it without work to own, or for a subagent whose work is reported.
  With an id, archives a peer whose duties this agent has superseded.
  """
  def archive(agent_id \\ nil) do
    case Agents.update_metadata(agent_id || whoami(), %{archived: true}) do
      {:ok, _summary} -> :ok
      error -> error
    end
  end

  @doc """
  Archives every visible agent in the current project except explicitly excluded agents.

  Pass an agent id, a list of agent ids, or `:self` through `:except`:

      Brood.archive_agents(except: :self)
      Brood.archive_agents(except: [Brood.whoami(), other_agent_id])

  All targets are attempted. The result contains archived and excluded ids plus
  any per-agent failures.
  """
  def archive_agents(options \\ []) when is_list(options) do
    excluded_ids =
      options
      |> Keyword.get(:except, [])
      |> List.wrap()
      |> Enum.map(fn
        :self ->
          whoami()

        id when is_binary(id) ->
          id

        invalid ->
          raise ArgumentError,
                "expected :except to contain agent ids or :self, got: #{inspect(invalid)}"
      end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    {targets, excluded} =
      agents()
      |> Enum.split_with(fn agent -> not MapSet.member?(excluded_ids, agent.id) end)

    {archived, failed} =
      Enum.reduce(targets, {[], []}, fn agent, {archived, failed} ->
        case archive(agent.id) do
          :ok -> {[agent.id | archived], failed}
          {:error, reason} -> {archived, [%{id: agent.id, reason: reason} | failed]}
        end
      end)

    result = %{
      archived: Enum.reverse(archived),
      excluded: Enum.map(excluded, & &1.id),
      failed: Enum.reverse(failed)
    }

    if result.failed == [], do: {:ok, result}, else: {:error, result}
  end

  @doc """
  Queues `text` in an agent's durable FIFO inbox by ID. A send never
  interrupts an active recipient run; it is delivered after that run settles.
  Pass `redirect: true` to request a cancellable terminal handoff. The task is
  delivered and this source agent is archived only after the countdown commits;
  Escape cancels without delivery or archival.
  """
  def send(agent_id, text), do: send(agent_id, text, [])

  @doc """
  `Brood.send/2` with delivery options.

  `redirect: true` requests the cancellable terminal handoff. `cross_project:
  true` permits a target outside the caller's project root, which is otherwise
  refused with `{:error, {:out_of_scope, root}}` so a dispatch cannot silently
  cross into another codebase.

  A target of the form `"<node>/<agent>"` routes over the daemon mesh to
  another machine, where `<agent>` is resolved as an agent id or the exact
  name of a live agent. The recipient sees `[from: <this-node>/<caller-id>]`
  and replying to that address routes back here, so a cross-machine exchange
  needs no addressing beyond the label the message arrived with.
  """
  def send(agent_id, text, opts)
      when is_binary(agent_id) and is_binary(text) and is_list(opts) do
    WorktreeLock.without_lock(Paths.agent_project_root(), fn ->
      case Mesh.split_address(agent_id) do
        {:ok, node, target} when node != "" ->
          if node == Mesh.node_name() do
            send_local(target, text, opts)
          else
            send_over_mesh(node, target, text)
          end

        _ ->
          send_local(agent_id, text, opts)
      end
    end)
  end

  defp send_local(agent_id, text, opts) do
    redirect? = Keyword.get(opts, :redirect, false)
    cross_project? = Keyword.get(opts, :cross_project, false)
    target_root = AgentMetadata.load(agent_id)[:project_root]
    caller_root = caller_project_root()

    cond do
      not cross_project? and not Agents.same_project?(target_root, caller_root) ->
        {:error, {:out_of_scope, target_root}}

      true ->
        send_dispatch(agent_id, text, redirect?)
    end
  end

  # Project scope is a property of one machine's filesystem, so it is not
  # checked across the mesh: the other daemon owns its own checkouts and
  # applies its own rules on arrival. The hop budget still decrements here,
  # exactly as it does locally, so a cross-machine relay cannot refill it.
  defp send_over_mesh(node, target, text) do
    caller = whoami()

    from =
      if is_binary(caller), do: Mesh.node_name() <> "/" <> caller, else: Mesh.node_name()

    Mesh.send_agent_message(
      node,
      node <> "/" <> target,
      text,
      max(Process.get(:brood_hops, 0) - 1, 0),
      from
    )
  end

  defp send_dispatch(agent_id, text, redirect?) do
    case Agents.send(
           whoami(),
           agent_id,
           text,
           max(Process.get(:brood_hops, 0) - 1, 0),
           redirect?
         ) do
      :ok -> :ok
      error -> error
    end
  end

  @doc """
  Atomically registers this agent's unique routing name and description.

  Raises on invalid input or name collision so a failed identify cannot look
  like a successful no-op inside elixir_repl (which only fails the tool call
  when evaluation raises).
  """
  def identify(name, description) when is_binary(name) and is_binary(description) do
    name = String.trim(name)
    description = String.trim(description)

    if name == "" or description == "" or String.length(description) > 200 do
      raise "invalid agent identity"
    end

    case Agents.update_metadata(whoami(), %{name: name, description: description}) do
      {:ok, _summary} -> :ok
      {:error, reason} when is_binary(reason) -> raise reason
      {:error, reason} -> raise "identify failed: #{inspect(reason)}"
    end
  end

  def identify(_name, _description), do: raise("invalid agent identity")

  @doc """
  Renames a peer agent, typically to replace a generic collision-prone name
  with a lane-specific one. Enforces the same uniqueness and validity rules
  as identify/2 and raises on failure so a failed rename cannot look like a
  successful no-op inside elixir_repl.
  """
  def rename(agent_id, name) when is_binary(agent_id) and is_binary(name) do
    name = String.trim(name)

    if name == "" do
      raise "invalid agent name"
    end

    case Agents.update_metadata(agent_id, %{name: name}) do
      {:ok, _summary} -> :ok
      {:error, reason} when is_binary(reason) -> raise reason
      {:error, reason} -> raise "rename failed: #{inspect(reason)}"
    end
  end

  def rename(_agent_id, _name), do: raise("invalid agent name")

  @doc """
  Spawns an agent and delivers `brief` as its first task. An optional
  template name selects a persona. `provider:` + `model:` (or an unambiguous
  `model:` from `Brood.models/0`) and optional `effort:` pin the model without
  touching global defaults.

  Default (`peer` absent or false): a child of the caller. Sets `parent_id`
  to the caller, `subagent: true`, and arms the parent report monitor.
  Optional `name:` persists roster identity (same normalize + uniqueness as
  peers). Optional `description:` is stored only with a name; description
  without `name:` fails closed. Omitted identity keeps the template/default.
  Name children `{scope}-{persona}` (`tui-implementer`) so the template
  stays visible.

  `peer: true`: a durable independent peer (named lane). Requires `name:`
  and `description:` and fails closed on collision or missing identity.
  `parent_id` is nil and `subagent` is false. Still inherits this agent's
  project root. No worktree unless `worktree:` is passed.

  Returns the new agent's id, or `{:error, reason}`. Bind the id — it is
  how you supervise the agent later.

  ## Examples

      payment_form_worker = Brood.spawn("Rework the payment form for narrow viewports. ...")
      research_worker = Brood.spawn("researcher", "Map the checkout UI. ...")
      implementer = Brood.spawn("implementer", brief, name: "tui-implementer", description: "Implements the TUI composer")
      payments_owner = Brood.spawn(task,
        peer: true,
        name: "payments-api",
        description: "Owns the payments service"
      )
  """
  def spawn(text) when is_binary(text), do: spawn("default", text, [])

  @doc """
  Two-argument spawn, disambiguated by shape: `spawn(brief, opts)` keeps the
  default persona, while `spawn(template, brief)` selects one with no options.
  `peer: true` is valid on the opts form, as is `name:` without `peer: true`.
  """
  def spawn(text, opts) when is_binary(text) and is_list(opts), do: spawn("default", text, opts)

  def spawn(template, text) when is_binary(template) and is_binary(text),
    do: spawn(template, text, [])

  @doc """
  Spawns under the named persona with delivery options, returning its id
  or `{:error, reason}`.

  A child inherits one fewer hop than its parent, so a chain of spawns
  terminates instead of recursing; a worker that has run out of hops is told so
  and must report back rather than delegate further.

  Pass `worktree: true` to give the child its own git worktree on a new
  `brood/<id>` branch from this agent's HEAD, or `worktree: "feat/foo"` /
  `worktree: [branch: "feat/foo", base: "main"]` to put it on a named
  branch. The child's roster scope stays this project.
  """
  def spawn(template, text, opts)
      when is_binary(template) and is_binary(text) and is_list(opts) do
    case Agents.spawn(whoami(), template, text, max(Process.get(:brood_hops, 0) - 1, 0), opts) do
      {:ok, agent_id} -> agent_id
      error -> error
    end
  end

  @doc """
  Adopts `agent_id` under the caller: persists `parent_id` and `subagent`,
  and moves the report monitor to this agent.

  Returns `{:ok, snapshot}` or `{:error, reason}`.
  """
  def reparent(agent_id) when is_binary(agent_id), do: reparent(agent_id, whoami(), [])

  @doc """
  Sets `agent_id`'s parent.

  `Brood.reparent(agent_id, parent_id)` parents under that agent.
  `Brood.reparent(agent_id, nil)` detaches it into an independent peer
  (`parent_id` nil, `subagent` false).

  Fail-closed: unknown id, self-parent, cycles, archived, channel-owned,
  and cross-project targets (`{:error, {:out_of_scope, root}}`) unless
  `cross_project: true`.
  """
  def reparent(agent_id, nil) when is_binary(agent_id), do: reparent(agent_id, nil, [])

  def reparent(agent_id, parent_id) when is_binary(agent_id) and is_binary(parent_id),
    do: reparent(agent_id, parent_id, [])

  def reparent(agent_id, opts) when is_binary(agent_id) and is_list(opts),
    do: reparent(agent_id, whoami(), opts)

  def reparent(agent_id, parent_id, opts)
      when is_binary(agent_id) and (is_binary(parent_id) or is_nil(parent_id)) and is_list(opts) do
    Agents.reparent(whoami(), agent_id, parent_id, opts)
  end

  @help_groups [
    {"Identity & discovery",
     ~w(whoami identify help gather grep read see search recall journal bindings version context attribution who_touched mutations_since)a},
    {"Editing, shell & jobs",
     ~w(edit sh sh_timeout background background_jobs await_job job_output stop_job cancel_background eval_file repl_failures)a},
    {"Agents & messaging",
     ~w(agents spawn send inbox ask ask_secret rename reparent archive archive_agents delete stop)a},
    {"Models & settings",
     ~w(models set_model set_limit set_auto_compact permission_mode set_permission_mode)a},
    {"Context", ~w(prune unprune compact)a},
    {"Todo", ~w(todos todo_write todo_add todo_start todo_complete todo_remove todo_clear)a},
    {"Worktrees", ~w(worktrees worktree_add worktree_remove use_worktree pull_request)a},
    {"Skills, templates & extensions",
     ~w(skill skills template templates save_template extensions extensions_reload reload)a},
    {"MCP & secrets", ~w(mcp mcp_reload secrets)a},
    {"Board", ~w(board board_assign board_card board_claim board_move board_open board_retitle)a}
  ]

  @doc """
  Lists the public `Brood` REPL API, grouped, with one-line summaries.

  Use `Brood.help(:name)` for a function's full documentation.
  """
  def help, do: Brood.Help.overview(__MODULE__, @help_groups)

  @doc """
  Full documentation and signatures for exported `Brood` functions.

  Accepts a name as an atom (`:set_limit`), a string (`"set_limit"` or
  `"set_limit/2"`), or a `{name, arity}` tuple. Returns the docs as a string,
  or `{:error, message}` when no exported function matches.
  """
  def help(name_or_arity), do: Brood.Help.lookup(__MODULE__, name_or_arity)
end
