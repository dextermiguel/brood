defmodule Brood.Server.MuseCode do
  @moduledoc "Muse Code CLI provider backed by Brood Agent's MCP REPL bridge."

  alias Brood.Server.{AgentRepl, Credentials, Prompt, ToolDescription}
  alias Brood.Server.ClaudeCode.Bridge
  alias Brood.Server.Provider.{Failure, Router, Termination, Timing}

  @default_model "muse-spark-1.3"
  @idle_timeout 300_000

  @models [
    %{model: "muse-spark-1.3", context_limit: 1_048_576, hint: "Muse Spark 1.3 · default"},
    %{
      model: "muse-spark-1.3-contributor",
      context_limit: 1_048_576,
      hint: "Muse Spark 1.3 Contributor"
    },
    %{model: "muse-spark-1.2", context_limit: 1_048_576, hint: "Muse Spark 1.2"},
    %{
      model: "muse-spark-1.2-contributor",
      context_limit: 1_048_576,
      hint: "Muse Spark 1.2 Contributor"
    }
  ]

  @doc "The supported model list (curated catalog and picker source of truth)."
  def models, do: @models

  @doc false
  def context_limit(model) when is_binary(model) do
    case Enum.find(@models, &(&1.model == model)) do
      %{context_limit: limit} -> limit
      nil -> 1_048_576
    end
  end

  def context_limit(_model), do: 128_000

  def list_models(opts \\ []) do
    case executable(opts) do
      nil ->
        {:error, {:credentials, "Muse Code is not installed; install the `muse` command"}}

      _ ->
        {:ok,
         %{
           models: Enum.map(@models, &Map.put(&1, :provider, "muse_code")),
           source: :muse_code
         }}
    end
  end

  def complete(messages, repl, on_delta, on_tool, on_inbox, opts \\ [])
      when is_list(messages) and (is_pid(repl) or is_nil(repl)) and is_function(on_delta, 1) and
             is_function(on_tool, 1) and is_function(on_inbox, 0) do
    opts = Keyword.put_new(opts, :agent_id, AgentRepl.agent_id(repl) || "ambient")

    with muse when is_binary(muse) <- executable(opts),
         brood when is_binary(brood) <- brood_executable(opts),
         {:ok, _} <- signed_in("muse_code", muse),
         {:ok, result} <- run(messages, repl, muse, brood, on_delta, on_tool, on_inbox, opts) do
      timings = Timing.measure(Map.get(result, :t_start), Map.get(result, :t_first), Timing.now())
      emit_turn(result, Keyword.get(opts, :model, @default_model), timings)

      {:ok,
       %{
         text: result.text,
         provider: "muse_code",
         model: result.model || Keyword.get(opts, :model, @default_model),
         context_limit:
           Router.context_limit(
             "muse_code",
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
         "Muse Code is not installed or Brood Agent's MCP bridge executable is unavailable"}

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
    case Credentials.resolve("muse_code") do
      {:ok, %{tier: tier}} when is_binary(tier) and tier != "" -> tier
      _ -> "subscription"
    end
  end

  defp signed_in(provider_id, executable) do
    case Credentials.resolve_cli(provider_id, executable) do
      {:ok, credential} -> {:ok, credential}
      {:error, reason} -> {:error, Failure.credential(provider_id, reason)}
    end
  end

  defp run(messages, repl, muse, brood, on_delta, on_tool, on_inbox, opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    root = Keyword.get_lazy(opts, :root, fn -> agent_root(agent_id) end)
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    xdg = Path.join(root, "xdg")
    fake_muse = Path.join(xdg, "muse")
    File.mkdir_p!(fake_muse)
    copy_muse_auth(fake_muse)

    bridge =
      Bridge.start(repl, on_inbox, Keyword.get(opts, :authorization_context),
        activity: self(),
        on_event: on_tool,
        emit_tools: true
      )

    try do
      invocation = invocation(root, fake_muse, messages, muse, brood, bridge, opts)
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
          {:error, "could not run Muse Code: #{Exception.message(reason)}"}
      end
    after
      Bridge.stop(bridge)
      File.rm(Path.join(root, "task.txt"))
      File.rm(Path.join(root, "stderr.log"))
      if Keyword.get(opts, :cleanup_root, false), do: File.rm_rf(root)
    end
  end

  defp invocation(root, fake_muse, messages, muse, brood, bridge, opts) do
    task = Path.join(root, "task.txt")
    stderr = Path.join(root, "stderr.log")
    agent_id = Keyword.fetch!(opts, :agent_id)
    tools_disabled? = Keyword.get(opts, :tools, :default) == []

    File.write!(task, render_task(messages, opts), [:binary])
    File.write!(stderr, "", [:binary])

    mcp_servers =
      if tools_disabled? do
        %{}
      else
        %{
          "brood" => %{
            "transport" => "stdio",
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

    settings_file = Path.join(fake_muse, "settings.json")

    File.write!(
      settings_file,
      Jason.encode!(%{
        "schema_version" => 1,
        "mcp_servers" => mcp_servers,
        # Brood owns turn completion; Muse's observers must not reopen a reply.
        "runtime_capabilities" => %{
          "plugin:tbh-reminders:reminder:verify-reminder" => %{"enabled" => false},
          "plugin:tbh-reminders:reminder:goal-reminder" => %{"enabled" => false}
        }
      }),
      [:binary]
    )

    File.chmod!(task, 0o600)
    File.chmod!(settings_file, 0o600)
    File.chmod!(stderr, 0o600)

    model = Keyword.get(opts, :model, @default_model)
    workspace = Keyword.get_lazy(opts, :workspace, fn -> File.cwd!() end)
    auth_path = Path.join(fake_muse, "auth.json")
    xdg = Path.dirname(fake_muse)

    args =
      [
        "exec",
        "--json",
        "--yolo",
        "--approval-judge",
        "off",
        "--trust-workspace",
        "--disable-shell",
        "--disable-write",
        "--disable-web-tools",
        "--workspace",
        workspace,
        "--prompt-file",
        task,
        "--model",
        model
      ]

    env =
      [
        {"HOME", root},
        {"XDG_CONFIG_HOME", xdg}
      ] ++
        if(File.exists?(auth_path), do: [{"MUSE_AUTH_PATH", auth_path}], else: []) ++
        ambient_api_key_env()

    %{command: muse, stdin: task, stderr: stderr, cwd: root, env: env, args: args}
  end

  defp copy_muse_auth(fake_muse) do
    src = Brood.Server.Credentials.muse_credentials_path()
    dest = Path.join(fake_muse, "auth.json")

    if is_binary(src) and File.regular?(src) do
      File.cp!(src, dest)
    end
  end

  defp ambient_api_key_env do
    case System.get_env("META_API_KEY") do
      key when is_binary(key) and key != "" -> [{"META_API_KEY", key}]
      _ -> []
    end
  end

  defp run_port(invocation, consume, idle_timeout, bridge) do
    script = "exec 2>\"$2\"; exec <\"$1\"; exec \"$3\" \"${@:4}\""

    port =
      Port.open(
        {:spawn_executable, System.find_executable("sh") || "/bin/sh"},
        [
          :binary,
          :exit_status,
          :stream,
          :use_stdio,
          args:
            ["-c", script, "sh", invocation.stdin, invocation.stderr, invocation.command] ++
              invocation.args,
          cd: invocation.cwd,
          env:
            Enum.map(invocation.env, fn {k, v} ->
              {String.to_charlist(k), String.to_charlist(v)}
            end)
        ]
      )

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    try do
      await_port(port, consume, idle_timeout, Bridge.activity_message(bridge))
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

  defp await_port(port, consume, idle_timeout, activity_message) do
    receive do
      {^port, {:data, chunk}} ->
        consume.(chunk)
        await_port(port, consume, idle_timeout, activity_message)

      {^port, {:exit_status, status}} ->
        {:ok, status}

      ^activity_message when not is_nil(activity_message) ->
        await_port(port, consume, idle_timeout, activity_message)
    after
      idle_timeout ->
        {:error, :idle_timeout}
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
      subtype: nil,
      is_error?: false,
      parse_error: nil,
      partial?: false,
      blocks: %{},
      tools: %{},
      effort: Keyword.get(opts, :effort, "medium"),
      service_tier: service_tier(opts)
    }
  end

  defp consume_chunk(state, chunk, on_delta, on_tool) do
    lines = String.split(state.tail <> chunk, "\n")
    {complete, [tail]} = Enum.split(lines, -1)
    state = Enum.reduce(complete, state, &consume_line(&2, &1, on_delta, on_tool))

    if byte_size(tail) > 4 * 1024 * 1024 do
      %{state | tail: "", parse_error: "Muse Code stream line exceeded 4 MiB"}
    else
      %{state | tail: tail}
    end
  end

  defp consume_tail(nil, _on_delta, _on_tool), do: initial_state([])

  defp consume_tail(state, on_delta, on_tool) do
    state = consume_line(state, state.tail, on_delta, on_tool)
    %{state | tail: ""}
  end

  defp consume_line(state, "", _on_delta, _on_tool), do: state

  defp consume_line(state, line, on_delta, on_tool) do
    case Jason.decode(line) do
      {:ok, event} when is_map(event) ->
        consume_event(state, event, on_delta, on_tool)

      _ ->
        if String.starts_with?(line, "{") do
          %{state | parse_error: "invalid Muse Code stream JSON: #{line}"}
        else
          # Handle raw text lines gracefully
          on_delta.(line <> "\n")
          %{state | text: (state.text || "") <> line <> "\n"}
        end
    end
  end

  defp consume_event(state, %{"payload_type" => type} = event, on_delta, on_tool) do
    state
    |> remember_session(event)
    |> consume_payload(type, event["payload"] || %{}, on_delta, on_tool)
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
    text = event["result"] || event["text"]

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

  defp consume_event(state, %{"type" => "text_delta", "text" => text}, on_delta, _on_tool) do
    on_delta.(text)
    %{state | text: (state.text || "") <> text, partial?: true} |> Timing.stamp_first()
  end

  defp consume_event(state, %{"type" => "delta", "text" => text}, on_delta, _on_tool) do
    on_delta.(text)
    %{state | text: (state.text || "") <> text, partial?: true} |> Timing.stamp_first()
  end

  defp consume_event(
         state,
         %{"type" => "delta", "delta" => %{"text" => text}},
         on_delta,
         _on_tool
       ) do
    on_delta.(text)
    %{state | text: (state.text || "") <> text, partial?: true} |> Timing.stamp_first()
  end

  defp consume_event(
         state,
         %{"event" => "delta", "data" => %{"text" => text}},
         on_delta,
         _on_tool
       ) do
    on_delta.(text)
    %{state | text: (state.text || "") <> text, partial?: true} |> Timing.stamp_first()
  end

  defp consume_event(state, %{"session_id" => session_id} = event, _on_delta, _on_tool) do
    %{state | session_id: session_id, usage: merge_usage(state.usage, event["usage"])}
  end

  defp consume_event(state, _event, _on_delta, _on_tool), do: state

  defp consume_payload(state, "run.output.delta", %{"text" => text}, on_delta, _on_tool)
       when is_binary(text) and text != "" do
    on_delta.(text)
    Timing.stamp_first(%{state | text: (state.text || "") <> text})
  end

  # `run.terminal.completed` carries the full final text. When deltas already
  # streamed it, keep what we have; otherwise this is the only copy.
  defp consume_payload(state, "run.terminal.completed", %{"text" => text}, on_delta, _on_tool)
       when is_binary(text) and text != "" do
    if is_binary(state.text) and state.text != "" do
      state
    else
      on_delta.(text)
      %{state | text: text, partial?: true} |> Timing.stamp_first()
    end
  end

  defp consume_payload(state, "run.terminal.completed", _payload, _on_delta, _on_tool),
    do: state

  defp consume_payload(state, "run.terminal.failed", payload, _on_delta, _on_tool) do
    reason =
      case payload do
        %{"reason" => reason} when is_binary(reason) and reason != "" -> reason
        %{"text" => text} when is_binary(text) and text != "" -> text
        _ -> "Muse Code run failed"
      end

    %{state | error: reason}
  end

  defp consume_payload(state, _type, _payload, _on_delta, _on_tool), do: state

  defp remember_session(state, event) do
    id = get_in(event, ["stream", "id"]) || event["session_id"]

    if is_binary(id) and id != "" do
      %{state | session_id: id}
    else
      state
    end
  end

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
        %{state | text: (state.text || "") <> text, partial?: true} |> Timing.stamp_first()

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

  defp start_tool(state, %{"id" => id, "name" => name, "input" => input}, on_tool) do
    if state.tools[id] do
      state
    else
      code = input["code"] || ""
      description = ToolDescription.normalize(input["description"], code)

      on_tool.(%{
        event: "tool.started",
        tool: name,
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
          if is_pid(state[:repl]) do
            Brood.Server.WorktreeLock.take_stats(AgentRepl.agent_id(state.repl)) ||
              %{files_changed: 0, lines_changed: 0, diff: []}
          else
            %{files_changed: 0, lines_changed: 0, diff: []}
          end

        attachments =
          if is_pid(state[:repl]), do: AgentRepl.take_attachments(state.repl), else: []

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

        state
    end
  end

  defp result_content(content) when is_binary(content), do: content

  defp result_content(content) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{"type" => "text", "text" => text} -> text
      other -> inspect(other)
    end)
  end

  defp result_content(content), do: inspect(content)

  defp finish(%{parse_error: error}) when is_binary(error) and error != "", do: {:error, error}

  defp finish(%{error: error} = state) when is_binary(error) and error != "",
    do: {:error, termination(state, error)}

  # A missing session id stays nil: resume_args only resumes real CLI-owned
  # sessions, and a synthesized id would fail the next turn's --session-id.
  defp finish(%{text: text} = state) when is_binary(text) and text != "" do
    {:ok, state}
  end

  defp finish(state), do: {:error, termination(state, nil)}

  defp termination(%{subtype: subtype, is_error?: is_error?}, detail) do
    detail = if detail == subtype, do: nil, else: detail
    fallback = if is_error?, do: :error, else: :empty
    Termination.normalize("Muse Code", subtype, detail, fallback)
  end

  defp result_subtype(event) do
    case event["subtype"] do
      subtype when is_binary(subtype) and subtype != "" -> subtype
      _ -> nil
    end
  end

  defp result_error(%{"is_error" => true} = event) do
    event["result"] || event["error"] || event["subtype"] || "Muse Code failed"
  end

  defp result_error(_event), do: nil

  defp command_error(status, stderr, streamed_error) do
    detail =
      cond do
        is_binary(streamed_error) and streamed_error != "" -> streamed_error
        File.exists?(stderr) -> stderr |> File.read!() |> String.trim() |> String.slice(0, 4_000)
        true -> ""
      end

    "Muse Code exited with status #{status}" <> if(detail == "", do: "", else: ": " <> detail)
  end

  defp merge_usage(left, right) when is_map(right), do: Map.merge(left || %{}, right)
  defp merge_usage(left, _), do: left || %{}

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
      %{provider: "muse_code", model: result.model || fallback_model}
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

  defp render_task(messages, opts) do
    instructions = Keyword.get_lazy(opts, :instructions, fn -> Prompt.compose(opts) end)

    # Each invocation uses an isolated CLI home; a session ID cannot restore
    # earlier turns there. Brood's projected transcript is the source of truth.
    rendered_history = render_messages(messages)

    if instructions && instructions != "" do
      instructions <> "\n\n" <> rendered_history
    else
      rendered_history
    end
  end

  defp render_messages(messages) do
    messages
    |> Enum.map_join("\n\n", &render_message/1)
    |> then(
      &("Continue this Brood Agent conversation. Follow instructions and answer the latest user message.\n\n" <>
          &1)
    )
  end

  defp render_message(%{role: role, text: text}), do: "[#{role}]\n#{text}"

  defp render_message(%{role: "tool", call_id: id, code: code, output: output} = message) do
    tool_name = message[:tool] || "elixir_repl"
    status = message[:status] || "success"
    "[assistant tool #{tool_name} (#{id})]\ncode:\n#{code}\n\n[tool result: #{status}]\n#{output}"
  end

  defp render_message(%{"role" => role, "content" => content}),
    do: "[#{role}]\n#{content_text(content)}"

  defp render_message(%{type: "message", role: role, content: content}),
    do: "[#{role}]\n#{content_text(content)}"

  defp render_message(%{type: "function_call", call_id: id, name: name, arguments: arguments}),
    do: "[assistant tool #{name} (#{id})]\n#{arguments}"

  defp render_message(%{type: "function_call_output", call_id: id, output: output}),
    do: "[tool result (#{id})]\n#{content_text(output)}"

  defp render_message(other), do: inspect(other)

  defp content_text(content) when is_binary(content), do: content

  defp content_text(content) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{"text" => text} -> text
      %{text: text} -> text
      other -> inspect(other)
    end)
  end

  defp content_text(other), do: inspect(other)

  defp executable(opts) do
    case Keyword.fetch(opts, :executable) do
      {:ok, path} ->
        path

      :error ->
        case Brood.Server.Credentials.resolve("muse_code") do
          {:ok, %{executable: path}} when is_binary(path) -> path
          _ -> System.find_executable("muse") || find_local_muse()
        end
    end
  end

  defp find_local_muse do
    candidate = Path.expand("~/.local/bin/muse")
    if File.exists?(candidate), do: candidate, else: nil
  end

  defp brood_executable(opts) do
    Keyword.get(opts, :brood_executable) || System.get_env("BROOD_CLIENT_EXECUTABLE") ||
      System.find_executable("brood") || find_client_brood()
  end

  defp find_client_brood do
    cwd = File.cwd!()

    [
      Path.join(cwd, "client/brood"),
      Path.join(cwd, "brood")
    ]
    |> Enum.find(&File.regular?/1)
  end

  defp agent_root(agent_id) do
    Path.join([Brood.Server.Paths.state_dir(), "agents", agent_id, "muse"])
  end
end
