defmodule Brood.Server.ClaudeCode do
  @moduledoc "Claude Code print-mode provider backed by Brood Agent's MCP REPL bridge."

  alias Brood.Server.{AgentRepl, Credentials, Prompt, ToolDescription}
  alias Brood.Server.ReplBridge
  alias Brood.Server.Provider.{Capabilities, Failure, Router, Termination, Timing}

  @tool "mcp__brood__elixir_repl"
  @default_model "claude-sonnet-5"

  # Idle limit for a run: how long it may stay completely silent before it is
  # declared stuck. "Silent" means neither the CLI stream nor the REPL bridge
  # showed a sign of life, so a legitimately long eval keeps the run alive
  # while a wedged one does not (see await_port and ReplBridge's heartbeat).
  #
  # This was 10 minutes against stream output alone, which never once fired in
  # practice: a run that sat 30 minutes waiting on a tool call it had already
  # issued died to the CLI's own 1800s MCP abort instead, leaving an orphaned
  # `claude` process and an unread request in our socket buffer.
  @idle_timeout 300_000
  @models_timeout 8_000
  @discovered_models_key {__MODULE__, :discovered_models}
  @effort_ladder ["low", "medium", "high", "xhigh", "max"]

  # Anthropic's active first-party API catalog. Full IDs pin a model instead of
  # floating with Claude Code's `opus`, `sonnet`, and `haiku` aliases. Retired
  # models are intentionally excluded; Mythos remains listed but marked as
  # invitation-only so its entitlement requirement is visible in the picker.
  @models [
    %{model: "claude-fable-5", context_limit: 1_000_000, hint: "Claude Fable 5 · current"},
    %{model: "claude-opus-5", context_limit: 1_000_000, hint: "Claude Opus 5 · current"},
    %{model: "claude-sonnet-5", context_limit: 1_000_000, hint: "Claude Sonnet 5 · current"},
    %{
      model: "claude-haiku-4-5-20251001",
      context_limit: 200_000,
      hint: "Claude Haiku 4.5 · current"
    },
    %{model: "claude-opus-4-8", context_limit: 1_000_000, hint: "Claude Opus 4.8 · active"},
    %{model: "claude-opus-4-7", context_limit: 1_000_000, hint: "Claude Opus 4.7 · active"},
    %{model: "claude-opus-4-6", context_limit: 1_000_000, hint: "Claude Opus 4.6 · active"},
    %{
      model: "claude-sonnet-4-6",
      context_limit: 1_000_000,
      hint: "Claude Sonnet 4.6 · active"
    },
    %{
      model: "claude-sonnet-4-5-20250929",
      context_limit: 200_000,
      hint: "Claude Sonnet 4.5 · active"
    },
    %{
      model: "claude-opus-4-5-20251101",
      context_limit: 200_000,
      hint: "Claude Opus 4.5 · active"
    },
    %{
      model: "claude-mythos-5",
      context_limit: 1_000_000,
      hint: "Claude Mythos 5 · limited access"
    }
  ]

  @doc "The supported model list (curated catalog and picker source of truth)."
  def models, do: @models

  @doc false
  def context_limit(model) when is_binary(model) do
    with nil <- discovered_context_limit(model),
         nil <- catalog_context_limit(model) do
      inferred_context_limit(model)
    end
  end

  def context_limit(_model), do: nil

  @doc false
  def supported_efforts(model) when is_binary(model) do
    case :persistent_term.get(@discovered_models_key, %{}) do
      %{^model => %{effort_levels: levels}} when is_list(levels) -> levels
      _ -> nil
    end
  end

  def supported_efforts(_model), do: nil

  @doc false
  def clear_discovered_models do
    :persistent_term.erase(@discovered_models_key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp discovered_context_limit(model) do
    case :persistent_term.get(@discovered_models_key, %{}) do
      %{^model => %{context_limit: limit}} when is_integer(limit) and limit > 0 -> limit
      _ -> nil
    end
  end

  defp catalog_context_limit(model) do
    case Enum.find(@models, &(&1.model == model)) do
      %{context_limit: limit} -> limit
      nil -> nil
    end
  end

  defp inferred_context_limit(model) do
    cond do
      Regex.match?(~r/^claude-[a-z]+-(3|4-0|4-1|4-5)(?:-|$)/, model) -> 200_000
      Regex.match?(~r/^claude-[a-z]+-(4-[6-9]|[5-9]|\d{2,})(?:-|$)/, model) -> 1_000_000
      true -> nil
    end
  end

  @doc "Declared adapter capabilities for Claude Code CLI sessions."
  def capabilities do
    %Capabilities{
      native_session?: true,
      per_step_usage?: true,
      steering?: true,
      pruning?: false,
      compaction?: true
    }
  end

  def list_models(opts \\ []) do
    case executable(opts) do
      nil ->
        {:error, {:credentials, "Claude Code is not installed; install the `claude` command"}}

      claude ->
        models =
          case discover_models(claude, opts) do
            [_ | _] = discovered ->
              if Keyword.get(
                   opts,
                   :remember_discovered,
                   not Keyword.has_key?(opts, :models_runner)
                 ) do
                remember_discovered_models(discovered)
              end

              discovered

            _ ->
              Enum.map(@models, &Map.put(&1, :provider, "claude_code"))
          end

        {:ok, %{models: models, source: :claude_code}}
    end
  end

  defp discover_models(claude, opts) do
    timeout = Keyword.get(opts, :models_timeout, @models_timeout)

    runner =
      Keyword.get(opts, :models_runner, fn bin -> run_models_probe(bin, timeout) end)

    task = Task.async(fn -> runner.(claude) end)

    case Task.yield(task, timeout + 500) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, raw_models}} when is_list(raw_models) ->
        parse_initialize_models(raw_models)

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp run_models_probe(claude, timeout) do
    if File.exists?(claude) do
      args = [
        "-p",
        "--verbose",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--no-session-persistence",
        "--disable-slash-commands",
        "--setting-sources",
        "",
        "--tools",
        ""
      ]

      port =
        Port.open(
          {:spawn_executable, claude},
          [:binary, :exit_status, :use_stdio, :stderr_to_stdout, args: args]
        )

      req =
        Jason.encode!(%{
          type: "control_request",
          request_id: "brood-models",
          request: %{subtype: "initialize"}
        }) <> "\n"

      Port.command(port, req)
      deadline = System.monotonic_time(:millisecond) + timeout
      await_initialize_models(port, "", deadline)
    else
      {:error, :enoent}
    end
  rescue
    _ -> {:error, :probe_failed}
  end

  defp await_initialize_models(port, buffer, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        combined = buffer <> chunk
        lines = String.split(combined, "\n")
        {complete, [rest]} = Enum.split(lines, -1)

        case extract_initialize_models(complete) do
          {:ok, models} ->
            close_probe_port(port)
            {:ok, models}

          :none ->
            await_initialize_models(port, rest, deadline)
        end

      {^port, {:exit_status, _status}} ->
        case extract_initialize_models([buffer]) do
          {:ok, models} -> {:ok, models}
          :none -> {:error, :no_models}
        end
    after
      remaining ->
        close_probe_port(port)
        {:error, :timeout}
    end
  end

  defp close_probe_port(port) do
    try do
      Port.close(port)
    catch
      _, _ -> :ok
    end
  end

  defp extract_initialize_models(lines) do
    Enum.find_value(lines, :none, fn line ->
      case Jason.decode(line) do
        {:ok,
         %{"type" => "control_response", "response" => %{"response" => %{"models" => models}}}}
        when is_list(models) ->
          {:ok, models}

        _ ->
          nil
      end
    end)
  end

  @doc false
  def parse_initialize_models(raw_models) when is_list(raw_models) do
    # Prefer named alias/id entries over the synthetic "default" entry when
    # both resolve to the same underlying model ID.
    non_default_resolved =
      raw_models
      |> Enum.reject(&(entry_field(&1, "value") == "default"))
      |> Enum.map(&resolved_model_id/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    raw_models
    |> Enum.reduce({[], MapSet.new()}, fn entry, {acc, seen} ->
      value = entry_field(entry, "value")
      id = resolved_model_id(entry)

      cond do
        not is_binary(id) or id == "" ->
          {acc, seen}

        value == "default" and MapSet.member?(non_default_resolved, id) ->
          {acc, seen}

        MapSet.member?(seen, id) ->
          {acc, seen}

        true ->
          {[normalize_discovered_model(id, entry) | acc], MapSet.put(seen, id)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  def parse_initialize_models(_), do: []

  defp resolved_model_id(entry) when is_map(entry) do
    case entry_field(entry, "resolvedModel") || entry_field(entry, "value") do
      id when is_binary(id) and id != "" -> String.trim(id)
      _ -> nil
    end
  end

  defp resolved_model_id(_), do: nil

  defp normalize_discovered_model(id, entry) do
    display_name = entry_field(entry, "displayName")
    description = entry_field(entry, "description")
    overflow? = entry_field(entry, "overflow") == true

    effort_levels =
      case entry_field(entry, "supportedEffortLevels") do
        levels when is_list(levels) ->
          if entry_field(entry, "supportsEffort") == false do
            []
          else
            Enum.filter(levels, &is_binary/1)
          end

        _ ->
          []
      end

    default_effort =
      cond do
        "medium" in effort_levels -> "medium"
        effort_levels != [] -> List.first(effort_levels)
        true -> "medium"
      end

    context_limit =
      case entry_field(entry, "contextWindow") || entry_field(entry, "maxContextWindow") do
        limit when is_integer(limit) and limit > 0 -> limit
        _ -> catalog_context_limit(id) || inferred_context_limit(id) || 1_000_000
      end

    hint =
      case {display_name, description} do
        {d, desc} when is_binary(d) and d != "" and is_binary(desc) and desc != "" ->
          "#{d} · #{desc}"

        {d, _} when is_binary(d) and d != "" ->
          d

        {_, desc} when is_binary(desc) and desc != "" ->
          desc

        _ ->
          id
      end

    %{
      provider: "claude_code",
      model: id,
      display_name: display_name,
      context_limit: context_limit,
      hint: hint,
      effort_levels: effort_levels,
      default_effort: default_effort,
      pinned: not overflow?,
      fast_mode: false
    }
  end

  defp entry_field(entry, key) when is_map(entry) do
    Map.get(entry, key)
  end

  defp remember_discovered_models(models) do
    existing = :persistent_term.get(@discovered_models_key, %{})

    merged =
      Enum.reduce(models, existing, fn m, acc ->
        Map.put(acc, m.model, %{
          context_limit: m.context_limit,
          effort_levels: m.effort_levels
        })
      end)

    :persistent_term.put(@discovered_models_key, merged)
  end

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    # Resolved once per run and carried in opts so the streamed metadata and the
    # final result make the same billing claim.
    opts = Keyword.put_new_lazy(opts, :service_tier, fn -> resolved_service_tier() end)

    with claude when is_binary(claude) <- executable(opts),
         brood when is_binary(brood) <- brood_executable(opts),
         {:ok, _} <- signed_in("claude_code", claude),
         {:ok, result} <- run(messages, repl, claude, brood, on_delta, on_tool, on_inbox, opts) do
      timings = Timing.measure(Map.get(result, :t_start), Map.get(result, :t_first), Timing.now())
      emit_turn(result, Keyword.get(opts, :model, @default_model), timings)

      {:ok,
       %{
         text: result.text,
         provider: "claude_code",
         model: result.model || Keyword.get(opts, :model, @default_model),
         context_limit:
           Router.context_limit(
             "claude_code",
             result.model || Keyword.get(opts, :model, @default_model)
           ),
         input_tokens: input_tokens(result.usage),
         cached_input_tokens: cache_tokens(result.usage),
         output_tokens: output_tokens(result.usage),
         effort: Keyword.get(opts, :effort, "medium"),
         service_tier: service_tier(opts),
         fast_mode: false,
         context_items: [],
         next_input: [],
         ttft_ms: timings.ttft_ms,
         duration_ms: timings.duration_ms,
         provider_session: %{session_id: result.session_id}
       }}
    else
      nil ->
        {:error,
         "Claude Code is not installed or Brood Agent's MCP bridge executable is unavailable"}

      # Callers persist the failure as prose, so the termination is rendered
      # here exactly as Provider.Loop renders it for the HTTP adapters.
      {:error, reason} ->
        {:error, Termination.describe(reason)}
    end
  end

  # The tier is a billing claim, not decoration: it rides into agent metadata and
  # the client's footer. It was hardcoded to "subscription" on every run, which
  # was false whenever the CLI authenticated with an ambient ANTHROPIC_API_KEY —
  # exactly the case that costs real money. Report what the resolved credential
  # actually is instead, keeping the field a plain string for its consumers.
  defp service_tier(opts) do
    case Keyword.get(opts, :service_tier) do
      tier when is_binary(tier) and tier != "" -> tier
      _ -> resolved_service_tier()
    end
  end

  defp resolved_service_tier do
    case Credentials.resolve("claude_code") do
      {:ok, %{tier: tier}} when is_binary(tier) and tier != "" -> tier
      # An unresolvable credential makes no subscription claim; a run that gets
      # this far is authenticating by some means Brood Agent could not name.
      _ -> "default"
    end
  end

  defp signed_in(provider_id, executable) do
    case Credentials.resolve_cli(provider_id, executable) do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, Failure.credential(provider_id, reason)}
    end
  end

  defp run(messages, repl, claude, brood, on_delta, on_tool, on_inbox, opts) do
    root = temp_root()
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    bridge =
      ReplBridge.start(repl, on_inbox, Keyword.get(opts, :authorization_context),
        activity: self(),
        on_event: on_tool,
        conversation: Keyword.get(opts, :conversation)
      )

    try do
      invocation = invocation(root, messages, claude, brood, bridge, opts)
      key = {__MODULE__, make_ref()}

      Process.put(
        key,
        initial_state(opts) |> Map.put(:repl, repl) |> Map.put(:t_start, Timing.now())
      )

      consume = fn chunk ->
        state = Process.get(key)
        Process.put(key, consume_chunk(state, chunk, on_delta, on_tool))
      end

      idle_timeout = Keyword.get(opts, :idle_timeout, @idle_timeout)
      runner = Keyword.get(opts, :run, &run_port(&1, &2, idle_timeout, bridge))

      outcome = runner.(invocation, consume)
      state = Process.delete(key) |> consume_tail(on_delta, on_tool)

      case outcome do
        {:ok, 0} -> finish(state)
        {:ok, status} -> {:error, command_error(status, invocation.stderr, state.error)}
        {:error, reason} -> {:error, "could not run Claude Code: #{Exception.message(reason)}"}
      end
    after
      ReplBridge.stop(bridge)
      File.rm_rf(root)
    end
  end

  defp invocation(root, messages, claude, brood, bridge, opts) do
    task = Path.join(root, "task.txt")
    prompt = Path.join(root, "system-prompt.txt")
    config = Path.join(root, "mcp.json")
    stderr = Path.join(root, "stderr.log")
    agent_id = Keyword.fetch!(opts, :agent_id)
    tools_disabled? = Keyword.get(opts, :tools, :default) == []

    File.write!(task, render_task(messages), [:binary])

    File.write!(prompt, Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end), [
      :binary
    ])

    File.write!(stderr, "", [:binary])

    mcp_servers =
      if tools_disabled? do
        %{}
      else
        %{
          "brood" => %{
            "type" => "stdio",
            "command" => brood,
            "args" => [
              "__mcp_stdio",
              bridge.host,
              Integer.to_string(bridge.port),
              bridge.token,
              agent_id
            ]
          }
        }
      end

    File.write!(config, Jason.encode!(%{"mcpServers" => mcp_servers}), [:binary])

    File.chmod!(task, 0o600)
    File.chmod!(prompt, 0o600)
    File.chmod!(config, 0o600)
    File.chmod!(stderr, 0o600)

    model = Keyword.get(opts, :model, @default_model)
    effort = Keyword.get(opts, :effort, "medium")

    tool_args =
      if tools_disabled? do
        # Compaction/control turns must not expose the REPL bridge.
        ["--tools", ""]
      else
        ["--tools", "", "--allowedTools", @tool]
      end

    args =
      [
        "-p",
        "--mcp-config",
        config,
        "--strict-mcp-config",
        "--system-prompt-file",
        prompt,
        "--settings",
        "{}",
        "--setting-sources",
        ""
      ] ++
        tool_args ++
        [
          "--permission-mode",
          "dontAsk",
          "--output-format",
          "stream-json"
        ] ++
        input_format_args(messages) ++
        [
          "--include-partial-messages",
          "--verbose",
          "--disable-slash-commands",
          "--no-chrome",
          "--model",
          model
        ] ++
        effort_args(model, effort) ++
        resume_args(Keyword.get(opts, :provider_session), model)

    %{command: claude, stdin: task, stderr: stderr, cwd: root, args: args}
  end

  defp effort_args(model, requested) do
    case supported_efforts(model) do
      [] ->
        []

      [_ | _] = supported ->
        ["--effort", clamp_effort(requested, supported)]

      nil ->
        if is_binary(requested) and requested != "", do: ["--effort", requested], else: []
    end
  end

  defp clamp_effort(requested, supported) do
    if requested in supported do
      requested
    else
      req_idx = Enum.find_index(@effort_ladder, &(&1 == requested))

      if is_integer(req_idx) do
        supported
        |> Enum.map(fn lvl -> {lvl, Enum.find_index(@effort_ladder, &(&1 == lvl)) || 0} end)
        |> Enum.min_by(fn {_lvl, idx} -> abs(idx - req_idx) end)
        |> elem(0)
      else
        if "medium" in supported, do: "medium", else: List.first(supported)
      end
    end
  end

  defp resume_args(%{provider: "claude_code", model: model, session_id: session_id}, model)
       when is_binary(session_id) and session_id != "",
       do: ["--resume", session_id]

  defp resume_args(_, _model), do: []

  defp run_port(invocation, consume, idle_timeout, bridge) do
    shell = System.find_executable("sh") || "/bin/sh"
    script = ~S|stdin=$1; stderr=$2; shift 2; exec "$@" < "$stdin" 2> "$stderr"|

    port =
      Port.open(
        {:spawn_executable, shell},
        [
          :binary,
          :exit_status,
          :use_stdio,
          args:
            ["-c", script, "sh", invocation.stdin, invocation.stderr, invocation.command] ++
              invocation.args,
          cd: invocation.cwd
        ]
      )

    # Port.close/1 detaches the pipes but leaves the OS process running, so a
    # timed-out or abandoned run used to leak a live `claude` (and its
    # __mcp_stdio child) for as long as the daemon stayed up. Reap on every
    # exit path, normal or not.
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    try do
      await_port(port, consume, idle_timeout, ReplBridge.activity_message(bridge))
    after
      reap(port, os_pid)
    end
  rescue
    error -> {:error, error}
  end

  @reap_grace_ms 2_000

  defp reap(port, os_pid) do
    if is_port(port) and Port.info(port) != nil, do: Port.close(port)
    if is_integer(os_pid), do: terminate_os_process(os_pid)
    :ok
  rescue
    _error -> :ok
  end

  defp terminate_os_process(os_pid) do
    pid = Integer.to_string(os_pid)
    signal(pid, "TERM")

    # A short grace, then non-negotiable. `kill -0` is the liveness probe, so a
    # process that already exited costs one failed call and nothing else.
    Enum.reduce_while(1..div(@reap_grace_ms, 100), :running, fn _, _ ->
      case System.cmd("kill", ["-0", pid], stderr_to_stdout: true) do
        {_, 0} ->
          Process.sleep(100)
          {:cont, :running}

        _ ->
          {:halt, :gone}
      end
    end)
    |> case do
      :running -> signal(pid, "KILL")
      :gone -> :ok
    end
  end

  defp signal(pid, name) do
    System.cmd("kill", ["-" <> name, pid], stderr_to_stdout: true)
    :ok
  rescue
    _error -> :ok
  end

  # An absolute wall-clock deadline killed long productive turns: a run
  # streaming steadily for ten minutes was cut off mid-work. Idle time is the
  # real stuck signal, so the clock resets on every chunk and the run only
  # dies after a silent stretch. Cancellation remains the user's lever for a
  # run that is active but unwanted.
  defp await_port(port, consume, idle_timeout, activity) do
    receive do
      {^port, {:data, data}} ->
        consume.(data)
        await_port(port, consume, idle_timeout, activity)

      {^port, {:exit_status, status}} ->
        {:ok, status}

      ^activity when not is_nil(activity) ->
        # The CLI is silent because it is waiting on a tool call we are
        # actively serving. That is work, not a stall.
        await_port(port, consume, idle_timeout, activity)
    after
      idle_timeout ->
        {:error,
         RuntimeError.exception(
           "Claude Code produced no output and its REPL bridge showed no activity for " <>
             "#{div(idle_timeout, 1000)}s; timed out"
         )}
    end
  end

  defp initial_state(opts) do
    %{
      tail: "",
      t_first: nil,
      text: nil,
      model: Keyword.get(opts, :model, @default_model),
      session_id: nil,
      usage: %{},
      error: nil,
      # The result event's own terminating signal ("success",
      # "error_max_turns", "error_during_execution") and its is_error flag.
      # A tripped safeguard arrives as an ordinary event on a process that
      # exits 0, so this is the only place the cause is stated; dropping it
      # left every terminal state reading as a generic empty round.
      subtype: nil,
      is_error?: false,
      parse_error: nil,
      partial?: false,
      blocks: %{},
      tools: %{},
      # Static per-run metadata fields ride in state so the settle path can
      # build a metadata.updated payload without threading opts through the
      # whole consume chain.
      effort: Keyword.get(opts, :effort, "medium"),
      service_tier: service_tier(opts)
    }
  end

  defp consume_chunk(state, chunk, on_delta, on_tool) do
    lines = String.split(state.tail <> chunk, "\n")
    {complete, [tail]} = Enum.split(lines, -1)
    state = Enum.reduce(complete, state, &consume_line(&2, &1, on_delta, on_tool))

    if byte_size(tail) > 4 * 1024 * 1024 do
      %{state | tail: "", parse_error: "Claude Code stream line exceeded 4 MiB"}
    else
      %{state | tail: tail}
    end
  end

  defp consume_tail(nil, _on_delta, _on_tool), do: initial_state([])

  defp consume_tail(state, on_delta, on_tool) do
    state = consume_line(%{state | tail: ""}, state.tail, on_delta, on_tool)
    state
  end

  defp consume_line(state, "", _on_delta, _on_tool), do: state

  defp consume_line(state, line, on_delta, on_tool) do
    case Jason.decode(line) do
      {:ok, event} ->
        consume_event(state, event, on_delta, on_tool)

      {:error, reason} ->
        %{state | parse_error: "invalid Claude Code stream JSON: #{Exception.message(reason)}"}
    end
  end

  defp consume_event(state, %{"type" => "stream_event", "event" => event}, on_delta, on_tool),
    do: consume_stream_event(state, event, on_delta, on_tool)

  defp consume_event(state, %{"type" => "assistant", "message" => message}, _on_delta, on_tool) do
    state
    |> Map.put(:model, message["model"] || state.model)
    |> Map.put(:usage, merge_usage(state.usage, message["usage"]))
    |> consume_content(message["content"] || [], on_tool)
  end

  defp consume_event(state, %{"type" => "user", "message" => message}, _on_delta, on_tool),
    do: consume_results(state, message["content"] || [], on_tool)

  defp consume_event(state, %{"type" => "result"} = event, on_delta, _on_tool) do
    text = event["result"]

    state =
      if is_binary(text) and text != "" and !state.partial? do
        on_delta.(text)
        %{state | partial?: true}
      else
        state
      end

    %{
      state
      | text: text || state.text,
        session_id: event["session_id"] || state.session_id,
        usage: merge_usage(state.usage, event["usage"]),
        subtype: result_subtype(event) || state.subtype,
        is_error?: event["is_error"] == true or state.is_error?,
        error: result_error(event) || state.error
    }
  end

  defp consume_event(state, _event, _on_delta, _on_tool), do: state

  defp consume_stream_event(
         state,
         %{"type" => "content_block_start", "index" => index, "content_block" => block},
         _on_delta,
         on_tool
       ) do
    state = put_in(state, [:blocks, index], block)

    case block do
      %{"type" => "thinking"} ->
        on_tool.(%{event: "reasoning.part"})
        state

      _ ->
        state
    end
  end

  defp consume_stream_event(
         state,
         %{"type" => "content_block_delta", "index" => index, "delta" => delta},
         on_delta,
         on_tool
       ) do
    case delta do
      %{"type" => "text_delta", "text" => text} ->
        on_delta.(text)
        %{state | partial?: true} |> Timing.stamp_first()

      %{"type" => "thinking_delta", "thinking" => text} ->
        on_tool.(%{event: "reasoning.delta", text: text})
        Timing.stamp_first(state)

      %{"type" => "input_json_delta", "partial_json" => json} ->
        call_id = get_in(state, [:blocks, index, "id"]) || "streaming"
        on_tool.(%{event: "tool.call.delta", tool: "elixir_repl", call_id: call_id, code: json})
        state

      _ ->
        state
    end
  end

  defp consume_stream_event(state, %{"type" => "message_start", "message" => message}, _, _),
    do: %{
      state
      | model: message["model"] || state.model,
        usage: merge_usage(state.usage, message["usage"])
    }

  defp consume_stream_event(state, %{"type" => "message_delta", "usage" => usage}, _, _),
    do: %{state | usage: merge_usage(state.usage, usage)}

  defp consume_stream_event(state, _event, _on_delta, _on_tool), do: state

  defp consume_content(state, content, on_tool) do
    Enum.reduce(content, state, fn
      %{"type" => "tool_use"} = block, acc -> start_tool(acc, block, on_tool)
      _, acc -> acc
    end)
  end

  defp start_tool(state, %{"id" => id, "name" => name, "input" => input}, on_tool)
       when name == @tool do
    if Map.has_key?(state.tools, id) do
      state
    else
      code = input["code"] || ""
      description = ToolDescription.normalize(input["description"], code)

      on_tool.(%{
        event: "tool.started",
        tool: "elixir_repl",
        call_id: id,
        code: code,
        description: description
      })

      put_in(state, [:tools, id], %{code: code, description: description})
    end
  end

  defp start_tool(state, _block, _on_tool), do: state

  defp consume_results(state, content, on_tool) do
    Enum.reduce(content, state, fn
      %{"type" => "tool_result", "tool_use_id" => id} = result, acc ->
        complete_tool(acc, id, result, on_tool)

      _, acc ->
        acc
    end)
  end

  defp complete_tool(state, id, result, on_tool) do
    case state.tools[id] do
      nil ->
        state

      tool ->
        output = result_content(result["content"])
        status = if result["is_error"] == true, do: "failure", else: "success"

        stats =
          Brood.Server.WorktreeLock.take_stats(AgentRepl.agent_id(state.repl)) ||
            %{files_changed: 0, lines_changed: 0, diff: []}

        attachments = AgentRepl.take_attachments(state.repl)

        on_tool.(%{
          event: "tool.completed",
          tool: "elixir_repl",
          call_id: id,
          code: tool.code,
          description: tool.description,
          status: status,
          output: output,
          attachments: attachments,
          files_changed: stats.files_changed,
          lines_changed: stats.lines_changed,
          diff: stats.diff
        })

        # Mirror the Provider.Loop per-round usage report: after each settled
        # tool round the accumulated input_tokens keep the terminal's context
        # meter live during long loops instead of freezing until the final
        # return. state.usage is the same merged accumulator the final
        # input_tokens/1 report reads, so the shapes agree with
        # response_metadata and the client's applyMetadata.
        on_tool.(%{event: "metadata.updated", metadata: usage_metadata(state)})

        update_in(state.tools, &Map.delete(&1, id))
    end
  end

  defp usage_metadata(state) do
    model = state.model

    %{
      model: model,
      context_limit: Router.context_limit("claude_code", model),
      input_tokens: input_tokens(state.usage),
      cached_input_tokens: cache_tokens(state.usage),
      output_tokens: output_tokens(state.usage),
      effort: state.effort,
      service_tier: state.service_tier
    }
  end

  defp result_content(content) when is_binary(content), do: content

  defp result_content(content) when is_list(content) do
    Enum.map_join(content, "", fn
      %{"text" => text} -> text
      other -> inspect(other)
    end)
  end

  defp result_content(content), do: inspect(content)

  defp finish(%{parse_error: error}) when is_binary(error) and error != "", do: {:error, error}

  defp finish(%{error: error} = state) when is_binary(error) and error != "",
    do: {:error, termination(state, error)}

  defp finish(%{text: text, session_id: session_id} = state)
       when is_binary(text) and text != "" and is_binary(session_id) and session_id != "",
       do: {:ok, state}

  # Text arrived but the CLI never named the session it came from: a hard
  # protocol failure, not an empty round, and never worth re-requesting.
  defp finish(%{text: text}) when is_binary(text) and text != "",
    do: {:error, "Claude Code returned no session ID"}

  defp finish(state), do: {:error, termination(state, nil)}

  # The native signal, as the shared vocabulary understands it. An is_error
  # result whose subtype carries no recognized meaning (an auth failure, say)
  # is still a deterministic error rather than a transient empty round, so it
  # reports Claude Code's own generic error signal and keeps the CLI's exact
  # subtype in the detail.
  defp termination(%{subtype: subtype, is_error?: is_error?}, detail) do
    # result_error/1 falls back to the subtype when the CLI supplied no prose;
    # the signal already carries that, so it is not repeated as detail.
    detail = if detail == subtype, do: nil, else: detail

    # A result the CLI flagged as an error is an error even when its subtype is
    # a token the shared table has not learned yet, so the fallback kind says
    # so rather than letting an unknown subtype read as a blank round. The
    # CLI's own token still travels verbatim as the signal.
    fallback = if is_error?, do: :error, else: :empty

    Termination.normalize("Claude Code", subtype, detail, fallback)
  end

  defp result_subtype(event) do
    case event["subtype"] do
      subtype when is_binary(subtype) and subtype != "" -> subtype
      _ -> nil
    end
  end

  defp result_error(%{"is_error" => true} = event) do
    event["result"] || event["error"] || event["subtype"] || "Claude Code failed"
  end

  defp result_error(_event), do: nil

  defp command_error(status, stderr, streamed_error) do
    detail =
      cond do
        is_binary(streamed_error) and streamed_error != "" -> streamed_error
        File.exists?(stderr) -> stderr |> File.read!() |> String.trim() |> String.slice(0, 4_000)
        true -> ""
      end

    "Claude Code exited with status #{status}" <> if(detail == "", do: "", else: ": " <> detail)
  end

  defp merge_usage(left, right) when is_map(right), do: Map.merge(left || %{}, right)
  defp merge_usage(left, _), do: left || %{}

  # `input_tokens/1` sums the three input counters into the single number the
  # context meter wants, discarding exactly the split that says whether the
  # cache is working. The telemetry event reports the split unsummed; the
  # metadata contract the client reads is deliberately left alone.
  defp emit_turn(result, fallback_model, timings) do
    usage = last_usage(result.usage)

    :telemetry.execute(
      [:brood, :provider, :turn],
      %{
        input_tokens: usage["input_tokens"] || 0,
        cache_read_tokens: usage["cache_read_input_tokens"] || 0,
        cache_creation_tokens: usage["cache_creation_input_tokens"] || 0,
        output_tokens: usage["output_tokens"] || 0
      }
      |> Map.merge(timings),
      %{provider: "claude_code", model: result.model || fallback_model}
    )
  end

  defp last_usage(usage) do
    case usage["iterations"] do
      iterations when is_list(iterations) and iterations != [] -> List.last(iterations)
      _ -> usage
    end
  end

  defp input_tokens(usage) do
    usage =
      case usage["iterations"] do
        iterations when is_list(iterations) and iterations != [] -> List.last(iterations)
        _ -> usage
      end

    (usage["input_tokens"] || 0) +
      (usage["cache_creation_input_tokens"] || 0) +
      (usage["cache_read_input_tokens"] || 0)
  end

  defp cache_tokens(usage) do
    usage = last_usage(usage)
    (usage["cache_creation_input_tokens"] || 0) + (usage["cache_read_input_tokens"] || 0)
  end

  defp output_tokens(usage) do
    last_usage(usage)["output_tokens"] || 0
  end

  # With image attachments the prompt travels as one stream-json user message
  # whose content mixes the flattened text with native base64 image blocks:
  # vision works without granting the CLI any filesystem tools. Text-only
  # turns keep the plain prompt file, which -p reads directly from stdin.
  defp render_task(messages) do
    case image_blocks(messages) do
      [] ->
        render_messages(messages)

      blocks ->
        Jason.encode!(%{
          type: "user",
          message: %{
            role: "user",
            content: [%{type: "text", text: render_messages(messages)} | blocks]
          }
        }) <> "\n"
    end
  end

  defp input_format_args(messages) do
    case image_blocks(messages) do
      [] -> []
      _blocks -> ["--input-format", "stream-json"]
    end
  end

  # A missing file degrades to text only (logged by Attachments), matching the
  # other providers' replay behaviour.
  defp image_blocks(messages) do
    messages
    |> Enum.flat_map(&Brood.Server.Attachments.from_message/1)
    |> Brood.Server.Attachments.normalize()
    |> Enum.flat_map(fn attachment ->
      with true <- Brood.Server.Attachments.image?(attachment.media_type),
           {:ok, data} <- Brood.Server.Attachments.base64(attachment) do
        [
          %{
            type: "image",
            source: %{type: "base64", media_type: attachment.media_type, data: data}
          }
        ]
      else
        _ -> []
      end
    end)
  end

  defp render_messages(messages) do
    messages
    |> Enum.map_join("\n\n", &render_message/1)
    |> then(
      &("Continue this Brood Agent conversation. Follow the system prompt and answer the latest user message.\n\n" <>
          &1)
    )
  end

  defp render_message(%{role: role, text: text} = message),
    do: "[#{role}]\n#{text}" <> attachment_lines(message)

  defp render_message(%{role: "tool", call_id: id, code: code, output: output} = message) do
    tool_name = message[:tool] || "elixir_repl"
    status = message[:status] || "success"
    "[assistant tool #{tool_name} (#{id})]\ncode:\n#{code}\n\n[tool result: #{status}]\n#{output}"
  end

  defp render_message(%{"role" => role, "content" => content}),
    do: "[#{role}]\n#{content_text(content)}"

  defp render_message(%{type: "message", role: role, content: content} = message),
    do: "[#{role}]\n#{content_text(content)}" <> attachment_lines(message)

  defp render_message(%{type: "function_call", call_id: id, name: name, arguments: arguments}),
    do: "[assistant tool #{name} (#{id})]\n#{arguments}"

  defp render_message(%{
         "type" => "function_call",
         "call_id" => id,
         "name" => name,
         "arguments" => arguments
       }),
       do: "[assistant tool #{name} (#{id})]\n#{arguments}"

  defp render_message(%{type: "function_call_output", call_id: id, output: output}),
    do: "[tool result (#{id})]\n#{content_text(output)}"

  defp render_message(%{"type" => "function_call_output", "call_id" => id, "output" => output}),
    do: "[tool result (#{id})]\n#{content_text(output)}"

  defp render_message(other), do: "[context]\n#{inspect(other)}"

  # The claude_code CLI has no image content parts in its prompt file; its
  # Read tool loads image files directly, so reference them by path.
  defp attachment_lines(message) do
    message
    |> Brood.Server.Attachments.from_message()
    |> Enum.map_join(fn %{path: path} -> "\n[attached image: #{path}]" end)
  end

  defp content_text(content) when is_binary(content), do: content

  defp content_text(content) when is_list(content) do
    Enum.map_join(content, "\n", fn item ->
      item[:text] || item["text"] || item[:output] || item["output"] || inspect(item)
    end)
  end

  defp content_text(content), do: inspect(content)

  defp executable(opts),
    do: Keyword.get_lazy(opts, :claude_executable, fn -> System.find_executable("claude") end)

  defp brood_executable(opts) do
    Keyword.get(opts, :brood_executable) || System.get_env("BROOD_CLIENT_EXECUTABLE") ||
      System.find_executable("brood")
  end

  defp temp_root do
    Path.join(
      Brood.Server.Paths.state_dir(),
      "tmp/claude-code-#{System.unique_integer([:positive, :monotonic])}"
    )
  end
end
