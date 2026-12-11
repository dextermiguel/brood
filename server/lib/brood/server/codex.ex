defmodule Brood.Server.Codex do
  @moduledoc """
  OpenAI Codex CLI provider (`codex exec --json` / `codex exec resume`) backed by
  Brood Agent's MCP REPL bridge.

  Brood Agent invokes the official `codex` binary directly and never reads,
  copies, or refreshes `~/.codex/auth.json`. Authentication and token lifecycle
  stay completely inside the `codex` CLI boundary.
  """

  alias Brood.Server.{
    AgentRepl,
    Attachments,
    Credentials,
    Paths,
    Prompt,
    ReplBridge,
    ToolDescription,
    WorktreeLock
  }

  alias Brood.Server.Provider.{Capabilities, Failure, Router, Termination, Timing}
  alias Brood.Server.Provider.Usage, as: ProviderUsage

  @default_model "gpt-5.6-luna"
  @default_context_limit 272_000
  @idle_timeout 300_000
  @models_timeout 8_000
  @reap_grace_ms 2_000
  @discovered_models_key {__MODULE__, :discovered_models}
  @effort_ladder ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
  # Bump whenever Codex session persistence invariants change so legacy threads
  # (e.g. v1 sessions created with an ephemeral deleted `-C` cwd) are not resumed
  # and instead recover cleanly via canonical transcript replay.
  @session_version 2

  @doc "Current persisted Codex CLI session schema version."
  def session_version, do: @session_version

  @doc "Persistent empty sandbox directory used as Codex CLI's `-C` / `cwd` across resumed turns."
  def sandbox_dir, do: Path.join(Paths.state_dir(), "codex-sandbox")

  @doc "Returns true when a persisted Codex session matches the current schema version and sandbox directory."
  def session_compatible?(session, expected_cwd \\ sandbox_dir())

  def session_compatible?(%{version: @session_version, cwd: cwd}, expected_cwd)
      when is_binary(cwd) and cwd != "" and is_binary(expected_cwd),
      do: cwd == expected_cwd

  def session_compatible?(_session, _expected_cwd), do: false

  @models [
    %{
      model: "gpt-5.6-sol",
      context_limit: 872_000,
      hint: "flagship balanced · ChatGPT subscription"
    },
    %{
      model: "gpt-5.6-terra",
      context_limit: 872_000,
      hint: "strongest reasoning · ChatGPT subscription"
    },
    %{
      model: "gpt-5.6-luna",
      context_limit: 872_000,
      hint: "fast and cheap · ChatGPT subscription"
    },
    %{
      model: "gpt-6-astra",
      context_limit: 872_000,
      hint: "newest flagship · ChatGPT subscription"
    }
  ]

  @doc "Fallback model list used when `codex debug models` is unavailable."
  def models, do: @models

  @doc "Declared adapter capabilities for Codex CLI sessions."
  def capabilities do
    %Capabilities{
      native_session?: true,
      per_step_usage?: false,
      steering?: true,
      pruning?: false,
      compaction?: true
    }
  end

  @doc false
  def context_limit(model) when is_binary(model) do
    with nil <- discovered_context_limit(model),
         nil <- catalog_context_limit(model) do
      nil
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

  @doc false
  def list_models(opts \\ []) do
    with codex when is_binary(codex) <- executable(opts),
         {:ok, credential} <- Credentials.resolve_cli("codex", codex) do
      models =
        case discover_models(codex, opts) do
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
            Enum.map(@models, &Map.put(&1, :provider, "codex"))
        end

      {:ok, %{models: models, source: credential.source}}
    else
      nil ->
        {:error, {:credentials, "Codex CLI is not installed; install the `codex` command"}}

      {:error, reason} ->
        {:error, {:credentials, reason}}
    end
  end

  defp discover_models(codex, opts) do
    timeout = Keyword.get(opts, :models_timeout, @models_timeout)
    runner = Keyword.get(opts, :models_runner, fn bin -> run_models_cmd(bin, timeout) end)

    task = Task.async(fn -> runner.(codex) end)

    case Task.yield(task, timeout + 500) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, output}} when is_binary(output) ->
        decode_models_json(output)

      {:ok, {output, 0}} when is_binary(output) ->
        decode_models_json(output)

      {:ok, %{"models" => _} = decoded} ->
        decode_model_catalog(decoded)

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # Redirect stderr away from stdout: `codex` prints PATH-alias warnings to
  # stderr, which would corrupt JSON decoding if merged with stdout.
  defp run_models_cmd(codex, timeout) do
    if File.exists?(codex) do
      shell = System.find_executable("sh") || "/bin/sh"
      command = "exec " <> shell_quote(codex) <> " debug models < /dev/null 2>/dev/null"

      port =
        Port.open({:spawn_executable, shell}, [
          :binary,
          :exit_status,
          :hide,
          args: ["-c", command]
        ])

      os_pid =
        case Port.info(port, :os_pid) do
          {:os_pid, pid} -> pid
          _ -> nil
        end

      deadline = System.monotonic_time(:millisecond) + timeout

      try do
        collect_models_output(port, [], deadline)
      after
        reap(port, os_pid)
      end
    else
      {:error, :enoent}
    end
  rescue
    _ -> {:error, :probe_failed}
  end

  defp collect_models_output(port, chunks, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        collect_models_output(port, [chunk | chunks], deadline)

      {^port, {:exit_status, 0}} ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:exit_status, status}} ->
        {:error, {:exit, status}}
    after
      remaining ->
        {:error, :timeout}
    end
  end

  defp decode_models_json(output) when is_binary(output) do
    case Jason.decode(output) do
      {:ok, decoded} when is_map(decoded) -> decode_model_catalog(decoded)
      _ -> []
    end
  end

  defp decode_model_catalog(%{"models" => models}) when is_list(models) do
    models
    |> Enum.filter(&(model_field(&1, "visibility") == "list"))
    |> Enum.map(fn entry ->
      model = model_field(entry, "slug")
      display_name = model_field(entry, "display_name")
      description = model_field(entry, "description")

      context_limit =
        model_field(entry, "max_context_window") || model_field(entry, "context_window")

      base = %{
        provider: "codex",
        model: model,
        display_name: display_name,
        hint: display_name || description || "ChatGPT subscription",
        context_limit:
          if(is_integer(context_limit) and context_limit > 0,
            do: context_limit,
            else: @default_context_limit
          )
      }

      base
      |> maybe_put_codex_efforts(entry)
      |> maybe_put_codex_default_effort(entry)
    end)
    |> Enum.filter(&(is_binary(&1.model) and &1.model != ""))
    |> Enum.sort_by(& &1.model)
  end

  defp decode_model_catalog(_body), do: []

  defp remember_discovered_models(models) when is_list(models) do
    existing = :persistent_term.get(@discovered_models_key, %{})

    merged =
      Enum.reduce(models, existing, fn entry, acc ->
        case entry do
          %{model: id} when is_binary(id) and id != "" ->
            info =
              %{}
              |> maybe_put_limit(Map.get(entry, :context_limit))
              |> maybe_put_levels(Map.get(entry, :effort_levels))

            if map_size(info) > 0, do: Map.put(acc, id, info), else: acc

          _ ->
            acc
        end
      end)

    :persistent_term.put(@discovered_models_key, merged)
  end

  defp maybe_put_limit(map, limit) when is_integer(limit) and limit > 0,
    do: Map.put(map, :context_limit, limit)

  defp maybe_put_limit(map, _), do: map

  defp maybe_put_levels(map, levels) when is_list(levels),
    do: Map.put(map, :effort_levels, levels)

  defp maybe_put_levels(map, _), do: map

  defp model_field(entry, key) when is_map(entry) do
    Map.get(entry, key) || Map.get(entry, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(entry, key)
  end

  defp model_field(_entry, _key), do: nil

  defp maybe_put_codex_efforts(base, entry) do
    raw =
      Map.get(entry, "supported_reasoning_levels") || Map.get(entry, :supported_reasoning_levels)

    case raw do
      levels when is_list(levels) ->
        efforts =
          levels
          |> Enum.map(fn
            %{"effort" => e} when is_binary(e) -> e
            %{effort: e} when is_binary(e) -> e
            e when is_binary(e) -> e
            _ -> nil
          end)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        Map.put(base, :effort_levels, efforts)

      _ ->
        base
    end
  end

  defp maybe_put_codex_default_effort(base, entry) do
    raw = Map.get(entry, "default_reasoning_level") || Map.get(entry, :default_reasoning_level)

    if is_binary(raw) and raw != "" do
      Map.put(base, :default_effort, raw)
    else
      base
    end
  end

  def complete(messages, repl),
    do: complete(messages, repl, fn _delta -> :ok end, fn _event -> :ok end)

  def complete(messages, repl, on_delta),
    do: complete(messages, repl, on_delta, fn _event -> :ok end)

  def complete(messages, repl, on_delta, on_tool),
    do: complete(messages, repl, on_delta, on_tool, fn -> [] end)

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    opts = Keyword.put_new(opts, :agent_id, AgentRepl.agent_id(repl) || "ephemeral")
    tools_disabled? = Keyword.get(opts, :tools, :default) == []
    ephemeral? = tools_disabled? or Keyword.get(opts, :ephemeral, false) == true

    with codex when is_binary(codex) <- executable(opts),
         brood <- maybe_brood_executable(opts, tools_disabled?),
         true <- tools_disabled? or is_binary(brood),
         {:ok, credential} <- signed_in("codex", codex) do
      tier =
        case Keyword.get(opts, :service_tier) do
          t when is_binary(t) and t != "" -> t
          _ -> Map.get(credential, :tier) || "default"
        end

      opts = Keyword.put(opts, :service_tier, tier)

      case run(messages, repl, codex, brood, on_delta, on_tool, on_inbox, opts) do
        {:ok, result} ->
          timings =
            Timing.measure(Map.get(result, :t_start), Map.get(result, :t_first), Timing.now())

          resolved_model = result.model || Keyword.get(opts, :model, @default_model)
          usage = result.usage || %ProviderUsage{}
          emit_turn(usage, resolved_model, timings)

          provider_session =
            if not ephemeral? and is_binary(result.session_id) and result.session_id != "" do
              %{
                provider: "codex",
                model: resolved_model,
                session_id: result.session_id,
                version: @session_version,
                cwd: result.cwd
              }
            else
              nil
            end

          # `codex exec --json` reports cumulative turn/thread billing in
          # `turn.completed.usage`, not single-request context window occupancy.
          # Omit `input_tokens` and `cached_input_tokens` from conversation
          # metadata so Brood's context meter and auto-compaction stay on the
          # canonical transcript estimate instead of falsely triggering after
          # multi-tool turns; full billing splits still emit via telemetry above.
          {:ok,
           %{
             text: result.text,
             provider: "codex",
             model: resolved_model,
             context_limit: Router.context_limit("codex", resolved_model),
             output_tokens: usage.output_tokens,
             effort: result.effort,
             service_tier: tier,
             fast_mode: false,
             context_items: [],
             next_input: [],
             ttft_ms: timings.ttft_ms,
             duration_ms: timings.duration_ms,
             provider_session: provider_session
           }}

        {:error, reason} ->
          {:error, Termination.describe(reason)}
      end
    else
      nil ->
        {:error, "Codex CLI is not installed; install the `codex` command"}

      false ->
        {:error,
         "Codex CLI is not installed or Brood Agent's MCP bridge executable is unavailable"}

      {:error, reason} ->
        {:error, Termination.describe(reason)}
    end
  end

  defp maybe_brood_executable(_opts, true), do: nil
  defp maybe_brood_executable(opts, false), do: brood_executable(opts)

  defp signed_in(provider_id, executable) do
    case Credentials.resolve_cli(provider_id, executable) do
      {:ok, credential} ->
        {:ok, credential}

      {:error, reason} ->
        # Avoid repeating `codex login` twice since Failure.credential adds
        # `Run \`codex login\`.` automatically from Credentials.external_login/1.
        cleaned = String.replace_suffix(reason, "; run `codex login`", "")
        {:error, Failure.credential(provider_id, cleaned)}
    end
  end

  defp run(messages, repl, codex, brood, on_delta, on_tool, on_inbox, opts) do
    root = Keyword.get_lazy(opts, :root, &temp_root/0)
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    bridge =
      ReplBridge.start(repl, on_inbox, Keyword.get(opts, :authorization_context),
        activity: self(),
        on_event: on_tool,
        conversation: Keyword.get(opts, :conversation),
        max_calls: Keyword.get(opts, :max_rounds)
      )

    try do
      invocation = invocation(root, messages, codex, brood, bridge, opts)
      key = {__MODULE__, make_ref()}

      Process.put(
        key,
        initial_state(opts, invocation)
        |> Map.put(:repl, repl)
        |> Map.put(:t_start, Timing.now())
      )

      consume = fn chunk ->
        state = Process.get(key)
        next = consume_chunk(state, chunk, on_delta, on_tool)
        Process.put(key, next)

        if is_binary(next.stale_session_error) and next.stale_session_error != "" do
          {:halt, {:stale_session, next.stale_session_error}}
        else
          :cont
        end
      end

      idle_timeout = Keyword.get(opts, :idle_timeout, @idle_timeout)
      runner = Keyword.get(opts, :run, &run_port(&1, &2, idle_timeout, bridge))

      outcome = runner.(invocation, consume)
      state = Process.delete(key) |> consume_tail(on_delta, on_tool)

      case outcome do
        _ when is_binary(state.stale_session_error) and state.stale_session_error != "" ->
          {:error, state.stale_session_error}

        {:ok, 0} ->
          finish(state)

        {:ok, status} ->
          {:error, command_error(status, invocation.stderr, state.error)}

        {:error, reason} ->
          {:error, "could not run Codex CLI: #{Exception.message(reason)}"}
      end
    after
      ReplBridge.stop(bridge)
      unless Keyword.get(opts, :keep_root, false), do: File.rm_rf(root)
    end
  end

  defp invocation(root, messages, codex, brood, bridge, opts) do
    task = Path.join(root, "task.txt")
    prompt = Path.join(root, "system-prompt.txt")
    stderr = Path.join(root, "stderr.log")
    hook = Path.join(root, "deny-builtin.sh")

    agent_id = Keyword.get(opts, :agent_id) || "ephemeral"
    tools_disabled? = Keyword.get(opts, :tools, :default) == []
    ephemeral? = tools_disabled? or Keyword.get(opts, :ephemeral, false) == true
    model = Keyword.get(opts, :model, @default_model)

    cwd = ensure_sandbox_dir!(opts)

    resume_id =
      if ephemeral?,
        do: nil,
        else: resume_session_id(Keyword.get(opts, :provider_session), model, cwd)

    instructions = Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)

    File.write!(task, render_messages(messages), [:binary])
    File.write!(prompt, instructions, [:binary])
    File.write!(stderr, "", [:binary])
    File.write!(hook, deny_hook_script(tools_disabled?), [:binary])

    File.chmod!(task, 0o600)
    File.chmod!(prompt, 0o600)
    File.chmod!(stderr, 0o600)
    File.chmod!(hook, 0o700)

    image_paths = materialize_images(messages, root)
    image_args = Enum.flat_map(image_paths, &["-i", &1])

    effort = resolve_effort(model, Keyword.get(opts, :effort, "medium"))

    config_args =
      build_config_args(prompt, hook, effort, tools_disabled?, brood, bridge, agent_id, cwd)

    ephemeral_args = if ephemeral?, do: ["--ephemeral"], else: []

    args =
      case resume_id do
        session_id when is_binary(session_id) ->
          # `codex exec resume` does not accept `-C` or `--color`; Codex restores
          # the thread's original `cwd` when spawning MCP servers and hooks, so
          # `cwd` must be the persistent `sandbox_dir` (never the ephemeral `root`).
          [
            "exec",
            "resume",
            "--json",
            "--ignore-user-config",
            "--ignore-rules",
            "--skip-git-repo-check",
            "--model",
            model,
            "--dangerously-bypass-hook-trust"
          ] ++
            image_args ++
            config_args ++
            [session_id, "-"]

        nil ->
          [
            "exec",
            "--json",
            "--ignore-user-config",
            "--ignore-rules",
            "--skip-git-repo-check",
            "--color",
            "never",
            "--model",
            model,
            "--dangerously-bypass-hook-trust",
            "-C",
            cwd
          ] ++
            ephemeral_args ++
            image_args ++
            config_args ++
            ["-"]
      end

    %{
      command: codex,
      args: args,
      cwd: cwd,
      stdin: task,
      stderr: stderr,
      prompt: prompt,
      hook: hook,
      resume_id: resume_id,
      ephemeral?: ephemeral?,
      effort: effort
    }
  end

  defp ensure_sandbox_dir!(opts) do
    dir = Keyword.get_lazy(opts, :sandbox_dir, &sandbox_dir/0)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  defp build_config_args(prompt, hook, effort, tools_disabled?, brood, bridge, agent_id, cwd) do
    # Match every tool via ".*" and enforce a strict allowlist inside
    # `deny-builtin.sh` (only `mcp__brood__*` is allowed on normal turns;
    # nothing is allowed when `tools: []`), blocking all built-in and
    # experimental Codex tools such as Bash, apply_patch, read_file, etc.
    matcher = ".*"

    base = [
      "sandbox_mode=\"read-only\"",
      "approval_policy=\"never\""
    ]

    effort_cfg =
      if is_binary(effort) and effort != "",
        do: ["model_reasoning_effort=#{toml_string(effort)}"],
        else: []

    shared = [
      "model_instructions_file=#{toml_string(prompt)}",
      "project_doc_max_bytes=0",
      "web_search=\"disabled\"",
      "agents.enabled=false",
      "features.shell_tool=false",
      "features.unified_exec=false",
      "features.view_image=false",
      "features.sleep_tool=false",
      "features.apps=false",
      "features.plugins=false",
      "features.browser_use=false",
      "features.computer_use=false",
      "features.image_generation=false",
      "features.multi_agent=false",
      "features.skip_host_skill_discovery=true",
      "features.omit_skill_descriptions=true",
      "hooks.PreToolUse=[{matcher=#{toml_string(matcher)},hooks=[{type=\"command\",command=#{toml_string(hook)}}]}]"
    ]

    mcp =
      if tools_disabled? do
        ["features.code_mode_host=false"]
      else
        mcp_args = [
          "__mcp_stdio",
          bridge.host,
          Integer.to_string(bridge.port),
          bridge.token,
          agent_id
        ]

        # Codex CLI models with `tool_mode: "code_mode_only"` route all tool
        # discovery and MCP calls through `code_mode_host`, so it must stay
        # enabled on tool-enabled turns while `deny-builtin.sh` blocks built-ins.
        # Pre-approving `brood.elixir_repl` prevents `approval_policy="never"`
        # from rejecting Brood's own MCP bridge; Brood's permission gate still
        # governs every eval inside ReplBridge.
        [
          "mcp_servers.brood.command=#{toml_string(brood)}",
          "mcp_servers.brood.args=#{toml_string_array(mcp_args)}",
          "mcp_servers.brood.cwd=#{toml_string(cwd)}",
          "mcp_servers.brood.enabled=true",
          "mcp_servers.brood.tools.elixir_repl.approval_mode=\"approve\""
        ]
      end

    Enum.flat_map(base ++ effort_cfg ++ shared ++ mcp, &["-c", &1])
  end

  defp deny_hook_script(true) do
    """
    #!/bin/sh
    cat >/dev/null
    printf '%s\\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Tools are disabled for this turn."}}'
    """
  end

  defp deny_hook_script(false) do
    """
    #!/bin/sh
    normalized=$(cat | tr -d ' \t\r\n')
    head=${normalized%%'"tool_input":'*}
    case "$head" in
      *'"tool_name":"mcp__brood__'* )
        exit 0
        ;;
      * )
        printf '%s\\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Built-in Codex tools are disabled in Brood Agent. Use the Brood elixir_repl MCP tool instead."}}'
        ;;
    esac
    """
  end

  defp resolve_effort(model, requested) do
    case supported_efforts(model) do
      [] ->
        nil

      [_ | _] = supported ->
        clamp_effort(requested, supported)

      nil ->
        if is_binary(requested) and requested != "", do: requested, else: nil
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

  defp resume_session_id(
         %{provider: "codex", model: model, session_id: session_id} = session,
         model,
         expected_cwd
       )
       when is_binary(session_id) and session_id != "" do
    if session_compatible?(session, expected_cwd), do: session_id, else: nil
  end

  defp resume_session_id(_, _model, _expected_cwd), do: nil

  defp materialize_images(messages, root) do
    messages
    |> Enum.flat_map(&Attachments.from_message/1)
    |> Attachments.normalize()
    |> Enum.with_index()
    |> Enum.flat_map(fn {attachment, idx} ->
      if Attachments.image?(attachment.media_type) do
        materialize_image(attachment, root, idx)
      else
        []
      end
    end)
  end

  defp materialize_image(%{path: path}, _root, _idx) when is_binary(path) do
    if File.regular?(path), do: [path], else: []
  end

  defp materialize_image(%{data: data, media_type: media_type}, root, idx)
       when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} ->
        ext = Attachments.extension(media_type)
        dest = Path.join(root, "image-#{idx}#{ext}")
        File.write!(dest, bytes, [:binary])
        File.chmod!(dest, 0o600)
        [dest]

      :error ->
        []
    end
  end

  defp materialize_image(_attachment, _root, _idx), do: []

  defp toml_string(value) when is_binary(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    "\"" <> escaped <> "\""
  end

  defp toml_string_array(values) when is_list(values) do
    "[" <> Enum.map_join(values, ",", &toml_string/1) <> "]"
  end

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

  defp await_port(port, consume, idle_timeout, activity) do
    receive do
      {^port, {:data, data}} ->
        case consume.(data) do
          {:halt, {:stale_session, _reason}} = halted ->
            {:error, halted}

          _ ->
            await_port(port, consume, idle_timeout, activity)
        end

      {^port, {:exit_status, status}} ->
        {:ok, status}

      ^activity when not is_nil(activity) ->
        await_port(port, consume, idle_timeout, activity)
    after
      idle_timeout ->
        {:error,
         RuntimeError.exception(
           "Codex CLI produced no output and its REPL bridge showed no activity for " <>
             "#{div(idle_timeout, 1000)}s; timed out"
         )}
    end
  end

  defp initial_state(opts, invocation) do
    %{
      tail: "",
      t_first: nil,
      text: nil,
      model: Keyword.get(opts, :model, @default_model),
      cwd: invocation.cwd,
      resume_id: invocation.resume_id,
      session_id: invocation.resume_id,
      stale_session_error: nil,
      ephemeral?: invocation.ephemeral?,
      usage: %ProviderUsage{},
      error: nil,
      turn_failed?: false,
      turn_completed?: false,
      parse_error: nil,
      tools: %{},
      reasoning_streamed: %{},
      effort: invocation.effort,
      service_tier: Keyword.get(opts, :service_tier, "default")
    }
  end

  defp consume_chunk(state, chunk, on_delta, on_tool) do
    lines = String.split(state.tail <> chunk, "\n")
    {complete, [tail]} = Enum.split(lines, -1)

    state =
      Enum.reduce_while(complete, state, fn line, acc ->
        next = consume_line(acc, line, on_delta, on_tool)

        if is_binary(next.stale_session_error) and next.stale_session_error != "" do
          {:halt, next}
        else
          {:cont, next}
        end
      end)

    cond do
      is_binary(state.stale_session_error) and state.stale_session_error != "" ->
        %{state | tail: ""}

      byte_size(tail) > 4 * 1024 * 1024 ->
        %{state | tail: "", parse_error: "Codex CLI stream line exceeded 4 MiB"}

      true ->
        %{state | tail: tail}
    end
  end

  defp consume_tail(nil, _on_delta, _on_tool),
    do: %{
      tail: "",
      t_first: nil,
      text: nil,
      model: @default_model,
      cwd: nil,
      resume_id: nil,
      session_id: nil,
      stale_session_error: nil,
      ephemeral?: false,
      usage: %ProviderUsage{},
      error: nil,
      turn_failed?: false,
      turn_completed?: false,
      parse_error: nil,
      tools: %{},
      reasoning_streamed: %{},
      effort: "medium",
      service_tier: "default"
    }

  defp consume_tail(state, on_delta, on_tool) do
    consume_line(%{state | tail: ""}, state.tail, on_delta, on_tool)
  end

  defp consume_line(state, "", _on_delta, _on_tool), do: state

  defp consume_line(state, line, on_delta, on_tool) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        state

      not String.starts_with?(trimmed, "{") ->
        # Ignore stray non-JSON diagnostic lines rather than failing a healthy turn.
        state

      true ->
        case Jason.decode(trimmed) do
          {:ok, event} when is_map(event) ->
            consume_event(state, event, on_delta, on_tool)

          {:error, reason} ->
            %{
              state
              | parse_error: "invalid Codex CLI stream JSON: #{Exception.message(reason)}"
            }

          _ ->
            %{state | parse_error: "invalid Codex CLI stream JSON: expected object"}
        end
    end
  end

  defp consume_event(
         %{resume_id: resume_id} = state,
         %{"type" => "thread.started", "thread_id" => thread_id},
         _on_delta,
         _on_tool
       )
       when is_binary(resume_id) and is_binary(thread_id) and thread_id != "" and
              thread_id != resume_id do
    # Older Codex CLI builds silently open a brand-new thread when a resumed
    # rollout is missing. Because the input was already sliced to only the new
    # turn, accepting the replacement thread would drop all prior history.
    # Fail with a stale-session error so Conversation retries from the full
    # canonical transcript.
    %{
      state
      | session_id: thread_id,
        stale_session_error:
          "Codex thread #{resume_id} not found (CLI started replacement thread #{thread_id})"
    }
  end

  defp consume_event(
         state,
         %{"type" => "thread.started", "thread_id" => thread_id},
         _on_delta,
         _on_tool
       )
       when is_binary(thread_id) and thread_id != "" do
    %{state | session_id: thread_id}
  end

  defp consume_event(state, %{"type" => "item.started", "item" => item}, _on_delta, on_tool)
       when is_map(item) do
    handle_item_started(state, item, on_tool)
  end

  defp consume_event(state, %{"type" => "item.updated", "item" => item}, _on_delta, on_tool)
       when is_map(item) do
    handle_item_updated(state, item, on_tool)
  end

  defp consume_event(state, %{"type" => "item.completed", "item" => item}, on_delta, on_tool)
       when is_map(item) do
    handle_item_completed(state, item, on_delta, on_tool)
  end

  defp consume_event(state, %{"type" => "turn.completed"} = event, _on_delta, on_tool) do
    usage = ProviderUsage.from_codex(event["usage"])

    state = %{
      state
      | usage: usage,
        turn_completed?: true,
        # Transient reconnect errors emitted earlier in the stream do not fail a
        # turn that subsequently completed cleanly.
        error: nil
    }

    if ProviderUsage.present?(usage) do
      on_tool.(%{event: "metadata.updated", metadata: usage_metadata(state)})
    end

    state
  end

  defp consume_event(state, %{"type" => "turn.failed"} = event, _on_delta, _on_tool) do
    message =
      get_in(event, ["error", "message"]) ||
        (is_binary(event["error"]) && event["error"]) ||
        event["message"] ||
        "Codex turn failed"

    %{state | turn_failed?: true, error: message}
  end

  defp consume_event(state, %{"type" => "error"} = event, _on_delta, _on_tool) do
    message =
      event["message"] ||
        get_in(event, ["error", "message"]) ||
        "Codex CLI error"

    %{state | error: message}
  end

  defp consume_event(state, _event, _on_delta, _on_tool), do: state

  defp handle_item_started(state, %{"type" => "reasoning"}, on_tool) do
    on_tool.(%{event: "reasoning.part"})
    Timing.stamp_first(state)
  end

  defp handle_item_started(state, %{"type" => "mcp_tool_call"} = item, on_tool) do
    start_mcp_tool(state, item, on_tool)
  end

  defp handle_item_started(state, _item, _on_tool), do: state

  defp handle_item_updated(state, %{"type" => "reasoning", "text" => text} = item, on_tool)
       when is_binary(text) and text != "" do
    id = item["id"] || "reasoning"
    previous = Map.get(state.reasoning_streamed, id, "")

    delta =
      if String.starts_with?(text, previous),
        do: String.slice(text, String.length(previous)..-1//1),
        else: text

    if delta != "" do
      on_tool.(%{event: "reasoning.delta", text: delta})
    end

    state
    |> put_in([:reasoning_streamed, id], text)
    |> Timing.stamp_first()
  end

  defp handle_item_updated(state, _item, _on_tool), do: state

  defp handle_item_completed(
         state,
         %{"type" => "agent_message", "text" => text},
         on_delta,
         _on_tool
       )
       when is_binary(text) and text != "" do
    chunk =
      if is_binary(state.text) and state.text != "" do
        "\n\n" <> text
      else
        text
      end

    on_delta.(chunk)

    %{state | text: (state.text || "") <> chunk}
    |> Timing.stamp_first()
  end

  defp handle_item_completed(
         state,
         %{"type" => "reasoning", "text" => text} = item,
         _on_delta,
         on_tool
       )
       when is_binary(text) and text != "" do
    id = item["id"] || "reasoning"
    previous = Map.get(state.reasoning_streamed, id, "")

    delta =
      if previous == "" do
        on_tool.(%{event: "reasoning.part"})
        text
      else
        if String.starts_with?(text, previous),
          do: String.slice(text, String.length(previous)..-1//1),
          else: ""
      end

    if delta != "" do
      on_tool.(%{event: "reasoning.delta", text: delta})
    end

    state
    |> put_in([:reasoning_streamed, id], text)
    |> Timing.stamp_first()
  end

  defp handle_item_completed(state, %{"type" => "mcp_tool_call"} = item, _on_delta, on_tool) do
    complete_mcp_tool(state, item, on_tool)
  end

  # Codex emits non-fatal diagnostic notices (hook trust, unstable features,
  # disabled code mode) as `item.completed` with `type: "error"`. Ignore them.
  defp handle_item_completed(state, _item, _on_delta, _on_tool), do: state

  defp start_mcp_tool(state, item, on_tool) do
    id = mcp_tool_call_id(item)

    if Map.has_key?(state.tools, id) do
      state
    else
      tool_name = normalize_mcp_tool_name(item)
      {code, description} = extract_mcp_args(tool_name, item["arguments"])

      on_tool.(%{
        event: "tool.started",
        tool: tool_name,
        call_id: id,
        code: code,
        description: description
      })

      put_in(state, [:tools, id], %{tool: tool_name, code: code, description: description})
    end
  end

  defp complete_mcp_tool(state, item, on_tool) do
    id = mcp_tool_call_id(item)

    state =
      if Map.has_key?(state.tools, id),
        do: state,
        else: start_mcp_tool(state, item, on_tool)

    tool =
      Map.get(state.tools, id) ||
        (
          tool_name = normalize_mcp_tool_name(item)
          {code, description} = extract_mcp_args(tool_name, item["arguments"])
          %{tool: tool_name, code: code, description: description}
        )

    output = extract_mcp_output(item)

    failed? =
      item["status"] in ["failed", "error"] or
        not is_nil(item["error"]) or
        get_in(item, ["result", "isError"]) == true or
        get_in(item, ["result", "is_error"]) == true

    status = if failed?, do: "failure", else: "success"

    {stats, attachments} =
      if tool.tool == "elixir_repl" do
        {take_repl_stats(state[:repl]), take_repl_attachments(state[:repl])}
      else
        {%{files_changed: 0, lines_changed: 0, diff: []}, []}
      end

    on_tool.(%{
      event: "tool.completed",
      tool: tool.tool,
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

    update_in(state.tools, &Map.delete(&1, id))
  end

  defp mcp_tool_call_id(%{"id" => id}) when is_binary(id) and id != "", do: id

  defp mcp_tool_call_id(item) do
    tool = normalize_mcp_tool_name(item)
    "codex-tool-#{tool}-#{:erlang.phash2(item["arguments"])}"
  end

  defp normalize_mcp_tool_name(%{"server" => "brood", "tool" => "elixir_repl"}), do: "elixir_repl"

  defp normalize_mcp_tool_name(%{"tool" => tool}) when is_binary(tool) and tool != "", do: tool
  defp normalize_mcp_tool_name(_), do: "elixir_repl"

  defp extract_mcp_args("elixir_repl", args) when is_map(args) do
    code = args["code"] || ""
    description = ToolDescription.normalize(args["description"], code)
    {code, description}
  end

  defp extract_mcp_args(tool_name, args) when is_map(args) do
    encoded =
      case Jason.encode(args) do
        {:ok, json} -> json
        _ -> inspect(args)
      end

    {encoded, ToolDescription.normalize(args["description"], tool_name)}
  end

  defp extract_mcp_args(tool_name, args) when is_binary(args) do
    {args, ToolDescription.normalize(nil, tool_name)}
  end

  defp extract_mcp_args(tool_name, _args), do: {"", tool_name}

  defp extract_mcp_output(%{"error" => %{"message" => message}}) when is_binary(message),
    do: message

  defp extract_mcp_output(%{"error" => error}) when is_binary(error) and error != "",
    do: error

  defp extract_mcp_output(%{"result" => %{"content" => content}}), do: result_content(content)
  defp extract_mcp_output(%{"result" => result}) when is_binary(result), do: result

  defp extract_mcp_output(%{"result" => result}) when is_map(result) do
    case Jason.encode(result) do
      {:ok, json} -> json
      _ -> inspect(result)
    end
  end

  defp extract_mcp_output(_item), do: ""

  defp result_content(content) when is_binary(content), do: content

  defp result_content(content) when is_list(content) do
    Enum.map_join(content, "", fn
      %{"text" => text} when is_binary(text) -> text
      other -> inspect(other)
    end)
  end

  defp result_content(content), do: inspect(content)

  defp take_repl_stats(repl) when is_pid(repl) do
    case AgentRepl.agent_id(repl) do
      id when is_binary(id) ->
        WorktreeLock.take_stats(id) || %{files_changed: 0, lines_changed: 0, diff: []}

      _ ->
        %{files_changed: 0, lines_changed: 0, diff: []}
    end
  catch
    :exit, _ -> %{files_changed: 0, lines_changed: 0, diff: []}
  end

  defp take_repl_stats(_repl), do: %{files_changed: 0, lines_changed: 0, diff: []}

  defp take_repl_attachments(repl) when is_pid(repl) do
    AgentRepl.take_attachments(repl)
  catch
    :exit, _ -> []
  end

  defp take_repl_attachments(_repl), do: []

  defp usage_metadata(state) do
    model = state.model

    %{
      model: model,
      context_limit: Router.context_limit("codex", model),
      output_tokens: state.usage.output_tokens,
      effort: state.effort,
      service_tier: state.service_tier
    }
  end

  defp emit_turn(usage, model, timings) do
    :telemetry.execute(
      [:brood, :provider, :turn],
      ProviderUsage.to_telemetry(usage, timings),
      %{provider: "codex", model: model}
    )
  end

  defp finish(%{stale_session_error: error}) when is_binary(error) and error != "",
    do: {:error, error}

  defp finish(%{parse_error: error}) when is_binary(error) and error != "", do: {:error, error}

  defp finish(%{turn_failed?: true, error: error}) when is_binary(error) and error != "",
    do: {:error, Termination.normalize("Codex", "turn_failed", error, :error)}

  defp finish(%{turn_failed?: true}),
    do: {:error, Termination.normalize("Codex", "turn_failed", nil, :error)}

  defp finish(%{text: text} = state) when is_binary(text) and text != "" do
    {:ok, state}
  end

  defp finish(%{error: error}) when is_binary(error) and error != "",
    do: {:error, Termination.normalize("Codex", "error", error, :error)}

  defp finish(_state),
    do: {:error, Termination.normalize("Codex", nil, nil, :empty)}

  defp command_error(status, stderr, streamed_error) do
    detail =
      cond do
        is_binary(streamed_error) and streamed_error != "" ->
          streamed_error

        File.exists?(stderr) ->
          stderr
          |> File.read!()
          |> clean_stderr()
          |> String.slice(0, 4_000)

        true ->
          ""
      end

    "Codex CLI exited with status #{status}" <> if(detail == "", do: "", else: ": " <> detail)
  end

  defp clean_stderr(raw) do
    lines =
      raw
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    non_alias =
      Enum.reject(
        lines,
        &String.starts_with?(
          &1,
          "WARNING: proceeding, even though we could not create PATH aliases"
        )
      )

    case non_alias do
      [] -> Enum.join(lines, "\n")
      kept -> Enum.join(kept, "\n")
    end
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

    "[assistant tool #{tool_name} (#{id})]\ncode:\n#{content_text(code)}\n\n[tool result: #{status}]\n#{content_text(output)}"
  end

  defp render_message(%{"role" => role, "content" => content}),
    do: "[#{role}]\n#{content_text(content)}"

  defp render_message(%{type: "message", role: role, content: content} = message),
    do: "[#{role}]\n#{content_text(content)}" <> attachment_lines(message)

  defp render_message(%{type: "function_call", call_id: id, name: name, arguments: arguments}),
    do: "[assistant tool #{name} (#{id})]\n#{content_text(arguments)}"

  defp render_message(%{
         "type" => "function_call",
         "call_id" => id,
         "name" => name,
         "arguments" => arguments
       }),
       do: "[assistant tool #{name} (#{id})]\n#{content_text(arguments)}"

  defp render_message(%{type: "function_call", name: name, arguments: arguments}),
    do: "[assistant tool #{name}]\n#{content_text(arguments)}"

  defp render_message(%{type: "function_call_output", call_id: id, output: output}),
    do: "[tool result (#{id})]\n#{content_text(output)}"

  defp render_message(%{"type" => "function_call_output", "call_id" => id, "output" => output}),
    do: "[tool result (#{id})]\n#{content_text(output)}"

  defp render_message(%{type: "function_call_output", output: output}),
    do: "[tool result]\n#{content_text(output)}"

  defp render_message(other), do: "[context]\n#{inspect(other)}"

  defp attachment_lines(message) do
    case Attachments.from_message(message) |> Attachments.normalize() do
      [] ->
        ""

      attachments ->
        "\n" <>
          Enum.map_join(attachments, "\n", fn
            %{path: path} when is_binary(path) -> "[attached image: #{path}]"
            _ -> "[attached image]"
          end)
    end
  end

  defp content_text(content) when is_binary(content), do: content

  defp content_text(content) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{type: "input_image"} -> "[attached image]"
      %{"type" => "input_image"} -> "[attached image]"
      %{text: text} when is_binary(text) -> text
      %{"text" => text} when is_binary(text) -> text
      %{output: out} when is_binary(out) -> out
      %{"output" => out} when is_binary(out) -> out
      other -> inspect(other)
    end)
  end

  defp content_text(content), do: inspect(content)

  defp executable(opts) do
    case Keyword.get(opts, :codex_executable) do
      path when is_binary(path) and path != "" ->
        path

      _ ->
        case System.get_env("CODEX_EXECUTABLE") do
          path when is_binary(path) and path != "" -> path
          _ -> System.find_executable("codex")
        end
    end
  end

  defp brood_executable(opts) do
    Keyword.get(opts, :brood_executable) || System.get_env("BROOD_CLIENT_EXECUTABLE") ||
      System.find_executable("brood")
  end

  defp temp_root do
    Path.join(
      Paths.state_dir(),
      "tmp/codex-#{System.unique_integer([:positive, :monotonic])}"
    )
  end

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
