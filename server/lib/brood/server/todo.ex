defmodule Brood.Server.Todo do
  @moduledoc """
  File-native todo list with a discrete authoring API and automatic tree coherence.

  Agents keep a plan in `agents/<id>/TODO.md` (the path is seeded into their
  REPL bindings as `todo_path`), and the harness parses the markdown checkboxes
  into structured items it projects into the terminal. The file stays the
  durable store and the terminal-rendered surface.

  Three states model a plan the way Claude Code's TodoWrite does:

    * `:pending`     — `- [ ] task`, not started
    * `:in_progress` — `- [~] task`, actively being worked (multiple items may run in parallel)
    * `:completed`   — `- [x] task`, finished

  Subtasks nest via 2-space indentation (`depth: 0..4`) or `children: [...]` in
  `write/2`. Parent/child state stays coherent automatically:

    * Completing a parent cascades `:completed` to all of its descendants.
    * Completing the last open child automatically completes its parent (recursively).
    * Starting a child marks `:pending` or `:completed` ancestors `:in_progress`.
    * Removing a parent removes its descendants too.
  """

  @max_items 50
  @max_depth 4

  @markers %{" " => :pending, "~" => :in_progress, "x" => :completed, "X" => :completed}
  @status_marker %{pending: " ", in_progress: "~", completed: "x"}

  # Task line: leading indent, bullet, checkbox with one of the state markers,
  # optional leading P0/P1/P2 priority token, then the task text.
  @task_re ~r/^([ \t]*)([-*]\s+\[)([ xX~])(\]\s+)(?:(P[0-2]):?\s+)?(.+)$/

  def path(agent_id), do: Path.join([root(), "agents", agent_id, "TODO.md"])

  @doc "Parses the agent's TODO.md into structured items. Missing file => []."
  def read(agent_id) do
    case File.read(path(agent_id)) do
      {:ok, contents} -> parse(contents)
      {:error, _} -> []
    end
  end

  @doc """
  Compact progress summary for a parsed todo list, or `nil` when empty.
  """
  def summary([]), do: nil

  def summary(items) when is_list(items) do
    total = length(items)
    completed = Enum.count(items, &(&1.status == :completed))
    in_progress = Enum.count(items, &(&1.status == :in_progress))
    pending = total - completed - in_progress

    %{
      total: total,
      completed: completed,
      in_progress: in_progress,
      pending: pending,
      open: total - completed
    }
  end

  def summary(_), do: nil

  @doc """
  Parses markdown into `[%{task, done, status, priority, depth}]`.

  `status` is `:pending | :in_progress | :completed`; `done` mirrors
  `status == :completed` for backward compatibility. `depth` is computed from
  leading indentation (`div(spaces, 2)`, tabs as 2 spaces, capped at 4).
  An optional leading `P0`/`P1`/`P2` token (colon optional) marks priority;
  anything else stays part of the task text.
  """
  def parse(contents) do
    contents
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(@task_re, line) do
        [_, leading, _open, mark, _close, priority, task] ->
          status = Map.fetch!(@markers, mark)

          [
            %{
              task: String.trim(task),
              done: status == :completed,
              status: status,
              priority: priority_or_nil(priority),
              depth: leading_depth(leading)
            }
          ]

        nil ->
          []
      end
    end)
    |> Enum.take(@max_items)
  end

  @doc "Renders one parsed item as a markdown checkbox line, e.g. `- [~] P0: fix auth loop`."
  def render_line(%{task: task} = todo) do
    mark = Map.get(@status_marker, status_of(todo), " ")
    priority = Map.get(todo, :priority)
    depth = normalize_depth(Map.get(todo, :depth, 0))
    indent = String.duplicate("  ", depth)
    prefix = if is_binary(priority) and priority != "", do: "#{priority}: ", else: ""
    "#{indent}- [#{mark}] #{prefix}#{task}"
  end

  def render_line(other), do: "- #{other}"

  # Prefer an explicit :status, fall back to the legacy :done boolean.
  defp status_of(%{status: status}) when status in [:pending, :in_progress, :completed],
    do: status

  defp status_of(%{done: true}), do: :completed
  defp status_of(_), do: :pending

  @doc """
  Appends a pending item to the agent's plan, creating the file when absent.

  `opts` accepts `:priority` (`"P0" | "P1" | "P2"`) and `:depth` (`0..4`).
  Returns `{:ok, items}`.
  """
  def add(agent_id, task, opts \\ []) when is_binary(task) do
    task = String.trim(task)

    if task == "" do
      {:error, :empty_task}
    else
      priority = normalize_priority(opts[:priority])
      depth = normalize_depth(opts[:depth])
      line = render_line(%{task: task, status: :pending, priority: priority, depth: depth})
      p = path(agent_id)
      File.mkdir_p!(Path.dirname(p))

      existing =
        case File.read(p) do
          {:ok, c} -> c
          {:error, _} -> ""
        end

      sep = if existing == "" or String.ends_with?(existing, "\n"), do: "", else: "\n"
      File.write!(p, existing <> sep <> line <> "\n")
      {:ok, read(agent_id)}
    end
  end

  defp find_by_text(items, task) do
    task = String.trim(task)
    down = String.downcase(task)

    Enum.find_index(items, fn item ->
      item_down = String.downcase(item.task)
      item_down == down or String.contains?(item_down, down) or String.contains?(down, item_down)
    end)
  end

  @doc """
  Marks the item at 1-based `index` or matching task text as `:in_progress`.

  Multiple items may be `:in_progress` concurrently (for parallel subagent
  tracks or a parent task with active subtasks). Starting a nested subtask also
  marks any `:pending` or `:completed` ancestor parent `:in_progress`.
  """
  def start(agent_id, index) when is_integer(index) do
    mutate_tasks(agent_id, index, fn tasks, idx ->
      tasks = put_task_status(tasks, idx, :in_progress)

      ancestors(tasks, idx)
      |> Enum.reduce(tasks, fn anc_idx, acc ->
        if Enum.at(acc, anc_idx).status != :in_progress do
          put_task_status(acc, anc_idx, :in_progress)
        else
          acc
        end
      end)
    end)
  end

  def start(agent_id, task) when is_binary(task) do
    items = read(agent_id)

    case find_by_text(items, task) do
      nil -> {:error, :not_found}
      index -> start(agent_id, index + 1)
    end
  end

  @doc """
  Marks the item at 1-based `index` or matching task text as `:completed`.

  Completing a parent cascades `:completed` to all of its descendants.
  Completing the last open child automatically completes its parent (recursively).
  Returns `{:ok, items}`.
  """
  def complete(agent_id, index) when is_integer(index) do
    mutate_tasks(agent_id, index, fn tasks, idx ->
      desc_indices = descendant_indices(tasks, idx)

      tasks =
        [idx | desc_indices]
        |> Enum.reduce(tasks, &put_task_status(&2, &1, :completed))

      auto_complete_ancestors(tasks, idx)
    end)
  end

  def complete(agent_id, task) when is_binary(task) do
    case find_by_text(read(agent_id), task) do
      nil -> {:error, :not_found}
      index -> complete(agent_id, index + 1)
    end
  end

  @doc """
  Removes the item at 1-based `index` or matching task text (and any nested
  descendants beneath it). Returns `{:ok, items}`.
  """
  def remove(agent_id, index) when is_integer(index) do
    mutate_tasks(agent_id, index, fn tasks, idx ->
      drop_set = MapSet.new([idx | descendant_indices(tasks, idx)])
      parent_idx = parent_index(tasks, idx)

      tasks =
        tasks
        |> Enum.with_index()
        |> Enum.map(fn {entry, i} ->
          if MapSet.member?(drop_set, i), do: Map.put(entry, :drop?, true), else: entry
        end)

      case parent_idx do
        nil -> tasks
        p -> maybe_auto_complete_surviving_ancestors(tasks, p)
      end
    end)
  end

  def remove(agent_id, task) when is_binary(task) do
    case find_by_text(read(agent_id), task) do
      nil -> {:error, :not_found}
      index -> remove(agent_id, index + 1)
    end
  end

  @doc "Clears the agent's TODO.md plan. Returns `{:ok, []}`."
  def clear(agent_id) do
    p = path(agent_id)
    if File.regular?(p), do: File.write!(p, "")
    {:ok, []}
  end

  @doc """
  Replaces the whole plan from a structured list, the way TodoWrite authors one.

  Each item may be a string (pending) or a map with `:task`, optional `:status`
  (`:pending | :in_progress | :completed`), optional `:priority`, optional
  `:depth`, and optional `:children` (recursively flattened at `depth + 1`).
  Parent/child statuses are reconciled automatically. Returns `{:ok, items}`.
  """
  def write(agent_id, items) when is_list(items) do
    case flatten_items(items, 0) do
      {:ok, normalized} ->
        reconciled = reconcile_tree(normalized)
        body = Enum.map_join(reconciled, "\n", &render_line/1)
        p = path(agent_id)
        File.mkdir_p!(Path.dirname(p))
        File.write!(p, if(body == "", do: "", else: body <> "\n"))
        {:ok, read(agent_id)}

      :error ->
        {:error, :invalid_item}
    end
  end

  # --- live staleness nudge -----------------------------------------------

  # A turn touching at least this many settled tool calls counts as work-heavy:
  # enough real work that an untouched plan with open items is very likely stale.
  @stale_min_tool_calls 3

  @doc "Minimum settled tool calls in a turn for it to count as work-heavy."
  def stale_min_tool_calls, do: @stale_min_tool_calls

  @doc """
  True when the plan looks stale after a work-heavy turn: it still has an
  unfinished item, it went untouched across the turn, and the turn did real
  work. This is the trigger for the live nudge; the nudge body itself is routed
  through `Brood.Server.Reminder` at the message layer, never persisted.

  `before` and `after_` are parsed item lists (turn start / turn end);
  `tool_calls` is the count of settled tool calls in the turn.
  """
  def stale?(before, after_, tool_calls)
      when is_list(before) and is_list(after_) and is_integer(tool_calls) do
    tool_calls >= @stale_min_tool_calls and before == after_ and
      Enum.any?(after_, &(&1.status != :completed))
  end

  @doc "Body for the live staleness nudge. `Brood.Server.Reminder` wraps and delivers it."
  def stale_nudge_body do
    """
    Your plan has unfinished items but you did not touch it this turn. Keep it
    honest with the discrete moves, not a full rewrite: mark the current step
    in_progress before you work it (Brood.todo_start/1), and complete it the
    moment it is done (Brood.todo_complete/1) — do not batch completions to the
    end. Never mark a step complete while its work is only partial or its tests
    are failing.
    """
    |> String.trim()
  end

  # --- internal tree-coherent file mutation -------------------------------

  # Parses TODO.md into line records while preserving non-task lines verbatim,
  # runs `transform.(tasks, zero_based_idx)` over the parsed task entries, and
  # re-renders only modified/dropped task lines back to disk.
  defp mutate_tasks(agent_id, index, transform) when is_integer(index) and index >= 1 do
    p = path(agent_id)

    case File.read(p) do
      {:ok, contents} ->
        lines = String.split(contents, "\n")

        {tagged_lines, tasks_rev} =
          Enum.reduce(lines, {[], []}, fn line, {l_acc, t_acc} ->
            case Regex.run(@task_re, line) do
              nil ->
                {[{:raw, line} | l_acc], t_acc}

              [_, leading, open, mark, close, priority, task] ->
                t_idx = length(t_acc)

                entry = %{
                  leading: leading,
                  open: open,
                  close: close,
                  priority: priority,
                  task: task,
                  depth: leading_depth(leading),
                  status: Map.fetch!(@markers, mark),
                  changed?: false,
                  drop?: false,
                  original: line
                }

                {[{:task, t_idx} | l_acc], [entry | t_acc]}
            end
          end)

        tasks = Enum.reverse(tasks_rev)
        target_idx = index - 1

        if target_idx < length(tasks) do
          updated = transform.(tasks, target_idx)
          by_idx = updated |> Enum.with_index() |> Map.new(fn {e, i} -> {i, e} end)

          rendered_lines =
            tagged_lines
            |> Enum.reverse()
            |> Enum.flat_map(fn
              {:raw, line} ->
                [line]

              {:task, t_idx} ->
                entry = Map.fetch!(by_idx, t_idx)

                cond do
                  entry.drop? -> []
                  entry.changed? -> [render_mutated_line(entry)]
                  true -> [entry.original]
                end
            end)

          File.write!(p, Enum.join(rendered_lines, "\n"))
          {:ok, read(agent_id)}
        else
          {:error, :not_found}
        end

      {:error, _} ->
        {:error, :not_found}
    end
  end

  defp mutate_tasks(_agent_id, _index, _transform), do: {:error, :not_found}

  defp render_mutated_line(entry) do
    marker = Map.fetch!(@status_marker, entry.status)

    prefix =
      if is_binary(entry.priority) and entry.priority != "", do: "#{entry.priority}: ", else: ""

    "#{entry.leading}#{entry.open}#{marker}#{entry.close}#{prefix}#{entry.task}"
  end

  defp put_task_status(tasks, idx, status) do
    List.update_at(tasks, idx, fn entry ->
      if entry.status == status do
        entry
      else
        %{entry | status: status, changed?: true}
      end
    end)
  end

  # All consecutive task indices after `idx` with depth > tasks[idx].depth.
  defp descendant_indices(tasks, idx) do
    base_depth = Enum.at(tasks, idx).depth

    tasks
    |> Enum.with_index()
    |> Enum.drop(idx + 1)
    |> Enum.take_while(fn {entry, _i} -> entry.depth > base_depth end)
    |> Enum.map(&elem(&1, 1))
  end

  # Nearest preceding task with strictly smaller depth, or nil for top-level.
  defp parent_index(tasks, idx) do
    depth = Enum.at(tasks, idx).depth

    if depth == 0 do
      nil
    else
      tasks
      |> Enum.with_index()
      |> Enum.take(idx)
      |> Enum.reverse()
      |> Enum.find_value(fn {entry, i} -> if entry.depth < depth, do: i end)
    end
  end

  # Ancestor indices from immediate parent up to root.
  defp ancestors(tasks, idx), do: do_ancestors(tasks, idx, [])

  defp do_ancestors(tasks, idx, acc) do
    case parent_index(tasks, idx) do
      nil -> Enum.reverse(acc)
      p -> do_ancestors(tasks, p, [p | acc])
    end
  end

  defp auto_complete_ancestors(tasks, idx) do
    Enum.reduce(ancestors(tasks, idx), tasks, fn anc_idx, acc ->
      descs = descendant_indices(acc, anc_idx)

      if descs != [] and Enum.all?(descs, &(Enum.at(acc, &1).status == :completed)) do
        put_task_status(acc, anc_idx, :completed)
      else
        acc
      end
    end)
  end

  defp maybe_auto_complete_surviving_ancestors(tasks, anc_idx) do
    [anc_idx | ancestors(tasks, anc_idx)]
    |> Enum.reduce(tasks, fn p_idx, acc ->
      surviving_descs =
        descendant_indices(acc, p_idx)
        |> Enum.reject(&Enum.at(acc, &1).drop?)

      if surviving_descs != [] and
           Enum.all?(surviving_descs, &(Enum.at(acc, &1).status == :completed)) do
        put_task_status(acc, p_idx, :completed)
      else
        acc
      end
    end)
  end

  # Reconcile parent/child statuses on whole-plan write/2:
  # 1. A :completed parent cascades :completed to its descendants.
  # 2. Any parent with descendants where all descendants are :completed becomes :completed.
  # 3. Any :pending parent with an :in_progress descendant becomes :in_progress.
  defp reconcile_tree([]), do: []

  defp reconcile_tree(items) do
    # Pass 1: downward cascade from completed parents
    items =
      Enum.reduce(0..(length(items) - 1), items, fn idx, acc ->
        if Enum.at(acc, idx).status == :completed do
          Enum.reduce(descendant_indices(acc, idx), acc, fn d_idx, inner ->
            List.update_at(inner, d_idx, &%{&1 | status: :completed})
          end)
        else
          acc
        end
      end)

    # Pass 2: bottom-up parent reconciliation
    Enum.reduce((length(items) - 1)..0//-1, items, fn idx, acc ->
      descs = descendant_indices(acc, idx)

      cond do
        descs == [] ->
          acc

        Enum.all?(descs, &(Enum.at(acc, &1).status == :completed)) ->
          List.update_at(acc, idx, &%{&1 | status: :completed})

        Enum.at(acc, idx).status == :pending and
            Enum.any?(descs, &(Enum.at(acc, &1).status == :in_progress)) ->
          List.update_at(acc, idx, &%{&1 | status: :in_progress})

        true ->
          acc
      end
    end)
  end

  defp flatten_items(items, default_depth) when is_list(items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case normalize_item_tree(item, default_depth) do
        {:ok, flattened} -> {:cont, {:ok, acc ++ flattened}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp flatten_items(_, _), do: :error

  defp normalize_item_tree(task, default_depth) when is_binary(task) do
    task = String.trim(task)

    if task == "",
      do: :error,
      else:
        {:ok,
         [%{task: task, status: :pending, priority: nil, depth: normalize_depth(default_depth)}]}
  end

  defp normalize_item_tree(%{task: task} = item, default_depth) when is_binary(task) do
    task = String.trim(task)

    status =
      case Map.get(item, :status, :pending) do
        s when s in [:pending, :in_progress, :completed] -> s
        _ -> :pending
      end

    depth = normalize_depth(Map.get(item, :depth, default_depth))
    children = Map.get(item, :children, [])

    with true <- task != "",
         {:ok, child_items} <- flatten_items(children, depth + 1) do
      entry = %{
        task: task,
        status: status,
        priority: normalize_priority(Map.get(item, :priority)),
        depth: depth
      }

      {:ok, [entry | child_items]}
    else
      _ -> :error
    end
  end

  defp normalize_item_tree(_, _), do: :error

  defp leading_depth(leading) do
    spaces =
      leading
      |> String.replace("\t", "  ")
      |> String.length()

    normalize_depth(div(spaces, 2))
  end

  defp normalize_depth(depth) when is_integer(depth) and depth > 0, do: min(depth, @max_depth)
  defp normalize_depth(_), do: 0

  defp normalize_priority(p) when p in ["P0", "P1", "P2"], do: p
  defp normalize_priority(_), do: nil

  defp priority_or_nil(""), do: nil
  defp priority_or_nil(priority), do: priority

  defp root, do: Brood.Server.Paths.state_dir()
end
