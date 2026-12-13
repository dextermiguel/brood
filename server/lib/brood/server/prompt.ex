defmodule Brood.Server.Prompt do
  @moduledoc """
  Composes the system prompt every provider sends on every request.
  """

  @max_soul_chars 16_384
  @max_instruction_chars 16_384
  @max_skill_entries 30
  @max_template_entries 20
  @max_roster_entries 16
  @max_mcp_tools 40
  @max_extension_entries 20

  alias Brood.Server.Paths
  alias Brood.Server.Prompt.Files

  def system(role \\ "agent", opts \\ [])

  def system(_role, opts) when is_list(opts) do
    Files.read("system.md")
  end

  @doc "Returns the stable, provider-independent system prompt."
  def compose(opts \\ []) when is_list(opts) do
    started_at = System.monotonic_time()
    prompt = opts |> cacheable_prefix() |> join_sections()

    :telemetry.execute(
      [:brood, :prompt, :compose],
      %{duration: System.monotonic_time() - started_at, bytes: byte_size(prompt)},
      %{}
    )

    prompt
  end

  @doc "Returns per-turn harness state as a structured, ephemeral context message."
  def runtime_context(opts \\ []) when is_list(opts) do
    body =
      [runtime_context_prompt(opts), volatile_suffix(opts)]
      |> join_sections()
      |> String.trim()

    "<runtime_context>\n" <> body <> "\n</runtime_context>"
  end

  @doc "Inserts ephemeral runtime state immediately before the current user turn."
  def inject_runtime_context(messages, opts \\ []) when is_list(messages) and is_list(opts) do
    trailing =
      messages
      |> Enum.reverse()
      |> Enum.take_while(&((&1[:role] || &1["role"]) == "user"))
      |> length()

    at = max(length(messages) - trailing, 0)
    {head, tail} = Enum.split(messages, at)
    head ++ [%{role: "user", text: runtime_context(opts)}] ++ tail
  end

  defp join_sections(parts) do
    parts
    |> List.flatten()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  # Everything before the runtime-context boundary is stable across turns and
  # cacheable by the provider. Nothing here may carry per-turn or per-agent live
  # state: any change to one of these sections invalidates the whole cached prefix.
  defp cacheable_prefix(opts) do
    [
      system(Keyword.get(opts, :role, "agent"), channel: Keyword.get(opts, :channel)),
      model_prompt(Keyword.get(opts, :model)),
      Files.read("api.md"),
      Files.read("todo.md"),
      Files.read("skills.md"),
      skills_prompt(skills_digest(opts), opts),
      Files.read("templates.md"),
      templates_prompt(templates_digest(opts)),
      Files.read("mcp.md"),
      mcp_prompt(mcp_digest(opts)),
      extensions_section(extensions_digest(opts)),
      channel_prompt(Keyword.get(opts, :channel)),
      global_instructions_prompt(opts),
      project_instructions_prompt(
        Keyword.get_lazy(opts, :project_root, fn ->
          Paths.agent_project_root(Keyword.get(opts, :agent_id))
        end)
      ),
      soul_prompt(Keyword.get(opts, :soul, "")),
      swarm_prompt(Keyword.get(opts, :channel))
    ]
  end

  # Per-turn state is rendered only by runtime_context/1 and travels as a late
  # user message. It must never be appended to compose/1's cacheable system text.
  defp volatile_suffix(opts) do
    [
      orchestrator_prompt(opts),
      todo_prompt(
        Keyword.get_lazy(opts, :todos, fn ->
          case Keyword.get(opts, :agent_id) do
            nil -> []
            agent_id -> Brood.Server.Todo.read(agent_id)
          end
        end)
      ),
      roster_prompt(roster_digest(opts), Keyword.get(opts, :agent_id))
    ]
  end

  defp model_prompt("gpt-5.6-sol"), do: Files.read("sol.md")
  defp model_prompt(_model), do: ""

  defp channel_prompt("telegram"), do: Files.read("telegram.md")
  defp channel_prompt(_channel), do: ""

  defp swarm_prompt(nil), do: Files.read("swarm.md")
  defp swarm_prompt(_channel), do: ""

  # Volatile provider and agent metadata belongs in the ephemeral runtime message,
  # never in compose/1's system prompt.
  defp runtime_context_prompt(opts) do
    provider = Keyword.get(opts, :provider, "unspecified")
    model = Keyword.get(opts, :model, "unspecified")

    name_line =
      case String.trim(Keyword.get(opts, :agent_name, "") || "") do
        "" -> "Agent name: unclaimed - claim one with Brood.identify/2"
        name -> "Agent name: #{name}"
      end

    scope_line =
      case Keyword.get(opts, :agent_id) do
        id when is_binary(id) ->
          if Brood.Server.AgentMetadata.load(id).allow_outside_workdir,
            do:
              "Outside working directory: preauthorized for the user's task; other safety checks still apply",
            else: "Outside working directory: not preauthorized"

        _ ->
          ""
      end

    mode_block =
      if orchestrator_mode?(opts), do: "\nMode: orchestrator", else: ""

    context_block =
      case context_line(Keyword.get(opts, :context)) do
        "" -> ""
        line -> "\n" <> line
      end

    """


    ## Runtime context

    Provider: #{provider}
    Model: #{model}
    #{name_line}#{mode_block}#{context_block}
    #{scope_line}
    """
  end

  defp orchestrator_prompt(opts) do
    if orchestrator_mode?(opts), do: Files.read("orchestrator.md"), else: ""
  end

  defp orchestrator_mode?(opts) do
    case Keyword.fetch(opts, :orchestrator) do
      {:ok, value} ->
        value == true

      :error ->
        case Keyword.get(opts, :agent_id) do
          id when is_binary(id) -> Brood.Server.AgentMetadata.load(id).orchestrator == true
          _ -> false
        end
    end
  end

  # The live context-window figure the terminal bar and Brood.context/0 already
  # report (see Conversation.context_report/1), so the agent sees how close it is
  # to the window limit and to automatic compaction before it starts a turn.
  defp context_line(nil), do: ""

  defp context_line(context) when is_map(context) do
    used = context[:used]
    limit = context[:limit]
    pct = context[:used_pct]

    cond do
      not (is_integer(used) and is_integer(limit) and limit > 0 and is_number(pct)) ->
        ""

      context[:compact_imminent] ->
        "Context: #{used} / #{limit} tokens (#{pct}% used) - compaction imminent"

      true ->
        "Context: #{used} / #{limit} tokens (#{pct}% used)"
    end
  end

  # The todo list is the agent's own live plan, authored through the todo_path
  # binding and projected to the terminal. Surface it back in the prompt so the
  # agent sees its exact current state each turn — otherwise TODO.md never
  # round-trips through the provider and a finished plan goes uncleared.
  defp todo_prompt([]), do: ""

  defp todo_prompt(todos) when is_list(todos) do
    lines = Enum.map_join(todos, "\n", &Brood.Server.Todo.render_line/1)

    """

    ## Current todo

    #{lines}
    """
  end

  @instruction_filenames ~w(AGENTS.md CLAUDE.md)

  # External user-level files from other harnesses (first non-empty wins):
  # Codex, OpenCode, Claude Code.
  defp external_global_instruction_roots(home, state_dir) do
    [
      Path.join(home, ".codex"),
      Path.join([home, ".config", "opencode"]),
      Path.join(home, ".claude")
    ]
    |> Enum.reject(&(&1 in [nil, ""] or &1 == state_dir))
    |> Enum.uniq()
  end

  # Layer Brood-native global instructions (state_dir/AGENTS.md) after the
  # first non-empty external harness file so adding Brood user rules extends
  # or overrides shared harness rules instead of silently erasing them.
  defp global_instructions_prompt(opts) do
    state_dir = Keyword.get_lazy(opts, :state_dir, &Paths.state_dir/0)
    home = Keyword.get_lazy(opts, :home_dir, &user_home_dir/0)

    external =
      Enum.find_value(external_global_instruction_roots(home, state_dir), fn dir ->
        case read_instruction_file(dir) do
          {filename, instructions} ->
            label = instruction_label(dir, filename, home)
            format_instructions("Global instructions", label, instructions)

          nil ->
            nil
        end
      end)

    native =
      if is_binary(state_dir) and state_dir != "" do
        case read_instruction_file(state_dir) do
          {filename, instructions} ->
            label = instruction_label(state_dir, filename, home)
            format_instructions("Global instructions", label, instructions)

          nil ->
            nil
        end
      end

    [external, native]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("")
  end

  defp project_instructions_prompt(project_root) do
    case read_instruction_file(project_root) do
      {filename, instructions} ->
        format_instructions("Project instructions", filename, instructions)

      nil ->
        ""
    end
  end

  defp read_instruction_file(dir) when is_binary(dir) and dir != "" do
    Enum.find_value(@instruction_filenames, fn filename ->
      case File.read(Path.join(dir, filename)) do
        {:ok, contents} ->
          case String.trim(contents) do
            "" -> nil
            instructions -> {filename, instructions}
          end

        {:error, _reason} ->
          nil
      end
    end)
  end

  defp read_instruction_file(_dir), do: nil

  defp format_instructions(heading, label, instructions) do
    body =
      if byte_size(instructions) > @max_instruction_chars do
        String.slice(instructions, 0, @max_instruction_chars) <>
          "\n[#{heading} truncated at #{@max_instruction_chars} chars]"
      else
        instructions
      end

    "\n\n## #{heading} (#{label})\n" <> body
  end

  defp instruction_label(dir, filename, home) do
    cond do
      is_binary(home) and home != "" and path_under?(dir, home) ->
        "~/" <> Path.join(Path.relative_to(dir, home), filename)

      true ->
        filename
    end
  end

  defp path_under?(path, parent) do
    path = Path.expand(path)
    parent = Path.expand(parent)
    path == parent or String.starts_with?(path, parent <> "/")
  end

  defp user_home_dir do
    cond do
      is_binary(h = System.get_env("HOME")) and h != "" -> h
      is_binary(h = System.get_env("USERPROFILE")) and h != "" -> h
      is_binary(h = System.user_home()) -> h
      true -> ""
    end
  end

  defp soul_prompt(soul) do
    case String.trim(soul) do
      empty when empty in ["", "# SOUL"] ->
        ""

      soul when byte_size(soul) > @max_soul_chars ->
        "\n\n## Agent SOUL\n" <>
          String.slice(soul, 0, @max_soul_chars) <>
          "\n[SOUL truncated at #{@max_soul_chars} chars - condense it by rewriting soul_path]"

      soul ->
        "\n\n## Agent SOUL\n" <> soul
    end
  end

  defp skills_digest(opts) do
    Keyword.get_lazy(opts, :skills, fn ->
      case Keyword.get(opts, :agent_id) do
        nil -> []
        agent_id -> Brood.Server.Skill.index_for(agent_id)
      end
    end)
  end

  defp templates_digest(opts) do
    Keyword.get_lazy(opts, :templates, fn ->
      Brood.Server.Template.index()
    end)
  end

  defp roster_digest(opts) do
    Keyword.get_lazy(opts, :agents, fn ->
      case Keyword.get(opts, :agent_id) do
        nil ->
          []

        _ ->
          project_root =
            Keyword.get_lazy(opts, :project_root, fn ->
              Paths.agent_project_root(Keyword.get(opts, :agent_id))
            end)

          live_named_roster(project_root)
      end
    end)
  end

  # Read the Agents inventory plus metadata. Do not call Agents.list/0 here:
  # compose runs inside the conversation process, and list snapshots every
  # live conversation — including this one — which deadlocks the turn.
  defp live_named_roster(project_root) do
    Brood.Server.Agents.inventory()
    |> Enum.map(fn {id, pid} -> roster_entry(id, pid) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.reject(& &1.archived)
    |> Enum.filter(&Brood.Server.Agents.same_project?(&1[:project_root], project_root))
    |> Enum.filter(&named_roster_entry?/1)
    |> Enum.sort_by(&roster_sort_key/1)
  end

  defp roster_entry(id, pid) do
    meta = Brood.Server.AgentMetadata.load(id)

    if meta[:deleted] == true do
      nil
    else
      %{
        id: id,
        name: meta.name,
        description: meta.description,
        status: live_status(id, pid),
        archived: meta.archived == true,
        pinned: meta.pinned == true,
        protected: meta[:protected] == true,
        project_root: meta[:project_root]
      }
    end
  end

  # Read the lock-free LiveStatus registry, never the peer's GenServer: this
  # runs inside a conversation turn and a call into another (or this)
  # conversation can deadlock. LiveStatus only trusts an entry stamped with
  # this exact live pid, so a crashed process's leftover row cannot lie.
  defp live_status(id, pid) do
    case current_pid(id, pid) do
      live when is_pid(live) -> trusted_status(id, live)
      _ -> "inactive"
    end
  end

  # The Agents inventory caches pids, but AgentWorker restarts a crashed
  # conversation independently. Prefer the registry's current pid (an ETS
  # read, never a call) so a replacement is not reported inactive.
  defp current_pid(id, cached) do
    case Registry.lookup(Brood.Server.AgentRegistry, id) do
      [{pid, _} | _] when is_pid(pid) -> pid
      _ -> cached
    end
  catch
    _, _ -> cached
  end

  defp trusted_status(id, pid) do
    cond do
      not Process.alive?(pid) -> "inactive"
      status = Brood.Server.LiveStatus.status(id, pid) -> status
      true -> "idle"
    end
  end

  defp named_roster_entry?(agent) do
    name = agent[:name]
    is_binary(name) and String.trim(name) != "" and name != agent[:id]
  end

  # Historical named conversations are not routing targets. The prompt
  # only lists lanes that are live, pinned, protected, or this agent.
  defp roster_keep?(agent, self_id) do
    agent[:id] == self_id or agent[:protected] == true or agent[:pinned] == true or
      agent[:status] in ["running", "compacting", "idle"]
  end

  defp roster_sort_key(agent), do: String.downcase(agent[:name] || "")

  defp mcp_digest(opts) do
    Keyword.get_lazy(opts, :mcp, fn ->
      Brood.Server.MCP.registry()
    end)
  catch
    :exit, _ -> []
  end

  defp extensions_digest(opts) do
    Keyword.get_lazy(opts, :extensions, fn ->
      project_root =
        Keyword.get_lazy(opts, :project_root, fn ->
          Paths.agent_project_root(Keyword.get(opts, :agent_id))
        end)

      Brood.Server.Extensions.digest(project_root: project_root)
    end)
  catch
    :exit, _ -> []
  end

  defp skills_prompt([], _opts), do: ""

  defp skills_prompt(skills, opts) do
    {shown, rest} = Enum.split(skills, @max_skill_entries)
    home = Keyword.get_lazy(opts, :home_dir, &user_home_dir/0)

    project_root =
      Keyword.get_lazy(opts, :project_root, fn ->
        Paths.agent_project_root(Keyword.get(opts, :agent_id))
      end)

    entries =
      Enum.map_join(shown, "\n", fn skill ->
        scope = if skill[:scope] == "project", do: " · project", else: ""

        path_part =
          case skill[:path] do
            path when is_binary(path) and path != "" ->
              " (" <> display_skill_path(path, skill[:scope], project_root, home) <> ")"

            _ ->
              ""
          end

        "- #{skill.name}: #{skill.description}#{scope}#{path_part}"
      end)

    more =
      if rest == [],
        do: "",
        else: "\n[and #{length(rest)} more skills via Brood.skills/0]"

    "\n\n## Skills registry\n" <> entries <> more
  end

  defp display_skill_path(path, "project", project_root, home) do
    cond do
      is_binary(project_root) and project_root != "" and path_under?(path, project_root) ->
        Path.relative_to(Path.expand(path), Path.expand(project_root))

      is_binary(home) and home != "" and path_under?(path, home) ->
        "~/" <> Path.relative_to(Path.expand(path), Path.expand(home))

      true ->
        path
    end
  end

  defp display_skill_path(path, _scope, _project_root, home) do
    if is_binary(home) and home != "" and path_under?(path, home) do
      "~/" <> Path.relative_to(Path.expand(path), Path.expand(home))
    else
      path
    end
  end

  defp templates_prompt([]), do: ""

  defp templates_prompt(templates) do
    shown =
      templates
      |> Enum.sort_by(fn t -> String.downcase(template_id(t)) end)
      |> Enum.take(@max_template_entries)

    rest = max(length(templates) - length(shown), 0)

    entries =
      Enum.map_join(shown, "\n", fn template ->
        id = template_id(template)
        desc = template_description(template)
        routing = template_routing_tag(template)
        "- #{id}#{routing}: #{desc}"
      end)

    more =
      if rest == 0,
        do: "",
        else: "\n[and #{rest} more templates in the registry directory]"

    "\n\n## Template registry\n" <> entries <> more
  end

  defp template_id(%{id: id}) when is_binary(id), do: sanitize_registry_text(id, 64)
  defp template_id(%{name: name}) when is_binary(name), do: sanitize_registry_text(name, 64)

  defp template_id(other) when is_map(other),
    do: sanitize_registry_text(to_string(other[:id] || other[:name] || ""), 64)

  defp template_id(_), do: ""

  defp template_description(%{description: desc}) when is_binary(desc),
    do: sanitize_registry_text(desc, 200)

  defp template_description(other) when is_map(other),
    do: sanitize_registry_text(to_string(other[:description] || ""), 200)

  defp template_description(_), do: ""

  defp sanitize_registry_text(text, max_len) when is_binary(text) do
    text
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, max_len)
  end

  defp template_routing_tag(template) when is_map(template) do
    provider = template_field(template, :provider)
    model = template_field(template, :model)
    effort = template_field(template, :effort)
    orchestrator? = template_bool(template, :orchestrator)

    model_spec =
      cond do
        provider != "" and model != "" -> "#{provider}/#{model}"
        model != "" -> model
        provider != "" -> provider
        true -> ""
      end

    parts =
      case {model_spec, effort} do
        {"", ""} -> []
        {spec, ""} -> [spec]
        {"", eff} -> ["effort: #{eff}"]
        {spec, eff} -> [spec, eff]
      end

    parts = if orchestrator?, do: ["orchestrator" | parts], else: parts

    case parts do
      [] -> ""
      _ -> " [" <> Enum.join(parts, " · ") <> "]"
    end
  end

  defp template_routing_tag(_), do: ""

  defp template_bool(template, key) do
    case Map.get(template, key) do
      val when is_boolean(val) -> val
      _ -> Map.get(template, Atom.to_string(key)) == true
    end
  end

  defp template_field(template, key) do
    case Map.get(template, key) || Map.get(template, Atom.to_string(key)) do
      val when is_binary(val) -> sanitize_registry_text(val, 128)
      _ -> ""
    end
  end

  defp roster_prompt(agents, self_id) do
    agents =
      agents
      |> Enum.filter(&named_roster_entry?/1)
      |> Enum.filter(&roster_keep?(&1, self_id))
      |> Enum.sort_by(&roster_sort_key/1)

    if agents == [] do
      ""
    else
      format_roster(agents, self_id)
    end
  end

  defp format_roster(agents, self_id) do
    shown = Enum.take(agents, @max_roster_entries)
    rest = max(length(agents) - length(shown), 0)

    entries =
      Enum.map_join(shown, "\n", fn agent ->
        name = agent[:name]
        status = agent[:status] || "unknown"
        desc = agent[:description] || ""
        id = agent[:id]
        you = if id == self_id, do: " · you", else: ""
        desc_part = if is_binary(desc) and String.trim(desc) != "", do: " — #{desc}", else: ""
        "- #{name} (#{status}#{you}): #{id}#{desc_part}"
      end)

    more =
      if rest == 0,
        do: "",
        else: "\n[and #{rest} more named agents via Brood.agents/0]"

    "\n\n## Named roster\n" <> entries <> more
  end

  defp mcp_prompt([]), do: ""

  defp mcp_prompt(servers) do
    entries =
      Enum.map_join(servers, "\n", fn server ->
        tools = server.tools |> Enum.take(@max_mcp_tools) |> Enum.join(", ")
        "- #{server.id} (#{server.status}): #{tools}"
      end)

    "\n\n## MCP servers\n" <> entries
  end

  defp extensions_section([]), do: ""

  defp extensions_section(extensions) when is_list(extensions) do
    [Files.read("extensions.md"), extensions_prompt(extensions)]
  end

  defp extensions_prompt(extensions) do
    shown = Enum.take(extensions, @max_extension_entries)
    rest = max(length(extensions) - length(shown), 0)

    entries =
      Enum.map_join(shown, "\n", fn ext ->
        mod_label =
          case ext[:module] do
            nil -> ""
            mod -> " (#{inspect(mod)})"
          end

        exports_part =
          case ext[:exports] do
            exports when is_list(exports) and exports != [] ->
              " [#{Enum.join(exports, ", ")}]"

            _ ->
              ""
          end

        scope = if ext[:scope] == :project, do: " · project", else: ""
        "- #{ext.name}#{mod_label}: #{ext.description}#{exports_part}#{scope}"
      end)

    more =
      if rest == 0,
        do: "",
        else: "\n[and #{rest} more extensions via Brood.extensions/0]"

    "\n\n## Extensions registry\n" <> entries <> more
  end
end
