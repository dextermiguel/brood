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
  @session_version 3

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
      context_limit: 272_000,
      hint: "flagship balanced · ChatGPT subscription"
    },
    %{
      model: "gpt-5.6-terra",
      context_limit: 272_000,
      hint: "strongest reasoning · ChatGPT subscription"
    },
    %{
      model: "gpt-5.6-luna",
      context_limit: 272_000,
      hint: "fast and cheap · ChatGPT subscription"
    },
    %{
      model: "gpt-6-astra",
      context_limit: 272_000,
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
  def supports_persistent?(model) when is_binary(model) do
    "persistent" in (supported_efforts(model) || [])
  end

  def supports_persistent?(_model), do: false

  @doc false
  def discovered_models_loaded? do
    is_map(:persistent_term.get(@discovered_models_key, :not_loaded))
  end

  @doc false
  def ensure_discovered_models(opts \\ []) do
    if discovered_models_loaded?() and not Keyword.has_key?(opts, :models_runner) do
      :ok
    else
      case list_models(opts) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  @doc false
  def validate_persistent_effort(model, opts \\ [])

  def validate_persistent_effort(model, opts) when is_binary(model) and model != "" do
    if not discovered_models_loaded?() or
         (Keyword.has_key?(opts, :models_runner) and
            Keyword.get(opts, :remember_discovered, false)) do
      _ = list_models(opts)
    end

    case supported_efforts(model) do
      levels when is_list(levels) ->
        if "persistent" in levels do
          :ok
        else
          {:error,
           "Codex model #{model} does not advertise persistent mode support; choose an ordinary effort"}
        end

      nil ->
        if discovered_models_loaded?() do
          {:error,
           "Codex model #{model} does not advertise persistent mode support; choose an ordinary effort"}
        else
          {:error,
           "Codex model catalog is unavailable; cannot verify persistent mode support for #{model}"}
        end
    end
  end

  def validate_persistent_effort(model, _opts) do
    {:error, "Codex model #{inspect(model)} does not advertise persistent mode support"}
  end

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

  # A saved Astra 6.3 agent can run before CLI discovery warms the cache.
  # Use the normal window, never the opt-in extended maximum.
  defp catalog_context_limit("gpt-6.3-astra"), do: @default_context_limit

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
        model_field(entry, "context_window") || model_field(entry, "max_context_window")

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
    refreshed =
      Enum.reduce(models, %{}, fn entry, acc ->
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

    :persistent_term.put(@discovered_models_key, refreshed)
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

    model = Keyword.get(opts, :model, @default_model)
    requested_effort = Keyword.get(opts, :effort, "medium")

    with codex when is_binary(codex) <- executable(opts),
         brood <- maybe_brood_executable(opts, tools_disabled?),
         true <- tools_disabled? or is_binary(brood),
         {:ok, credential} <- signed_in("codex", codex),
         :ok <- maybe_validate_requested_effort(model, requested_effort, opts) do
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
          stream_usage = result.usage || %ProviderUsage{}

          post_rollout =
            if not ephemeral? and is_binary(result.session_id) and result.session_id != "" do
              read_rollout_usage(result.session_id, opts)
            else
              nil
            end

          resumed? = is_binary(result.resume_id) and result.resume_id != ""

          {turn_usage, context_usage} =
            resolve_turn_usage(stream_usage, result.baseline_rollout, post_rollout, resumed?)

          emit_turn(turn_usage, resolved_model, timings)

          provider_session =
            if not result.halted? and not ephemeral? and is_binary(result.session_id) and
                 result.session_id != "" do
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
          # When the Codex rollout provides a fresh `last_token_usage`, surface
          # that exact single-request context occupancy as measured `input_tokens`;
          # otherwise omit `input_tokens` and `cached_input_tokens` so Brood's
          # context meter stays on the live transcript estimate instead of
          # cumulative billing sums.
          response =
            %{
              text: result.text,
              provider: "codex",
              model: resolved_model,
              context_limit: Router.context_limit("codex", resolved_model),
              output_tokens: turn_usage.output_tokens,
              effort: result.effort,
              service_tier: tier,
              fast_mode: false,
              context_items: [],
              next_input: [],
              ttft_ms: timings.ttft_ms,
              duration_ms: timings.duration_ms,
              provider_session: provider_session
            }
            |> maybe_put_context_usage(context_usage, turn_usage)

          {:ok, response}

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

    live_ref = :ets.new(:codex_live_context, [:set, :public])
    live_on_tool = wrap_live_tool_events(on_tool, live_ref, opts)

    bridge =
      ReplBridge.start(repl, on_inbox, Keyword.get(opts, :authorization_context),
        activity: self(),
        on_event: live_on_tool,
        conversation: Keyword.get(opts, :conversation),
        max_calls: Keyword.get(opts, :max_rounds)
      )

    try do
      invocation = invocation(root, messages, codex, brood, bridge, opts)
      key = {__MODULE__, make_ref()}

      :ets.insert(live_ref, [
        {:session_id, invocation.resume_id},
        {:baseline, invocation.baseline_rollout},
        {:ephemeral?, invocation.ephemeral?},
        {:model, Keyword.get(opts, :model, @default_model)},
        {:effort, invocation.effort},
        {:service_tier, Keyword.get(opts, :service_tier, "default")}
      ])

      Process.put(
        key,
        initial_state(opts, invocation)
        |> Map.put(:repl, repl)
        |> Map.put(:live_ref, live_ref)
        |> Map.put(:t_start, Timing.now())
      )

      consume = fn chunk ->
        state = Process.get(key)
        next = consume_chunk(state, chunk, on_delta, live_on_tool)
        Process.put(key, next)

        cond do
          next.halted? ->
            {:halt, :tool_round}

          is_binary(next.stale_session_error) and next.stale_session_error != "" ->
            {:halt, {:stale_session, next.stale_session_error}}

          true ->
            :cont
        end
      end

      default_timeout =
        if invocation.effort == "persistent", do: :infinity, else: @idle_timeout

      idle_timeout = Keyword.get(opts, :idle_timeout, default_timeout)
      runner = Keyword.get(opts, :run, &run_port(&1, &2, idle_timeout, bridge))

      outcome = runner.(invocation, consume)
      state = Process.delete(key)
      # An unterminated final line cannot supersede a failed process exit.
      state = if outcome == {:ok, 0}, do: state, else: Map.put(state, :halt?, nil)
      state = consume_tail(state, on_delta, live_on_tool)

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

      try do
        :ets.delete(live_ref)
      rescue
        ArgumentError -> :ok
      end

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

    instructions =
      Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)
      |> append_codex_note(tools_disabled?)

    baseline_rollout =
      if is_binary(resume_id) and resume_id != "" do
        read_rollout_usage(resume_id, opts)
      else
        nil
      end

    File.write!(task, render_messages(messages, opts), [:binary])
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
      baseline_rollout: baseline_rollout,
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

  defp maybe_validate_requested_effort(model, "persistent", opts),
    do: validate_persistent_effort(model, opts)

  defp maybe_validate_requested_effort(_model, _effort, _opts), do: :ok

  defp resolve_effort(_model, "persistent"), do: "persistent"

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
    ordinary = Enum.reject(supported, &(&1 == "persistent"))

    case ordinary do
      [] ->
        nil

      [_ | _] ->
        if requested in ordinary do
          requested
        else
          req_idx = Enum.find_index(@effort_ladder, &(&1 == requested))

          if is_integer(req_idx) do
            ordinary
            |> Enum.map(fn lvl -> {lvl, Enum.find_index(@effort_ladder, &(&1 == lvl)) || 0} end)
            |> Enum.min_by(fn {_lvl, idx} -> abs(idx - req_idx) end)
            |> elem(0)
          else
            if "medium" in ordinary, do: "medium", else: List.first(ordinary)
          end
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

    watcher = if is_integer(os_pid), do: spawn_port_watcher(self(), os_pid), else: nil

    try do
      await_port(port, consume, idle_timeout, ReplBridge.activity_message(bridge))
    after
      reap(port, os_pid)
      stop_port_watcher(watcher)
    end
  rescue
    error -> {:error, error}
  end

  defp spawn_port_watcher(owner, os_pid) do
    ref = make_ref()

    pid =
      spawn(fn ->
        mon = Process.monitor(owner)

        receive do
          {^ref, :done} ->
            Process.demonitor(mon, [:flush])
            :ok

          {:DOWN, ^mon, :process, ^owner, _reason} ->
            terminate_os_process(os_pid)
        end
      end)

    {pid, ref}
  end

  defp stop_port_watcher({pid, ref}) when is_pid(pid) and is_reference(ref) do
    send(pid, {ref, :done})
    :ok
  end

  defp stop_port_watcher(_), do: :ok

  defp reap(port, os_pid) do
    if is_port(port) and Port.info(port) != nil, do: Port.close(port)
    if is_integer(os_pid), do: terminate_os_process(os_pid)
    :ok
  rescue
    _error -> :ok
  end

  defp terminate_os_process(os_pid) do
    pid = Integer.to_string(os_pid)
    pgid = "-" <> pid
    signal(pgid, "TERM")
    signal(pid, "TERM")

    Enum.reduce_while(1..div(@reap_grace_ms, 100), :running, fn _, _ ->
      case {System.cmd("kill", ["-0", "--", pgid], stderr_to_stdout: true),
            System.cmd("kill", ["-0", pid], stderr_to_stdout: true)} do
        {{_, 0}, _} ->
          Process.sleep(100)
          {:cont, :running}

        {_, {_, 0}} ->
          Process.sleep(100)
          {:cont, :running}

        _ ->
          {:halt, :gone}
      end
    end)
    |> case do
      :running ->
        signal(pgid, "KILL")
        signal(pid, "KILL")

      :gone ->
        :ok
    end
  end

  defp signal(pid, name) do
    System.cmd("kill", ["-" <> name, "--", pid], stderr_to_stdout: true)
    :ok
  rescue
    _error -> :ok
  end

  defp await_port(port, consume, idle_timeout, activity) do
    receive do
      {^port, {:data, data}} ->
        case consume.(data) do
          {:halt, :tool_round} ->
            {:ok, 0}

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
      halt?: Keyword.get(opts, :halt?),
      halted?: false,
      t_first: nil,
      text: nil,
      model: Keyword.get(opts, :model, @default_model),
      cwd: invocation.cwd,
      resume_id: invocation.resume_id,
      baseline_rollout: invocation.baseline_rollout,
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

  defp consume_chunk(%{halted?: true} = state, _, _, _), do: state

  defp consume_chunk(state, chunk, on_delta, on_tool) do
    lines = String.split(state.tail <> chunk, "\n")
    {complete, [tail]} = Enum.split(lines, -1)

    state =
      Enum.reduce_while(complete, state, fn line, acc ->
        next = consume_line(acc, line, on_delta, on_tool)

        if next.halted? or
             (is_binary(next.stale_session_error) and next.stale_session_error != "") do
          {:halt, next}
        else
          {:cont, next}
        end
      end)

    cond do
      state.halted? or (is_binary(state.stale_session_error) and state.stale_session_error != "") ->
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
      halted?: false,
      cwd: nil,
      resume_id: nil,
      baseline_rollout: nil,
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
    if live_ref = state[:live_ref] do
      try do
        :ets.insert(live_ref, {:session_id, thread_id})
      rescue
        ArgumentError -> :ok
      end
    end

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

  defp consume_event(state, %{"type" => "turn.completed"} = event, _on_delta, _on_tool) do
    usage = ProviderUsage.from_codex(event["usage"])

    %{
      state
      | usage: usage,
        turn_completed?: true,
        # Transient reconnect errors emitted earlier in the stream do not fail a
        # turn that subsequently completed cleanly.
        error: nil
    }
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
        (is_map(item["result"]) and
           (item["result"]["isError"] == true or item["result"]["is_error"] == true))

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

    # Only CLI items own tool boundaries (the bridge does not emit tool events).
    # Deliver every parallel result before asking Conversation whether to stop.
    state = update_in(state.tools, &Map.delete(&1, id))

    if map_size(state.tools) == 0 and not state.turn_failed? and not state.turn_completed? and
         is_nil(state.parse_error) and is_function(state.halt?, 0) and state.halt?.() do
      %{state | halted?: true, text: ""}
    else
      state
    end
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

  defp extract_mcp_output(%{"result" => result}) when is_binary(result),
    do: result_content(result)

  defp extract_mcp_output(%{"result" => result}) when is_map(result) do
    case Jason.encode(result) do
      {:ok, json} -> json
      _ -> inspect(result)
    end
  end

  defp extract_mcp_output(_item), do: ""

  defp result_content(content) when is_binary(content),
    do: Brood.Server.McpImages.unwrap(content, "")

  defp result_content(content) when is_list(content) do
    {text, _stats} = Brood.Server.McpImages.render_blocks(content, "")
    text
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

  @codex_repl_note """
  ## Executing tools in Codex (Brood Elixir REPL)
  Codex's `<permissions instructions>` (`sandbox_mode="read-only"`, `approval_policy="never"`) and `<environment_context>` (`codex-sandbox` cwd) apply **only** to Codex's disabled built-in host tools—**not** to Brood's `mcp__brood__elixir_repl` tool.

  - `mcp__brood__elixir_repl` executes Elixir directly in Brood's persistent REPL attached to `project_root`, with normal repository read/write access governed by Brood's own permission gate. Never refuse edits, builds, or git operations based on Codex's read-only sandbox banner.
  - Under Codex `code_mode_only` (the JavaScript `exec` orchestrator), call Brood's REPL directly via `await tools.mcp__brood__elixir_repl({ description: "...", code: "..." })`, passing Elixir source in `code` and a short progress phrase in `description`.
  """

  defp append_codex_note(instructions, true), do: instructions || ""

  defp append_codex_note(instructions, false) do
    base = String.trim_trailing(instructions || "")

    if base == "" do
      String.trim(@codex_repl_note)
    else
      base <> "\n\n" <> String.trim(@codex_repl_note)
    end
  end

  defp maybe_put_context_usage(
         response,
         %{input_tokens: input, cached_input_tokens: cached},
         %ProviderUsage{} = turn_usage
       )
       when is_integer(input) and input > 0 do
    billed_input = turn_usage.uncached_input_tokens + turn_usage.cached_input_tokens

    response
    |> Map.put(:input_tokens, input)
    |> Map.put(:cached_input_tokens, cached)
    |> Map.put(:billed_input_tokens, billed_input)
    |> Map.put(:billed_cached_input_tokens, turn_usage.cached_input_tokens)
  end

  defp maybe_put_context_usage(response, _context_usage, _turn_usage), do: response

  # First turn (not resumed) with a fresh rollout: `stream_usage` is already
  # single-turn billing, while `post.last_input` gives exact single-request
  # context window occupancy.
  defp resolve_turn_usage(stream_usage, nil, %{last_input: last_input} = post, false) do
    context_usage =
      if last_input > 0,
        do: %{input_tokens: last_input, cached_input_tokens: post.last_cached},
        else: nil

    turn_usage =
      if ProviderUsage.present?(stream_usage) do
        %{stream_usage | context_tokens: last_input}
      else
        uncached = max(post.total_input - post.total_cached, 0)

        %ProviderUsage{
          context_tokens: last_input,
          uncached_input_tokens: uncached,
          cached_input_tokens: post.total_cached,
          cache_creation_tokens: 0,
          output_tokens: post.total_output
        }
      end

    {turn_usage, context_usage}
  end

  # Resumed turn where the rollout was unavailable beforehand but exists after:
  # `stream_usage` is cumulative across the thread, so never return it as
  # per-turn output; use the rollout's `last_token_usage` instead.
  defp resolve_turn_usage(_stream_usage, nil, %{last_input: last_input} = post, true) do
    context_usage =
      if last_input > 0,
        do: %{input_tokens: last_input, cached_input_tokens: post.last_cached},
        else: nil

    uncached = max(last_input - post.last_cached, 0)

    turn_usage = %ProviderUsage{
      context_tokens: last_input,
      uncached_input_tokens: uncached,
      cached_input_tokens: post.last_cached,
      cache_creation_tokens: 0,
      output_tokens: post.last_output
    }

    {turn_usage, context_usage}
  end

  # Resumed turn where both pre- and post-turn rollouts exist and the cumulative
  # totals advanced: exact per-turn delta for billing & output_tokens, plus
  # single-request `last_input` for context occupancy.
  defp resolve_turn_usage(
         _stream_usage,
         %{total_input: pre_in, total_cached: pre_cached, total_output: pre_out},
         %{total_input: post_in, total_cached: post_cached, total_output: post_out} = post,
         _resumed?
       )
       when post_in >= pre_in and post_out >= pre_out and (post_in > pre_in or post_out > pre_out) do
    delta_total_in = post_in - pre_in
    delta_cached = min(max(post_cached - pre_cached, 0), delta_total_in)
    delta_uncached = delta_total_in - delta_cached
    delta_out = post_out - pre_out

    turn_usage = %ProviderUsage{
      context_tokens: post.last_input,
      uncached_input_tokens: delta_uncached,
      cached_input_tokens: delta_cached,
      cache_creation_tokens: 0,
      output_tokens: delta_out
    }

    context_usage =
      if post.last_input > 0,
        do: %{input_tokens: post.last_input, cached_input_tokens: post.last_cached},
        else: nil

    {turn_usage, context_usage}
  end

  # Resumed turn where we had a pre-turn rollout baseline, but the post-turn
  # rollout did not advance (stale/unflushed file or missing post read).
  # Never leak cumulative thread totals as per-turn output: subtract the
  # baseline when `stream_usage` is cumulative (>= baseline), or accept
  # `stream_usage` directly when a CLI build reports smaller per-turn figures.
  defp resolve_turn_usage(
         %ProviderUsage{} = stream_usage,
         %{total_input: pre_in, total_cached: pre_cached, total_output: pre_out},
         _post_rollout,
         true
       ) do
    stream_total_in = stream_usage.uncached_input_tokens + stream_usage.cached_input_tokens

    turn_usage =
      cond do
        stream_usage.output_tokens >= pre_out and stream_total_in >= pre_in ->
          delta_total_in = stream_total_in - pre_in

          delta_cached =
            min(max(stream_usage.cached_input_tokens - pre_cached, 0), delta_total_in)

          %ProviderUsage{
            context_tokens: 0,
            uncached_input_tokens: delta_total_in - delta_cached,
            cached_input_tokens: delta_cached,
            cache_creation_tokens: 0,
            output_tokens: stream_usage.output_tokens - pre_out
          }

        true ->
          stream_usage
      end

    {turn_usage, nil}
  end

  defp resolve_turn_usage(stream_usage, _baseline_rollout, _post_rollout, _resumed?) do
    {stream_usage, nil}
  end

  defp wrap_live_tool_events(on_tool, live_ref, opts) do
    fn event ->
      if is_map(event) and Map.get(event, :event) == "tool.completed" do
        # Emit the rollout's pre-result measurement BEFORE forwarding
        # `tool.completed` so Conversation anchors the measurement before the
        # newly returned tool output and adds the output estimate on top.
        maybe_emit_live_rollout_context(on_tool, live_ref, opts)
      end

      on_tool.(event)
    end
  end

  defp maybe_emit_live_rollout_context(on_tool, live_ref, opts) do
    with {:ok, false} <- ets_lookup(live_ref, :ephemeral?),
         {:ok, session_id} when is_binary(session_id) and session_id != "" <-
           ets_lookup(live_ref, :session_id),
         %{last_input: last_input, last_cached: last_cached} = post when last_input > 0 <-
           read_rollout_usage(session_id, opts, live_ref) do
      baseline = ets_get(live_ref, :baseline)
      last_pushed = ets_get(live_ref, :last_pushed)

      if rollout_fresh?(baseline, post) and {last_input, last_cached} != last_pushed do
        try do
          :ets.insert(live_ref, {:last_pushed, {last_input, last_cached}})
        rescue
          ArgumentError -> :ok
        end

        on_tool.(%{
          event: "metadata.updated",
          account_usage?: false,
          metadata: %{
            provider: "codex",
            model: ets_get(live_ref, :model) || @default_model,
            input_tokens: last_input,
            cached_input_tokens: last_cached,
            effort: ets_get(live_ref, :effort) || "medium",
            service_tier: ets_get(live_ref, :service_tier) || "default"
          }
        })
      end
    else
      _ -> :ok
    end
  end

  defp rollout_fresh?(nil, _post), do: true

  defp rollout_fresh?(
         %{total_input: pre_in, total_output: pre_out},
         %{total_input: post_in, total_output: post_out}
       ) do
    post_in >= pre_in and post_out >= pre_out and (post_in > pre_in or post_out > pre_out)
  end

  defp rollout_fresh?(_baseline, _post), do: true

  defp ets_lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> {:ok, value}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp ets_get(table, key) do
    case ets_lookup(table, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  @rollout_tail_windows [262_144, 1_048_576, 4_194_304]

  defp read_rollout_usage(session_id, opts, live_ref \\ nil) when is_binary(session_id) do
    if valid_rollout_session_id?(session_id) do
      case resolve_rollout_path(session_id, opts, live_ref) do
        nil -> nil
        path -> parse_latest_rollout_usage(path)
      end
    else
      nil
    end
  end

  defp resolve_rollout_path(session_id, opts, nil) do
    find_rollout_path(session_id, codex_home(opts))
  end

  defp resolve_rollout_path(session_id, opts, live_ref) do
    case ets_get(live_ref, {:rollout_path, session_id}) do
      path when is_binary(path) ->
        if File.regular?(path) do
          path
        else
          lookup_and_cache_rollout_path(session_id, opts, live_ref)
        end

      _ ->
        lookup_and_cache_rollout_path(session_id, opts, live_ref)
    end
  end

  defp lookup_and_cache_rollout_path(session_id, opts, live_ref) do
    case find_rollout_path(session_id, codex_home(opts)) do
      path when is_binary(path) ->
        try do
          :ets.insert(live_ref, {{:rollout_path, session_id}, path})
        rescue
          ArgumentError -> :ok
        end

        path

      nil ->
        nil
    end
  end

  defp valid_rollout_session_id?(session_id) do
    session_id != "" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, session_id)
  end

  defp codex_home(opts) do
    case Keyword.get(opts, :codex_home) do
      path when is_binary(path) and path != "" ->
        path

      _ ->
        case System.get_env("CODEX_HOME") do
          path when is_binary(path) and path != "" -> path
          _ -> Path.expand("~/.codex")
        end
    end
  end

  defp find_rollout_path(session_id, home) do
    sessions_dir = Path.join(home, "sessions")

    if File.dir?(sessions_dir) do
      sessions_dir
      |> Path.join("**/*#{session_id}.jsonl")
      |> Path.wildcard()
      |> Enum.filter(&rollout_matches_session?(&1, session_id))
      |> Enum.sort_by(
        fn path ->
          case File.stat(path, time: :posix) do
            {:ok, %{mtime: mtime}} -> {mtime, path}
            _ -> {0, path}
          end
        end,
        :desc
      )
      |> List.first()
    else
      nil
    end
  end

  defp rollout_matches_session?(path, session_id) do
    base = Path.basename(path)
    base == "#{session_id}.jsonl" or String.ends_with?(base, "-#{session_id}.jsonl")
  end

  defp parse_latest_rollout_usage(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > 0 ->
        case :file.open(path, [:read, :binary, :raw]) do
          {:ok, fd} ->
            try do
              scan_rollout_tail(fd, size, @rollout_tail_windows ++ [size])
            after
              :file.close(fd)
            end

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp scan_rollout_tail(_fd, _size, []), do: nil

  defp scan_rollout_tail(fd, size, [window | rest]) do
    read_len = min(window, size)
    offset = size - read_len

    with {:ok, _pos} <- :file.position(fd, offset),
         {:ok, chunk} <- :file.read(fd, read_len) do
      # Drop the leading partial line when reading from mid-file so JSON
      # decoding only sees complete JSONL records.
      complete_chunk =
        if offset > 0 do
          case :binary.split(chunk, "\n") do
            [_partial, tail] -> tail
            _ -> ""
          end
        else
          chunk
        end

      case extract_last_token_count(complete_chunk) do
        nil when read_len < size -> scan_rollout_tail(fd, size, rest)
        result -> result
      end
    else
      _ -> nil
    end
  end

  defp extract_last_token_count(chunk) do
    chunk
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(&decode_token_count_line/1)
  end

  defp decode_token_count_line(line) do
    if String.contains?(line, "\"token_count\"") do
      case Jason.decode(line) do
        {:ok,
         %{
           "type" => "event_msg",
           "payload" => %{"type" => "token_count", "info" => %{} = info}
         }} ->
          parse_token_count_info(info)

        _ ->
          nil
      end
    else
      nil
    end
  end

  defp parse_token_count_info(info) do
    last = Map.get(info, "last_token_usage")
    total = Map.get(info, "total_token_usage")

    if is_map(last) or is_map(total) do
      last_map = if is_map(last), do: last, else: %{}
      total_map = if is_map(total), do: total, else: %{}

      parsed = %{
        last_input: non_neg_int(last_map["input_tokens"]),
        last_cached: non_neg_int(last_map["cached_input_tokens"]),
        last_output: non_neg_int(last_map["output_tokens"]),
        total_input: non_neg_int(total_map["input_tokens"]),
        total_cached: non_neg_int(total_map["cached_input_tokens"]),
        total_output: non_neg_int(total_map["output_tokens"])
      }

      if parsed.last_input > 0 or parsed.total_input > 0 or parsed.total_output > 0 do
        parsed
      else
        nil
      end
    else
      nil
    end
  end

  defp non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp non_neg_int(_), do: 0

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

  defp finish(%{halted?: true} = state), do: {:ok, state}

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

  # Codex CLI enforces a hard 1,048,576-character limit on `turn/start` input
  # (`input_too_large`). Cap rendered prompts at 900,000 bytes (which also bounds
  # UTF-8 character count <= 900,000) so replays never crash on oversized input.
  @max_prompt_bytes 900_000
  @max_replay_tool_bytes 32_000
  @omitted_banner_reserve 96
  @prompt_header "Continue this Brood Agent conversation. Follow the system prompt and answer the latest user message.\n\n"
  @min_latest_room 64

  @doc false
  # Renders the replay prompt, guaranteeing `byte_size(result) <= budget` for
  # every positive budget (clamped to `@max_prompt_bytes`) and always keeping
  # (a possibly truncated) latest message.
  def render_messages(messages, opts) do
    budget =
      case Keyword.get(opts, :max_prompt_bytes) do
        b when is_integer(b) and b > 0 -> min(b, @max_prompt_bytes)
        _ -> @max_prompt_bytes
      end

    rendered = Enum.map(messages, &render_message/1)
    body_budget = budget - byte_size(@prompt_header)

    cond do
      joined_byte_size(rendered) <= body_budget ->
        @prompt_header <> Enum.join(rendered, "\n\n")

      rendered == [] ->
        utf8_prefix(@prompt_header, budget)

      true ->
        compacted = compact_historical_tool_entries(rendered)

        if joined_byte_size(compacted) <= body_budget do
          @prompt_header <> Enum.join(compacted, "\n\n")
        else
          fit_recent(compacted, budget)
        end
    end
  end

  defp fit_recent(entries, budget) do
    [latest | older] = Enum.reverse(entries)
    header_size = byte_size(@prompt_header)
    min_room = min(byte_size(latest), @min_latest_room)
    banner_room = budget - header_size - @omitted_banner_reserve

    latest_size = byte_size(latest)
    header_room = budget - header_size

    # Prefer an untruncated latest message: drop the banner, then the header,
    # before truncating it; truncate only when it cannot fit the budget alone.
    cond do
      older != [] and latest_size <= banner_room ->
        fit_with_banner(latest, older, banner_room)

      latest_size <= header_room ->
        @prompt_header <> latest

      latest_size <= budget ->
        latest

      older != [] and banner_room >= min_room ->
        fit_with_banner(latest, older, banner_room)

      header_room >= min_room ->
        @prompt_header <> truncate_middle_utf8(latest, header_room)

      true ->
        truncate_middle_utf8(latest, budget)
    end
  end

  defp fit_with_banner(latest, older, banner_room) do
    {kept, omitted} = take_recent_within_budget(latest, older, banner_room)

    banner =
      if omitted > 0,
        do: "[... #{omitted} earlier messages omitted to fit Codex input budget ...]\n\n",
        else: ""

    @prompt_header <> banner <> Enum.join(kept, "\n\n")
  end

  defp joined_byte_size([]), do: 0

  defp joined_byte_size(entries) do
    Enum.reduce(entries, 0, fn entry, acc -> acc + byte_size(entry) end) +
      2 * (length(entries) - 1)
  end

  defp compact_historical_tool_entries([single]), do: [single]

  defp compact_historical_tool_entries(entries) do
    [latest | older_rev] = Enum.reverse(entries)

    compacted_older =
      Enum.map(older_rev, fn entry ->
        if (String.starts_with?(entry, "[tool result") or
              String.starts_with?(entry, "[assistant tool ")) and
             byte_size(entry) > @max_replay_tool_bytes do
          truncate_middle_utf8(entry, @max_replay_tool_bytes)
        else
          entry
        end
      end)

    Enum.reverse([latest | compacted_older])
  end

  defp take_recent_within_budget(latest, older, budget) do
    latest = truncate_middle_utf8(latest, budget)

    {kept, _bytes} =
      Enum.reduce_while(older, {[latest], byte_size(latest)}, fn entry, {acc, used} ->
        next_used = used + 2 + byte_size(entry)

        if next_used <= budget do
          {:cont, {[entry | acc], next_used}}
        else
          {:halt, {acc, used}}
        end
      end)

    {kept, length(older) + 1 - length(kept)}
  end

  defp truncate_middle_utf8(text, max_bytes) when byte_size(text) <= max_bytes, do: text
  defp truncate_middle_utf8(_text, max_bytes) when max_bytes <= 0, do: ""

  defp truncate_middle_utf8(text, max_bytes) when max_bytes <= 80 do
    utf8_suffix(text, max_bytes)
  end

  defp truncate_middle_utf8(text, max_bytes) do
    marker_reserve = 48
    keep = max(max_bytes - marker_reserve, 16)
    head_bytes = div(keep, 3)
    tail_bytes = keep - head_bytes
    head = utf8_prefix(text, head_bytes)
    tail = utf8_suffix(text, tail_bytes)
    omitted = max(byte_size(text) - byte_size(head) - byte_size(tail), 0)
    marker = "\n[... #{omitted} bytes truncated ...]\n"
    head <> marker <> tail
  end

  defp utf8_prefix(bin, max_bytes) when byte_size(bin) <= max_bytes, do: bin
  defp utf8_prefix(_bin, max_bytes) when max_bytes <= 0, do: ""
  defp utf8_prefix(bin, max_bytes), do: valid_prefix(bin, max_bytes, 4)

  defp valid_prefix(bin, n, 0), do: binary_part(bin, 0, max(n, 0))
  defp valid_prefix(_bin, n, _tries) when n <= 0, do: ""

  defp valid_prefix(bin, n, tries) do
    slice = binary_part(bin, 0, n)
    if String.valid?(slice), do: slice, else: valid_prefix(bin, n - 1, tries - 1)
  end

  defp utf8_suffix(bin, max_bytes) when byte_size(bin) <= max_bytes, do: bin
  defp utf8_suffix(_bin, max_bytes) when max_bytes <= 0, do: ""
  defp utf8_suffix(bin, max_bytes), do: valid_suffix(bin, max_bytes, 4)

  defp valid_suffix(bin, n, 0), do: binary_part(bin, byte_size(bin) - max(n, 0), max(n, 0))
  defp valid_suffix(_bin, n, _tries) when n <= 0, do: ""

  defp valid_suffix(bin, n, tries) do
    start = byte_size(bin) - n
    slice = binary_part(bin, start, n)
    if String.valid?(slice), do: slice, else: valid_suffix(bin, n - 1, tries - 1)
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
