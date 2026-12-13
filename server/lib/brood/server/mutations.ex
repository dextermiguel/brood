defmodule Brood.Server.Mutations do
  @moduledoc """
  Per-project SQLite index of file mutations attributed to the actor that
  produced them.

  Actor kinds are `agent`, `gateway`, `daemon`, and `mcp`. Query results are
  ordered by `ts_us` ascending.
  """

  use GenServer

  alias Brood.Server.Paths
  alias Exqlite.Sqlite3

  @registry Brood.Server.MutationRegistry
  @supervisor Brood.Server.MutationSupervisor
  @schema_version 1

  @schema """
  CREATE TABLE IF NOT EXISTS mutations (
    id INTEGER PRIMARY KEY,
    ts_us INTEGER NOT NULL,
    actor_kind TEXT NOT NULL,
    actor_id TEXT NOT NULL,
    parent_id TEXT,
    eval_id TEXT,
    path TEXT NOT NULL,
    op TEXT NOT NULL,
    old_path TEXT,
    lines_added INTEGER NOT NULL DEFAULT 0,
    lines_removed INTEGER NOT NULL DEFAULT 0,
    patch BLOB,
    worktree_root TEXT
  );
  CREATE INDEX IF NOT EXISTS idx_mutations_path_ts ON mutations (path, ts_us);
  CREATE INDEX IF NOT EXISTS idx_mutations_actor_ts ON mutations (actor_id, ts_us);
  """

  @select_columns """
  id, ts_us, actor_kind, actor_id, parent_id, eval_id, path, op,
  old_path, lines_added, lines_removed, patch, worktree_root
  """

  def start_link(opts) do
    project_root = Keyword.fetch!(opts, :project_root)
    name = Keyword.get(opts, :name, via(project_id(project_root)))
    GenServer.start_link(__MODULE__, project_root, name: name)
  end

  def child_spec(opts) do
    project_root = Keyword.fetch!(opts, :project_root)

    %{
      id: {__MODULE__, project_id(project_root)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient
    }
  end

  @doc """
  Start or return the store for `project_root`.

  The first call for a project creates and opens
  `state_dir/projects/<project_id>/mutations.db`. Later calls return the
  running pid.
  """
  def for_project(project_root) when is_binary(project_root) do
    id = project_id(project_root)

    case Registry.lookup(@registry, id) do
      [{pid, _}] -> pid
      [] -> start_store(project_root)
    end
  end

  @doc """
  Record a file mutation for `project_root`.

  `event` is a map with `actor_kind`, `actor_id`, `path`, and `op`. Actor
  kinds are `agent`, `gateway`, `daemon`, and `mcp`. Ops are `write`,
  `delete`, and `rename`. `ts_us` is filled by the store when absent.
  """
  def record(project_root, event) when is_binary(project_root) and is_map(event) do
    GenServer.call(for_project(project_root), {:record, event})
  end

  @doc """
  Record multiple file mutations for `project_root` in a single SQLite
  transaction.
  """
  def record_batch(_project_root, []), do: :ok

  def record_batch(project_root, events) when is_binary(project_root) and is_list(events) do
    GenServer.call(for_project(project_root), {:record_batch, events})
  end

  @doc """
  Mutation events for `path` in `project_root`, ordered by `ts_us` ascending.

  Actor kinds are `agent`, `gateway`, `daemon`, and `mcp`.
  """
  def attribution(project_root, path)
      when is_binary(project_root) and is_binary(path) do
    GenServer.call(for_project(project_root), {:attribution, path})
  end

  @doc """
  Mutation events for each of `paths` in `project_root`.

  Returns `%{path => [event, ...]}` with events ordered by `ts_us` ascending.
  Actor kinds are `agent`, `gateway`, `daemon`, and `mcp`.
  """
  def who_touched(project_root, paths)
      when is_binary(project_root) and is_list(paths) do
    GenServer.call(for_project(project_root), {:who_touched, paths})
  end

  @doc """
  Mutation events for `actor_id` with `ts_us >= since_ts_us`, ordered by
  `ts_us` ascending.

  Actor kinds are `agent`, `gateway`, `daemon`, and `mcp`.
  """
  def mutations_since(project_root, actor_id, since_ts_us)
      when is_binary(project_root) and is_binary(actor_id) and is_integer(since_ts_us) do
    GenServer.call(for_project(project_root), {:mutations_since, actor_id, since_ts_us})
  end

  @impl true
  def init(project_root) do
    path = db_path(project_root)
    File.mkdir_p!(Path.dirname(path))

    {:ok, conn} = Sqlite3.open(path)
    :ok = Sqlite3.execute(conn, "PRAGMA journal_mode=WAL")
    :ok = Sqlite3.execute(conn, "PRAGMA synchronous=NORMAL")
    :ok = Sqlite3.execute(conn, "PRAGMA foreign_keys=ON")

    {:ok, %{conn: conn, schema_ready?: user_version(conn) > 0}}
  end

  @impl true
  def terminate(_reason, %{conn: conn}) do
    Sqlite3.close(conn)
    :ok
  end

  @impl true
  def handle_call({:record, event}, _from, %{conn: conn} = state) do
    state = ensure_schema_state(state)
    insert_event(conn, event)
    {:reply, :ok, state}
  end

  def handle_call({:record_batch, []}, _from, state), do: {:reply, :ok, state}

  def handle_call({:record_batch, events}, _from, %{conn: conn} = state) do
    state = ensure_schema_state(state)
    insert_events_batch(conn, events)
    {:reply, :ok, state}
  end

  def handle_call({:attribution, path}, _from, %{conn: conn, schema_ready?: ready?} = state) do
    events =
      if ready? do
        query(
          conn,
          "SELECT #{@select_columns} FROM mutations WHERE path = ? ORDER BY ts_us ASC",
          [path]
        )
      else
        []
      end

    {:reply, events, state}
  end

  def handle_call({:who_touched, []}, _from, state), do: {:reply, %{}, state}

  def handle_call({:who_touched, paths}, _from, %{conn: conn, schema_ready?: ready?} = state) do
    events =
      if ready? do
        placeholders = Enum.map_join(paths, ", ", fn _ -> "?" end)

        query(
          conn,
          "SELECT #{@select_columns} FROM mutations WHERE path IN (#{placeholders}) ORDER BY ts_us ASC",
          paths
        )
      else
        []
      end

    {:reply, Enum.group_by(events, & &1.path), state}
  end

  def handle_call(
        {:mutations_since, actor_id, since_ts_us},
        _from,
        %{conn: conn, schema_ready?: ready?} = state
      ) do
    events =
      if ready? do
        query(
          conn,
          "SELECT #{@select_columns} FROM mutations WHERE actor_id = ? AND ts_us >= ? ORDER BY ts_us ASC",
          [actor_id, since_ts_us]
        )
      else
        []
      end

    {:reply, events, state}
  end

  defp start_store(project_root) do
    spec = {__MODULE__, project_root: project_root}

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp via(id), do: {:via, Registry, {@registry, id}}

  defp project_id(project_root) do
    :crypto.hash(:sha256, Paths.normalize_root(project_root))
    |> Base.encode16(case: :lower)
    |> String.slice(0, 12)
  end

  defp db_path(project_root) do
    Path.join([Paths.state_dir(), "projects", project_id(project_root), "mutations.db"])
  end

  defp ensure_schema_state(%{schema_ready?: true} = state), do: state

  defp ensure_schema_state(%{conn: conn} = state) do
    if user_version(conn) == 0 do
      :ok = Sqlite3.execute(conn, @schema)
      :ok = Sqlite3.execute(conn, "PRAGMA user_version = #{@schema_version}")
    end

    %{state | schema_ready?: true}
  end

  defp user_version(conn) do
    {:ok, stmt} = Sqlite3.prepare(conn, "PRAGMA user_version")
    {:ok, [[version]]} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    version
  end

  defp insert_event(conn, event) do
    ts_us = Map.get(event, :ts_us) || System.system_time(:microsecond)

    {:ok, stmt} =
      Sqlite3.prepare(conn, """
      INSERT INTO mutations (
        ts_us, actor_kind, actor_id, parent_id, eval_id, path, op,
        old_path, lines_added, lines_removed, patch, worktree_root
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """)

    :ok =
      Sqlite3.bind(stmt, [
        ts_us,
        Map.fetch!(event, :actor_kind),
        Map.fetch!(event, :actor_id),
        Map.get(event, :parent_id),
        Map.get(event, :eval_id),
        Map.fetch!(event, :path),
        Map.fetch!(event, :op),
        Map.get(event, :old_path),
        Map.get(event, :lines_added, 0),
        Map.get(event, :lines_removed, 0),
        blob(Map.get(event, :patch)),
        Map.get(event, :worktree_root)
      ])

    :done = Sqlite3.step(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
  end

  defp insert_events_batch(conn, events) do
    :ok = Sqlite3.execute(conn, "BEGIN IMMEDIATE")

    try do
      {:ok, stmt} =
        Sqlite3.prepare(conn, """
        INSERT INTO mutations (
          ts_us, actor_kind, actor_id, parent_id, eval_id, path, op,
          old_path, lines_added, lines_removed, patch, worktree_root
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)

      try do
        Enum.each(events, fn event ->
          ts_us = Map.get(event, :ts_us) || System.system_time(:microsecond)

          :ok =
            Sqlite3.bind(stmt, [
              ts_us,
              Map.fetch!(event, :actor_kind),
              Map.fetch!(event, :actor_id),
              Map.get(event, :parent_id),
              Map.get(event, :eval_id),
              Map.fetch!(event, :path),
              Map.fetch!(event, :op),
              Map.get(event, :old_path),
              Map.get(event, :lines_added, 0),
              Map.get(event, :lines_removed, 0),
              blob(Map.get(event, :patch)),
              Map.get(event, :worktree_root)
            ])

          :done = Sqlite3.step(conn, stmt)
          :ok = Sqlite3.reset(stmt)
        end)
      after
        _ = Sqlite3.release(conn, stmt)
      end

      :ok = Sqlite3.execute(conn, "COMMIT")
    rescue
      error ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        _ = Sqlite3.execute(conn, "ROLLBACK")
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp blob(nil), do: nil
  defp blob(value) when is_binary(value), do: {:blob, value}

  defp query(conn, sql, args) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)
    :ok = Sqlite3.bind(stmt, args)
    {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
    :ok = Sqlite3.release(conn, stmt)
    Enum.map(rows, &row_to_event/1)
  end

  defp row_to_event([
         id,
         ts_us,
         actor_kind,
         actor_id,
         parent_id,
         eval_id,
         path,
         op,
         old_path,
         lines_added,
         lines_removed,
         patch,
         worktree_root
       ]) do
    %{
      id: id,
      ts_us: ts_us,
      actor_kind: actor_kind,
      actor_id: actor_id,
      parent_id: parent_id,
      eval_id: eval_id,
      path: path,
      op: op,
      old_path: old_path,
      lines_added: lines_added,
      lines_removed: lines_removed,
      patch: patch,
      worktree_root: worktree_root
    }
  end
end
