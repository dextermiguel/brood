defmodule Brood.Server.Antigravity do
  @moduledoc "Google Antigravity CLI provider backed by Brood Agent's MCP REPL bridge."

  alias Brood.Server.{AgentRepl, Credentials, Prompt, ToolDescription}
  alias Brood.Server.ReplBridge
  alias Brood.Server.Provider.{Capabilities, Event, Failure, Router, Termination, Timing}
  alias Brood.Server.Provider.Usage, as: ProviderUsage

  @default_model "gemini-4-neon"
  @idle_timeout 300_000
  @models_timeout 5_000
  # agy print-mode wall clock (default 5m). Long REPL turns exceed that.
  @print_timeout "24h"
  @mcp_tool "call_mcp_tool"
  @eager_mcp_tool "mcp_brood_elixir_repl"
  # Bump whenever agent.md or eager MCP tool declarations change, because
  # `agy --conversation` freezes the tool list from the conversation's first turn.
  @session_version 3
  @discovered_efforts_key {__MODULE__, :discovered_efforts}
  @effort_ladder ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
  @effort_suffix_regex ~r/^(?<base>.+)-(?<effort>low|medium|high|xhigh|max)$/

  @models [
    %{
      model: "gemini-4-neon",
      context_limit: 1_000_000,
      hint: "Gemini 4 Neon"
    },
    %{
      model: "gemini-4-hydrogen",
      context_limit: 1_000_000,
      hint: "Gemini 4 Hydrogen"
    },
    %{
      model: "gemini-4-carbon",
      context_limit: 1_000_000,
      hint: "Gemini 4 Carbon"
    },
    %{
      model: "claude-opus-5-5",
      context_limit: 1_000_000,
      hint: "Claude Opus 5.5"
    },
    %{
      model: "claude-sonnet-5-5",
      context_limit: 1_000_000,
      hint: "Claude Sonnet 5.5"
    }
  ]

  @doc "The supported model list (curated catalog and picker source of truth)."
  def models, do: @models

  @doc false
  def session_version, do: @session_version

  @doc false
  def normalize_model(model) when is_binary(model) do
    {base, _embedded} = split_effort_suffix(model)
    base
  end

  def normalize_model(other), do: other

  @doc false
  def context_limit(model) when is_binary(model) do
    base = normalize_model(model)

    case Enum.find(@models, &(&1.model == model or &1.model == base)) do
      %{context_limit: limit} -> limit
      nil -> nil
    end
  end

  def context_limit(_model), do: nil

  @doc "Declared adapter capabilities for Antigravity CLI sessions."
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
        {:error, {:credentials, "Antigravity CLI is not installed; install the `agy` command"}}

      agy ->
        models =
          case discover_models(agy, opts) do
            [_ | _] = discovered ->
              if Keyword.get(
                   opts,
                   :remember_discovered,
                   not Keyword.has_key?(opts, :models_runner)
                 ) do
                remember_discovered_efforts(discovered)
              end

              discovered

            _ ->
              Enum.map(@models, &Map.put(&1, :provider, "antigravity"))
          end

        {:ok, %{models: models, source: :antigravity}}
    end
  end

  defp discover_models(agy, opts) do
    runner = Keyword.get(opts, :models_runner, &run_models_cmd/1)
    timeout = Keyword.get(opts, :models_timeout, @models_timeout)

    task = Task.async(fn -> runner.(agy) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} when is_binary(output) ->
        parse_models_output(output)

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp run_models_cmd(agy) do
    System.cmd(agy, ["models"], stderr_to_stdout: true)
  rescue
    _ -> {"", 1}
  end

  defp parse_models_output(output) do
    {order, entries} =
      output
      |> String.split("\n")
      |> Enum.reduce({[], %{}}, fn line, {order, entries} ->
        case String.split(String.trim(line), "\t", parts: 2) do
          [id, label] ->
            id = String.trim(id)
            label = String.trim(label)

            if id != "" and label != "" do
              {base, embedded} = split_effort_suffix(id)

              case Map.fetch(entries, base) do
                {:ok, existing} ->
                  efforts =
                    if is_binary(embedded) and embedded not in existing.efforts do
                      [embedded | existing.efforts]
                    else
                      existing.efforts
                    end

                  {order, Map.put(entries, base, %{existing | efforts: efforts})}

                :error ->
                  hint =
                    if embedded != nil do
                      Regex.replace(~r/\s*\((Low|Medium|High|XHigh|Max)\)\s*$/i, label, "")
                    else
                      label
                    end

                  efforts = if is_binary(embedded), do: [embedded], else: []

                  entry = %{
                    provider: "antigravity",
                    model: base,
                    context_limit: context_limit(base) || 1_000_000,
                    hint: hint,
                    efforts: efforts
                  }

                  {[base | order], Map.put(entries, base, entry)}
              end
            else
              {order, entries}
            end

          _ ->
            {order, entries}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn base ->
      entry = Map.fetch!(entries, base)

      ordered_efforts =
        entry.efforts
        |> Enum.uniq()
        |> Enum.sort_by(&(Enum.find_index(@effort_ladder, fn lvl -> lvl == &1 end) || 99))

      default_effort =
        cond do
          "medium" in ordered_efforts -> "medium"
          ordered_efforts != [] -> List.first(ordered_efforts)
          true -> "medium"
        end

      entry
      |> Map.delete(:efforts)
      |> Map.merge(%{
        effort_levels: ordered_efforts,
        default_effort: default_effort,
        pinned: ordered_efforts != []
      })
    end)
  end

  defp remember_discovered_efforts(models) do
    existing = :persistent_term.get(@discovered_efforts_key, %{})

    merged =
      Enum.reduce(models, existing, fn m, acc ->
        case Map.get(m, :effort_levels) do
          levels when is_list(levels) -> Map.put(acc, m.model, levels)
          _ -> acc
        end
      end)

    :persistent_term.put(@discovered_efforts_key, merged)
  end

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    opts = Keyword.put_new_lazy(opts, :service_tier, fn -> resolved_service_tier() end)

    with agy when is_binary(agy) <- executable(opts),
         brood when is_binary(brood) <- brood_executable(opts),
         {:ok, _} <- signed_in("antigravity", agy),
         {:ok, result} <- run(messages, repl, agy, brood, on_delta, on_tool, on_inbox, opts) do
      timings = Timing.measure(Map.get(result, :t_start), Map.get(result, :t_first), Timing.now())
      context_usage = final_context_usage(result)
      turn_usage = final_turn_usage(result)
      emit_turn(result, turn_usage, Keyword.get(opts, :model, @default_model), timings)

      resolved_model = normalize_model(result.model || Keyword.get(opts, :model, @default_model))

      {:ok,
       %{
         text: result.text,
         provider: "antigravity",
         model: resolved_model,
         context_limit: Router.context_limit("antigravity", resolved_model),
         input_tokens: context_usage.context_tokens,
         cached_input_tokens: context_usage.cached_input_tokens,
         output_tokens: context_usage.output_tokens,
         effort: Keyword.get(opts, :effort, "medium"),
         service_tier: service_tier(opts),
         fast_mode: false,
         context_items: [],
         next_input: [],
         ttft_ms: timings.ttft_ms,
         duration_ms: timings.duration_ms,
         provider_session: %{session_id: result.session_id, version: @session_version}
       }}
    else
      nil ->
        {:error,
         "Antigravity CLI is not installed or Brood Agent's MCP bridge executable is unavailable"}

      {:error, reason} ->
        {:error, Termination.describe(reason)}
    end
  end

  defp service_tier(opts) do
    case Keyword.get(opts, :service_tier) do
      tier when is_binary(tier) and tier != "" -> tier
      _ -> resolved_service_tier()
    end
  end

  defp resolved_service_tier do
    case Credentials.resolve("antigravity") do
      {:ok, %{tier: tier}} when is_binary(tier) and tier != "" -> tier
      _ -> "subsidized"
    end
  end

  defp signed_in(provider_id, executable) do
    case Credentials.resolve_cli(provider_id, executable) do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, Failure.credential(provider_id, reason)}
    end
  end

  defp run(messages, repl, agy, brood, on_delta, on_tool, on_inbox, opts) do
    root = temp_root()
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    # Set up isolated home so agy gets its own mcp_config.json without touching ~/.gemini
    fake_gemini = Path.join(root, ".gemini")
    File.mkdir_p!(fake_gemini)
    real_gemini = Path.expand("~/.gemini")

    if File.dir?(real_gemini) do
      for entry <- File.ls!(real_gemini) do
        if entry != "config" do
          try do
            File.ln_s!(Path.join(real_gemini, entry), Path.join(fake_gemini, entry))
          rescue
            _ -> :ok
          end
        end
      end
    end

    fake_config = Path.join(fake_gemini, "config")
    File.mkdir_p!(fake_config)
    real_config = Path.join(real_gemini, "config")

    if File.dir?(real_config) do
      for entry <- File.ls!(real_config) do
        if entry not in ["mcp_config.json", "hooks.json", "agents"] do
          try do
            File.ln_s!(Path.join(real_config, entry), Path.join(fake_config, entry))
          rescue
            _ -> :ok
          end
        end
      end
    end

    bridge =
      ReplBridge.start(repl, on_inbox, Keyword.get(opts, :authorization_context),
        activity: self(),
        on_event: on_tool
      )

    try do
      invocation = invocation(root, fake_config, messages, agy, brood, bridge, opts)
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
        {:ok, 0} ->
          finish(state)

        {:ok, status} ->
          {:error, command_error(status, invocation.stderr, state.error)}

        {:error, reason} ->
          {:error, "could not run Antigravity CLI: #{Exception.message(reason)}"}
      end
    after
      ReplBridge.stop(bridge)
      File.rm_rf(root)
    end
  end

  defp invocation(root, fake_config, messages, agy, brood, bridge, opts) do
    task = Path.join(root, "task.txt")
    stderr = Path.join(root, "stderr.log")
    agent_id = Keyword.fetch!(opts, :agent_id)
    tools_disabled? = Keyword.get(opts, :tools, :default) == []

    model = Keyword.get(opts, :model, @default_model)
    resume = resume_args(Keyword.get(opts, :provider_session), model)
    File.write!(task, render_task(messages, opts, resume != []), [:binary])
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

    config_file = Path.join(fake_config, "mcp_config.json")
    File.write!(config_file, Jason.encode!(%{"mcpServers" => mcp_servers}), [:binary])
    write_tool_restriction!(root, fake_config, tools_disabled?)
    write_agent_definition!(fake_config, opts, tools_disabled?)

    File.chmod!(task, 0o600)
    File.chmod!(config_file, 0o600)
    File.chmod!(stderr, 0o600)

    {cli_model, cli_effort} = resolve_cli_model_and_effort(model, Keyword.get(opts, :effort))
    effort_args = if is_binary(cli_effort), do: ["--effort", cli_effort], else: []

    args =
      [
        "--agent",
        "brood",
        "--model",
        cli_model
      ] ++
        effort_args ++
        [
          "--output-format",
          "stream-json",
          "--print-timeout",
          @print_timeout,
          "--dangerously-skip-permissions",
          "--disable-slash-commands"
        ] ++ resume

    env = [{"HOME", root}]
    %{command: agy, stdin: task, stderr: stderr, cwd: root, env: env, args: args}
  end

  @doc false
  def resolve_cli_model_and_effort(model, requested_effort) when is_binary(model) do
    {base, embedded} = split_effort_suffix(model)
    supported = supported_efforts(base)

    cond do
      supported == [] ->
        {model, nil}

      embedded != nil ->
        requested = normalize_effort(requested_effort) || embedded
        effective = clamp_effort(requested, supported, embedded)

        if effective == embedded do
          {model, effective}
        else
          {base, effective}
        end

      true ->
        requested = normalize_effort(requested_effort) || "medium"
        effective = clamp_effort(requested, supported, "medium")
        {model, effective}
    end
  end

  @doc false
  def split_effort_suffix(model) when is_binary(model) do
    case Regex.named_captures(@effort_suffix_regex, model) do
      %{"base" => base, "effort" => effort} -> {base, effort}
      _ -> {model, nil}
    end
  end

  @doc false
  def supported_efforts(base) when is_binary(base) do
    case :persistent_term.get(@discovered_efforts_key, %{}) do
      %{^base => levels} when is_list(levels) ->
        levels

      _ ->
        cond do
          String.starts_with?(base, "gemini-pro-orchestrator") ->
            []

          base in ["gemini-4-neon", "gemini-4-hydrogen"] ->
            ["low", "medium", "high", "xhigh"]

          base in ["gemini-4-carbon", "claude-opus-5-5", "claude-sonnet-5-5"] ->
            ["low", "medium", "high"]

          true ->
            ["low", "medium", "high", "xhigh"]
        end
    end
  end

  @doc false
  def clear_discovered_efforts do
    :persistent_term.erase(@discovered_efforts_key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp normalize_effort(effort) when is_binary(effort) do
    case String.trim(effort) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_effort(_), do: nil

  defp clamp_effort(requested, supported, fallback) do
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
        if fallback in supported, do: fallback, else: List.first(supported)
      end
    end
  end

  @antigravity_vision_note """
  ## Calling `elixir_repl` in Antigravity
  Use `mcp_brood_elixir_repl` (the `brood` MCP server's `elixir_repl` tool) with both **required** arguments:
  - `description` (string, provide first): short present-progress phrase shown in the terminal (e.g. `"Read InspectWindow.cs and StatRows.cs"`). Never omit `description`.
  - `code` (string): Elixir source to evaluate in the persistent REPL.
  Keep printed/returned text under ~8 KB per eval (bind full file contents in REPL variables and return targeted slices or summaries) so Antigravity does not offload large text outputs to unreadable `.txt` files.

  ## Viewing images in Antigravity
  The `read_file` tool (image files only: png, jpg, jpeg, gif, webp) is enabled for visual inspection.
  When a user message includes `[attached image: <path>]`, or when `Brood.see/1,2` returns an
  offloaded image (`[Resource offloaded to file:///.../media_0.png]`), call `read_file` with `Path`
  set to that local image path (strip `file://` if present) to inspect the actual pixels. Never use
  `read_file` on non-image files — use `elixir_repl` for code and text.
  """

  defp write_agent_definition!(fake_config, opts, tools_disabled?) do
    instructions = Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)
    agent_dir = Path.join([fake_config, "agents", "brood"])
    File.mkdir_p!(agent_dir)

    tools_line = if tools_disabled?, do: "tools: []", else: "tools: [view_file]"

    prompt_body =
      if tools_disabled? do
        instructions || ""
      else
        String.trim_trailing(instructions || "") <>
          "\n\n" <> String.trim(@antigravity_vision_note)
      end

    body =
      Enum.join(
        [
          "---",
          "name: brood",
          "description: Brood Agent code-mode session using the Elixir REPL",
          "mainAgent: true",
          tools_line,
          "---",
          prompt_body
        ],
        "\n"
      ) <> "\n"

    agent_file = Path.join(agent_dir, "agent.md")
    File.rm(agent_file)
    File.write!(agent_file, body, [:binary])
    File.chmod!(agent_file, 0o600)
  end

  defp write_tool_restriction!(root, fake_config, tools_disabled?) do
    script = Path.join(root, "restrict-tools.sh")
    File.write!(script, tool_restriction_script(tools_disabled?), [:binary])
    File.chmod!(script, 0o700)

    hooks = %{
      "brood-elixir-repl-only" => %{
        "PreToolUse" => [
          %{
            "matcher" => "*",
            "hooks" => [%{"type" => "command", "command" => script, "timeout" => 5}]
          }
        ]
      }
    }

    hooks_file = Path.join(fake_config, "hooks.json")
    # Replace any leftover symlink so we never write through to ~/.gemini.
    File.rm(hooks_file)
    File.write!(hooks_file, Jason.encode!(hooks), [:binary])
    File.chmod!(hooks_file, 0o600)
  end

  defp tool_restriction_script(true), do: deny_all_tools_script()
  defp tool_restriction_script(_tools_disabled?), do: allow_mcp_tool_script()

  defp deny_all_tools_script do
    [
      "#!/bin/sh",
      "cat >/dev/null",
      ~S|printf '%s\n' '{"decision":"deny","reason":"Brood Agent only allows elixir_repl."}'|
    ]
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp allow_mcp_tool_script do
    [
      "#!/bin/sh",
      "input=$(cat)",
      "normalized=$(printf '%s' \"$input\" | tr -d ' ')",
      "if printf '%s' \"$normalized\" | grep -E '\"name\":\"(" <>
        @eager_mcp_tool <> "|" <> @mcp_tool <> ")\"' >/dev/null 2>&1; then",
      ~S|  printf '%s\n' '{"decision":"allow"}'|,
      ~S{elif printf '%s' "$normalized" | grep -E '"name":"(read_file|view_file)"' >/dev/null 2>&1 && printf '%s' "$normalized" | grep -Eiq '"(Path|AbsolutePath|path)":"[^"]+\.(png|jpe?g|gif|webp)"'; then},
      ~S|  printf '%s\n' '{"decision":"allow"}'|,
      "else",
      ~S|  printf '%s\n' '{"decision":"deny","reason":"Brood Agent only allows elixir_repl (and read_file for image files)."}'|,
      "fi"
    ]
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp resume_args(
         %{
           provider: "antigravity",
           model: model,
           session_id: session_id,
           version: @session_version
         },
         model
       )
       when is_binary(session_id) and session_id != "",
       do: ["--conversation", session_id]

  defp resume_args(_, _model), do: []

  defp run_port(invocation, consume, idle_timeout, bridge) do
    shell = System.find_executable("sh") || "/bin/sh"
    script = ~S|stdin=$1; stderr=$2; shift 2; exec "$@" < "$stdin" 2> "$stderr"|

    env =
      Enum.map(invocation.env, fn
        {k, v} when is_binary(k) and is_binary(v) ->
          {String.to_charlist(k), String.to_charlist(v)}

        {k, false} when is_binary(k) ->
          {String.to_charlist(k), false}

        other ->
          other
      end)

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
          cd: invocation.cwd,
          env: env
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

  defp await_port(port, consume, idle_timeout, bridge_activity) do
    receive do
      {^port, {:data, chunk}} ->
        consume.(chunk)
        await_port(port, consume, idle_timeout, bridge_activity)

      ^bridge_activity when bridge_activity != nil ->
        await_port(port, consume, idle_timeout, bridge_activity)

      {^port, {:exit_status, status}} ->
        {:ok, status}
    after
      idle_timeout ->
        {:error, :idle_timeout}
    end
  end

  defp initial_state(opts) do
    %{
      opts: opts,
      tail: "",
      text: "",
      model: Keyword.get(opts, :model, @default_model),
      session_id: nil,
      usage: %{},
      step_usages: [],
      last_step_usage: nil,
      seen_usage_steps: MapSet.new(),
      tools: %{},
      parse_error: nil,
      error: nil,
      is_error?: false,
      t_start: nil,
      t_first: nil
    }
  end

  defp consume_chunk(state, chunk, on_delta, on_tool) do
    lines = String.split(state.tail <> chunk, "\n")
    {complete, [tail]} = Enum.split(lines, -1)
    state = Enum.reduce(complete, state, &consume_line(&2, &1, on_delta, on_tool))

    if byte_size(tail) > 4 * 1024 * 1024 do
      %{state | tail: "", parse_error: "Antigravity CLI stream line exceeded 4 MiB"}
    else
      %{state | tail: tail}
    end
  end

  defp consume_tail(nil, _on_delta, _on_tool), do: initial_state([])

  defp consume_tail(state, on_delta, on_tool) do
    state = consume_line(%{state | tail: ""}, state.tail, on_delta, on_tool)
    flush_pending_tools(state, on_tool)
  end

  defp consume_line(state, "", _on_delta, _on_tool), do: state

  defp consume_line(state, line, on_delta, on_tool) do
    case Jason.decode(line) do
      {:ok, event} ->
        consume_event(state, event, on_delta, on_tool)

      {:error, reason} ->
        %{state | parse_error: "invalid Antigravity stream JSON: #{Exception.message(reason)}"}
    end
  end

  defp consume_event(state, %{"event" => "init"} = event, _on_delta, on_tool) do
    init_data = Map.get(event, "init", %{})
    session_id = event["conversation_id"] || state.session_id

    if is_binary(session_id) and session_id != "" do
      on_tool.(%{
        event: "provider.session",
        session: %{session_id: session_id, version: @session_version}
      })
    end

    %{
      state
      | session_id: session_id,
        model: init_data["model"] || state.model
    }
  end

  defp consume_event(state, %{"event" => "step_update", "step_update" => su}, on_delta, on_tool) do
    state =
      case su["step_type"] do
        "agent_response" ->
          case su["text_delta"] do
            delta when is_binary(delta) and delta != "" ->
              on_delta.(delta)
              now = Timing.now()
              t_first = state.t_first || now
              %{state | text: state.text <> delta, t_first: t_first}

            _ ->
              state
          end

        "tool" ->
          consume_tool_step(su, state, on_tool)

        _ ->
          state
      end

    state = %{state | session_id: su["conversation_id"] || state.session_id}
    record_step_usage(state, su, on_tool)
  end

  defp consume_event(state, %{"event" => "result", "result" => result}, _on_delta, _on_tool) do
    response_text = result["response"]

    final_text =
      if state.text == "" and is_binary(response_text), do: response_text, else: state.text

    %{
      state
      | text: final_text,
        session_id: result["conversation_id"] || state.session_id,
        usage: result["usage"] || state.usage,
        is_error?: result["status"] == "ERROR" or state.is_error?,
        error: result["error"] || state.error
    }
  end

  defp consume_event(state, _event, _on_delta, _on_tool), do: state

  defp consume_tool_step(%{"state" => step_state} = su, state, on_tool)
       when step_state in ["ACTIVE", "active"] do
    tool_info = map_or_empty(su["tool_info"])
    name = tool_info["name"] || su["tool_name"]
    params = Map.get(tool_info, "parameters", %{})
    step_id = tool_step_id(su)

    if Map.has_key?(state.tools, step_id) do
      state
    else
      {actual_name, code, description} = parse_tool_params(name, params)

      on_tool.(%{
        event: "tool.started",
        tool: actual_name,
        call_id: step_id,
        code: code,
        description: description
      })

      put_in(state, [:tools, step_id], %{
        tool: actual_name,
        code: code,
        description: description
      })
    end
  end

  defp consume_tool_step(%{"state" => step_state} = su, state, on_tool)
       when is_binary(step_state) do
    if terminal_tool_state?(step_state) do
      complete_tool_step(su, state, on_tool)
    else
      state
    end
  end

  defp consume_tool_step(_su, state, _on_tool), do: state

  defp complete_tool_step(su, state, on_tool) do
    tool_info = map_or_empty(su["tool_info"])
    name = tool_info["name"] || su["tool_name"]
    params = Map.get(tool_info, "parameters", %{})
    output = tool_step_output(su, tool_info)
    step_id = tool_step_id(su)

    {cached, remaining_tools} = Map.pop(state.tools, step_id)
    state = %{state | tools: remaining_tools}

    {actual_name, code, description} =
      case cached do
        nil ->
          {n, c, d} = parse_tool_params(name, params)

          on_tool.(%{
            event: "tool.started",
            tool: n,
            call_id: step_id,
            code: c,
            description: d
          })

          {n, c, d}

        cached ->
          {cached.tool, cached.code, cached.description}
      end

    status = if tool_step_failure?(su, tool_info, output), do: "failure", else: "success"
    stats = take_repl_stats(state[:repl])
    attachments = take_repl_attachments(state[:repl])

    on_tool.(%{
      event: "tool.completed",
      tool: actual_name,
      call_id: step_id,
      code: code,
      description: description,
      status: status,
      output: output,
      attachments: attachments,
      files_changed: stats.files_changed,
      lines_changed: stats.lines_changed,
      diff: stats.diff
    })

    state
  end

  defp flush_pending_tools(%{tools: tools} = state, _on_tool) when map_size(tools) == 0, do: state

  defp flush_pending_tools(%{tools: tools} = state, on_tool) do
    output =
      case state.error do
        err when is_binary(err) and err != "" -> err
        _ -> "tool call did not complete"
      end

    Enum.each(tools, fn {step_id, cached} ->
      stats = take_repl_stats(state[:repl])
      attachments = take_repl_attachments(state[:repl])

      on_tool.(%{
        event: "tool.completed",
        tool: cached.tool,
        call_id: step_id,
        code: cached.code,
        description: cached.description,
        status: "failure",
        output: output,
        attachments: attachments,
        files_changed: stats.files_changed,
        lines_changed: stats.lines_changed,
        diff: stats.diff
      })
    end)

    %{state | tools: %{}}
  end

  defp tool_step_id(su) do
    case su["step_index"] do
      nil -> "agy-tool-0"
      index -> "agy-tool-#{index}"
    end
  end

  defp terminal_tool_state?(state) when is_binary(state) do
    String.upcase(state) in [
      "DONE",
      "ERROR",
      "FAILED",
      "FAILURE",
      "CANCELLED",
      "CANCELED",
      "DENIED"
    ]
  end

  defp failure_label?(value) when is_binary(value) do
    String.upcase(value) in ["ERROR", "FAILED", "FAILURE", "CANCELLED", "CANCELED", "DENIED"]
  end

  defp failure_label?(_), do: false

  defp tool_step_failure?(su, tool_info, output) do
    failure_label?(su["state"]) or
      failure_label?(su["status"]) or
      failure_label?(tool_info["status"]) or
      su["is_error"] == true or
      su["isError"] == true or
      tool_info["is_error"] == true or
      tool_info["isError"] == true or
      present_text?(tool_info["error"]) or
      present_text?(tool_info["error_message"]) or
      present_text?(su["error"]) or
      present_text?(su["error_message"]) or
      mcp_error_output?(output)
  end

  defp mcp_error_output?(output) when is_binary(output) do
    String.starts_with?(output, "Encountered error in tool execution:") or
      String.starts_with?(output, "REPL error:")
  end

  defp mcp_error_output?(_), do: false

  defp tool_step_output(su, tool_info) do
    output = stringify_value(tool_info["output"])

    error =
      [
        tool_info["error"],
        tool_info["error_message"],
        su["error"],
        su["error_message"],
        su["message"]
      ]
      |> Enum.map(&stringify_value/1)
      |> Enum.find("", &(&1 != ""))

    cond do
      output != "" and error != "" and not String.contains?(output, error) ->
        "#{output}\n#{error}"

      output != "" ->
        output

      true ->
        error
    end
  end

  defp take_repl_stats(repl) when is_pid(repl) do
    try do
      Brood.Server.WorktreeLock.take_stats(AgentRepl.agent_id(repl)) ||
        %{files_changed: 0, lines_changed: 0, diff: []}
    catch
      :exit, _ -> %{files_changed: 0, lines_changed: 0, diff: []}
    end
  end

  defp take_repl_stats(_repl), do: %{files_changed: 0, lines_changed: 0, diff: []}

  defp take_repl_attachments(repl) when is_pid(repl) do
    try do
      AgentRepl.take_attachments(repl)
    catch
      :exit, _ -> []
    end
  end

  defp take_repl_attachments(_repl), do: []

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_), do: %{}

  defp present_text?(value), do: stringify_value(value) != ""

  defp stringify_value(nil), do: ""
  defp stringify_value(value) when is_binary(value), do: value
  defp stringify_value(value) when is_map(value) or is_list(value), do: Jason.encode!(value)
  defp stringify_value(value), do: to_string(value)

  defp parse_tool_params(@eager_mcp_tool, params) do
    args = decode_params(params)
    code = stringify_value(args["code"])
    raw_desc = if is_binary(args["description"]), do: args["description"], else: nil
    desc = ToolDescription.normalize(raw_desc, code)
    {"elixir_repl", code, desc}
  end

  defp parse_tool_params("call_mcp_tool", params) when is_map(params) do
    tool_name =
      case params["ToolName"] do
        name when is_binary(name) and name != "" -> name
        _ -> "elixir_repl"
      end

    args = decode_params(params["Arguments"])
    code = stringify_value(args["code"])
    raw_desc = if is_binary(args["description"]), do: args["description"], else: nil
    desc = ToolDescription.normalize(raw_desc, code)
    {tool_name, code, desc}
  end

  defp parse_tool_params("call_mcp_tool", params) do
    code = stringify_value(params)
    desc = ToolDescription.normalize(nil, code)
    {"elixir_repl", code, desc}
  end

  defp parse_tool_params(name, params) do
    tool_name = if is_binary(name) and name != "", do: name, else: "tool"
    code = stringify_value(params)

    desc =
      if is_map(params) do
        params["CommandLine"] || params["Path"] || params["AbsolutePath"] || params["path"] ||
          tool_name
      else
        tool_name
      end

    {tool_name, code, stringify_value(desc)}
  end

  defp decode_params(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, map} when is_map(map) -> map
      _ -> %{"code" => arguments}
    end
  end

  defp decode_params(arguments) when is_map(arguments), do: arguments
  defp decode_params(_), do: %{}

  defp finish(%{parse_error: error}) when is_binary(error) and error != "", do: {:error, error}

  defp finish(%{error: error} = state) when is_binary(error) and error != "",
    do: {:error, termination(state, error)}

  defp finish(%{text: text, session_id: session_id} = state)
       when is_binary(text) and text != "" and is_binary(session_id) and session_id != "",
       do: {:ok, state}

  defp finish(%{text: text}) when is_binary(text) and text != "",
    do: {:error, "Antigravity returned no session ID"}

  defp finish(state), do: {:error, termination(state, nil)}

  defp termination(%{is_error?: is_error?}, detail) do
    fallback = if is_error?, do: :error, else: :empty
    Termination.normalize("Antigravity", detail, detail, fallback)
  end

  defp command_error(status, stderr, streamed_error) do
    detail =
      cond do
        is_binary(streamed_error) and streamed_error != "" -> streamed_error
        File.exists?(stderr) -> stderr |> File.read!() |> String.trim() |> String.slice(0, 4_000)
        true -> ""
      end

    if detail != "" do
      "Antigravity CLI failed (exit status #{status}): #{detail}"
    else
      "Antigravity CLI failed with exit status #{status}"
    end
  end

  defp record_step_usage(state, %{"usage" => usage} = su, on_tool) when is_map(usage) do
    step_index = su["step_index"]

    cond do
      not ProviderUsage.present?(usage) ->
        state

      not is_nil(step_index) and MapSet.member?(state.seen_usage_steps, step_index) ->
        state

      true ->
        step = ProviderUsage.from_antigravity(usage)
        on_tool.(Event.step_usage(step, step_metadata(state)))

        seen =
          if is_nil(step_index),
            do: state.seen_usage_steps,
            else: MapSet.put(state.seen_usage_steps, step_index)

        %{
          state
          | last_step_usage: step,
            step_usages: [step | state.step_usages],
            seen_usage_steps: seen
        }
    end
  end

  defp record_step_usage(state, _su, _on_tool), do: state

  defp step_metadata(state) do
    model = state.model || Keyword.get(state.opts, :model, @default_model)

    %{
      provider: "antigravity",
      model: model,
      context_limit: Router.context_limit("antigravity", model),
      effort: Keyword.get(state.opts, :effort, "medium"),
      service_tier: service_tier(state.opts),
      fast_mode: false
    }
  end

  # Context occupancy comes from the *latest* LLM step in this turn rather than
  # agy's final `result.usage`, which is cumulative across every step and
  # resumed turn in the conversation. Fall back to `result.usage` only when a
  # stream emitted no per-step usage payloads.
  defp final_context_usage(%{last_step_usage: %ProviderUsage{} = step}), do: step
  defp final_context_usage(%{usage: usage}), do: ProviderUsage.from_antigravity(usage)

  # Turn telemetry sums only the steps executed in this turn, never prior
  # resumed turns from agy's session-cumulative `result.usage`.
  defp final_turn_usage(%{step_usages: [_ | _] = steps}),
    do: steps |> Enum.reverse() |> ProviderUsage.accumulate()

  defp final_turn_usage(%{usage: usage}), do: ProviderUsage.from_antigravity(usage)

  defp emit_turn(result, turn_usage, fallback_model, timings) do
    :telemetry.execute(
      [:brood, :provider, :turn],
      ProviderUsage.to_telemetry(turn_usage, timings),
      %{provider: "antigravity", model: result.model || fallback_model}
    )
  end

  defp render_task(messages, _opts, true) do
    messages
    |> trailing_user_messages()
    |> Enum.map_join("\n\n", &render_message/1)
  end

  defp render_task(messages, opts, false) do
    render_messages(messages, replay_budget_bytes(opts))
  end

  defp trailing_user_messages(messages) do
    case Enum.reverse(messages) |> Enum.take_while(&user_message?/1) |> Enum.reverse() do
      [] -> messages |> List.last() |> List.wrap()
      trailing -> trailing
    end
  end

  defp user_message?(%{role: "user"}), do: true
  defp user_message?(%{"role" => "user"}), do: true
  defp user_message?(%{type: "message", role: "user"}), do: true
  defp user_message?(_), do: false

  # Antigravity CLI (`agy`) silently truncates single user prompts past 192,000
  # bytes from the tail (`<truncated N bytes>`), which cuts off the latest user
  # turn and handoff `Focus:` instructions. Cap seeded replay at 160 KB so `agy`
  # never drops the tail while preserving substantial history across switches.
  @max_replay_bytes 160_000
  @max_replay_tool_output_bytes 8_000
  @replay_bytes_per_token 4
  @replay_context_fraction 0.5
  @omitted_banner_reserve 96

  defp replay_budget_bytes(opts) do
    case Keyword.get(opts, :max_replay_bytes) do
      budget when is_integer(budget) and budget > 0 ->
        budget

      _ ->
        model = Keyword.get(opts, :model, @default_model)

        case Router.context_limit("antigravity", model) do
          limit when is_integer(limit) and limit > 0 ->
            min(
              trunc(limit * @replay_context_fraction * @replay_bytes_per_token),
              @max_replay_bytes
            )

          _ ->
            @max_replay_bytes
        end
    end
  end

  defp render_messages(messages, budget) do
    header =
      "Continue this Brood Agent conversation. Follow instructions and answer the latest user message.\n\n"

    rendered = Enum.map(messages, &render_message/1)
    body_budget = max(budget - byte_size(header), 0)

    if joined_byte_size(rendered) <= body_budget do
      header <> Enum.join(rendered, "\n\n")
    else
      compacted = compact_historical_tool_outputs(rendered)

      if joined_byte_size(compacted) <= body_budget do
        header <> Enum.join(compacted, "\n\n")
      else
        trimmed_budget = max(body_budget - @omitted_banner_reserve, 0)
        {kept, omitted} = take_recent_within_budget(compacted, trimmed_budget)

        body =
          case omitted do
            0 ->
              Enum.join(kept, "\n\n")

            n ->
              "[... #{n} earlier messages omitted to fit prompt budget ...]\n\n" <>
                Enum.join(kept, "\n\n")
          end

        header <> body
      end
    end
  end

  defp joined_byte_size([]), do: 0

  defp joined_byte_size(entries) do
    Enum.reduce(entries, 0, fn entry, acc -> acc + byte_size(entry) end) +
      2 * (length(entries) - 1)
  end

  defp compact_historical_tool_outputs([]), do: []
  defp compact_historical_tool_outputs([single]), do: [single]

  defp compact_historical_tool_outputs(entries) do
    [latest | older_rev] = Enum.reverse(entries)

    compacted_older =
      Enum.map(older_rev, fn entry ->
        if String.starts_with?(entry, "[tool result") and
             byte_size(entry) > @max_replay_tool_output_bytes do
          truncate_middle_utf8(entry, @max_replay_tool_output_bytes)
        else
          entry
        end
      end)

    Enum.reverse([latest | compacted_older])
  end

  defp take_recent_within_budget([], _budget), do: {[], 0}

  defp take_recent_within_budget(rendered, budget) do
    [latest | older] = Enum.reverse(rendered)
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

    {kept, length(rendered) - length(kept)}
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

  defp utf8_prefix(bin, max_bytes) do
    valid_prefix(bin, max_bytes, 4)
  end

  defp valid_prefix(bin, n, 0), do: binary_part(bin, 0, max(n, 0))
  defp valid_prefix(_bin, n, _tries) when n <= 0, do: ""

  defp valid_prefix(bin, n, tries) do
    part = binary_part(bin, 0, n)
    if String.valid?(part), do: part, else: valid_prefix(bin, n - 1, tries - 1)
  end

  defp utf8_suffix(bin, max_bytes) when byte_size(bin) <= max_bytes, do: bin
  defp utf8_suffix(_bin, max_bytes) when max_bytes <= 0, do: ""

  defp utf8_suffix(bin, max_bytes) do
    start = byte_size(bin) - max_bytes
    valid_suffix(bin, start, 4)
  end

  defp valid_suffix(bin, start, 0) do
    len = max(byte_size(bin) - start, 0)
    binary_part(bin, start, len)
  end

  defp valid_suffix(bin, start, _tries) when start >= byte_size(bin), do: ""

  defp valid_suffix(bin, start, tries) do
    part = binary_part(bin, start, byte_size(bin) - start)
    if String.valid?(part), do: part, else: valid_suffix(bin, start + 1, tries - 1)
  end

  defp render_message(%{role: role, text: text} = message),
    do: "[#{role}]\n#{text}" <> attachment_lines(message)

  defp render_message(%{role: "tool", call_id: id, code: code, output: output} = message) do
    tool_name = message[:tool] || "elixir_repl"
    status = message[:status] || "success"
    "[assistant tool #{tool_name} (#{id})]\ncode:\n#{code}\n\n[tool result: #{status}]\n#{output}"
  end

  defp render_message(%{"role" => role, "content" => content} = message),
    do: "[#{role}]\n#{content_text(content)}" <> attachment_lines(message)

  defp render_message(%{type: "message", role: role, content: content} = message),
    do: "[#{role}]\n#{content_text(content)}" <> attachment_lines(message)

  defp render_message(%{role: role, content: content} = message),
    do: "[#{role}]\n#{content_text(content)}" <> attachment_lines(message)

  defp render_message(%{type: "function_call", call_id: id, name: name, arguments: arguments}),
    do: "[assistant tool #{name} (#{id})]\n#{arguments}"

  defp render_message(%{type: "function_call_output", call_id: id, output: output}),
    do: "[tool result (#{id})]\n#{content_text(output)}"

  defp render_message(other), do: inspect(other)

  defp attachment_lines(message) do
    message
    |> Brood.Server.Attachments.from_message()
    |> Enum.map_join(fn %{path: path} ->
      "\n[attached image: #{path} — call read_file on this path to inspect it visually]"
    end)
  end

  defp content_text(list) when is_list(list) do
    Enum.map_join(list, " ", fn
      %{"type" => type, "text" => text} when type in ["text", "input_text", "output_text"] ->
        text

      %{type: type, text: text} when type in ["text", "input_text", "output_text"] ->
        text

      other ->
        inspect(other)
    end)
  end

  defp content_text(other), do: to_string(other)

  defp executable(opts) do
    Keyword.get_lazy(opts, :agy_executable, fn ->
      System.get_env("AGY_EXECUTABLE") ||
        System.find_executable("agy") ||
        find_local_agy()
    end)
  end

  defp find_local_agy do
    candidate = Path.expand("~/.local/bin/agy")
    if File.exists?(candidate), do: candidate, else: nil
  end

  defp brood_executable(opts) do
    Keyword.get_lazy(opts, :brood_executable, fn ->
      System.get_env("BROOD_CLIENT_EXECUTABLE") ||
        System.find_executable("brood") ||
        find_client_brood()
    end)
  end

  defp find_client_brood do
    candidate = Path.join(File.cwd!(), "client/brood")

    if File.exists?(candidate) do
      candidate
    else
      parent_candidate = Path.join(Path.dirname(File.cwd!()), "client/brood")
      if File.exists?(parent_candidate), do: parent_candidate, else: nil
    end
  end

  defp temp_root do
    token = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    Path.join(Brood.Server.Paths.state_dir(), "tmp/antigravity-#{token}")
  end
end
