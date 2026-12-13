defmodule Brood.Server.Update do
  @moduledoc """
  Self-update orchestration for the packaged terminal + supervised server.

  Given an update request (`%{"channel" => ..}` or `%{"version" => ..}`), it:

    1. resolves the target version from the channel's remote `VERSION` file
       (or the pinned version) and compares it to the running release version;
    2. downloads `brood-<platform>.zip` (the whole terminal binary with the
       server embedded) and `SHA256SUMS` from the channel prefix;
    3. verifies the checksum BEFORE any file is put in place (fail closed);
    4. atomically replaces every on-disk copy of the terminal it can name —
       the requesting terminal's own `terminal_path` (the binary the user's
       `brood` resolves to) and `BROOD_CLIENT_EXECUTABLE` (whichever binary
       launched this daemon) — records what landed where in
       `update-installed.json` and announces it to live sessions, then
       writes `update-pending.json` as the commit point;
    5. emits protocol events, drains in-flight work, and performs a full
       clean shutdown (exit 0) so the terminal relaunches the daemon from
       the replaced on-disk binary, picking up the new embedded server.

  Every side effect is behind an injectable option so tests never touch live
  state or stop the runtime.
  """

  alias Brood.Server.Paths

  import Bitwise

  @default_base_url "https://broodagent.com"
  @drain_grace_ms 60_000
  @drain_poll_ms 500

  @doc """
  Run one update attempt, emitting protocol event maps through `emit`.

  Options (all injectable for tests; defaults may also be provided app-wide
  via `config :brood_server, :update_opts`):

    * `:fetch` — `fn url -> {:ok, binary} | {:error, reason} end`
    * `:state_dir` — defaults to `Paths.state_dir/0`
    * `:client_executable` — defaults to `BROOD_CLIENT_EXECUTABLE`; replaced
      alongside the request's `terminal_path` when the two are distinct files
    * `:current_version` — defaults to the release vsn (`"v" <> vsn`)
    * `:platform` — defaults to host detection (e.g. `"darwin-arm64"`)
    * `:base_url` — defaults to `BROOD_BASE_URL` or the public bucket URL
    * `:drain` — 0-arity drain function (bounded wait for idle agents)
    * `:restart` — 0-arity restart callback; production default is a full
      clean shutdown of the OS process (exit status 0) so the supervisor
      exits and the terminal relaunches the replaced on-disk binary
  """
  def run(request, emit, opts \\ []) when is_function(emit, 1) do
    opts = Keyword.merge(Application.get_env(:brood_server, :update_opts, []), opts)
    emit.(progress("check"))

    with {:ok, target} <- resolve_target(request, opts),
         :changed <- gate(current_version(opts), target.version),
         {:ok, staged} <- download_verify_stage(request, target, emit, opts) do
      emit.(%{
        event: "update_staged",
        server_version: staged.version,
        terminal_version: staged.version
      })

      emit.(progress("drain"))
      drain(opts)

      try do
        _ = Brood.Server.Agents.prepare_restart()
      catch
        :exit, _ -> :ok
      end

      emit.(progress("restart"))
      restart(opts)
      {:ok, :staged}
    else
      :current ->
        emit.(%{event: "update_current", version: current_version(opts)})
        {:ok, :current}

      {:error, reason} ->
        emit.(%{event: "update_failed", reason: to_string(reason)})
        {:error, reason}
    end
  end

  # --- target resolution ---------------------------------------------------

  defp resolve_target(request, opts) do
    base = base_url(opts)

    case request do
      %{"version" => version} when is_binary(version) and version != "" ->
        {:ok, %{version: String.trim(version), prefix: "releases/#{String.trim(version)}"}}

      _ ->
        channel = channel(request)

        with {:ok, body} <- fetch("#{base}/#{channel}/VERSION", opts) do
          case String.trim(body) do
            "" -> {:error, "empty remote VERSION for channel #{channel}"}
            version -> {:ok, %{version: version, prefix: channel}}
          end
        end
    end
  end

  defp channel(%{"channel" => channel}) when is_binary(channel) and channel != "" do
    # Prefixes are URL path segments; refuse traversal rather than fetch junk.
    if channel =~ ~r{\A[A-Za-z0-9._-]+\z}, do: channel, else: "latest"
  end

  defp channel(_), do: "latest"

  # Plain string inequality gate for now (contract): any difference updates.
  defp gate(current, target) when current == target, do: :current
  defp gate(_current, _target), do: :changed

  @doc "Fetches the version currently published on the `latest` channel."
  def remote_version(opts \\ []) do
    with {:ok, body} <- fetch("#{base_url(opts)}/latest/VERSION", opts) do
      case String.trim(body) do
        "" -> {:error, "empty remote VERSION"}
        version -> {:ok, version}
      end
    end
  end

  def current_version(opts \\ []) do
    Keyword.get_lazy(opts, :current_version, fn ->
      "v" <> to_string(Application.spec(:brood_server, :vsn) || "0.0.0")
    end)
  end

  # --- download / verify / stage (fail closed) -----------------------------

  defp download_verify_stage(request, target, emit, opts) do
    base = base_url(opts)
    platform = platform(opts)
    terminal_zip_name = "brood-#{platform}.zip"

    with {:ok, targets} <- replacement_targets(request, opts),
         emit.(progress("download", terminal_zip_name)),
         {:ok, terminal_zip} <- fetch("#{base}/#{target.prefix}/#{terminal_zip_name}", opts),
         {:ok, sums_body} <- fetch("#{base}/#{target.prefix}/SHA256SUMS", opts),
         emit.(progress("verify")),
         sums = parse_sums(sums_body),
         :ok <- verify(sums, terminal_zip_name, terminal_zip),
         {:ok, terminal_bin} <- unzip_single(terminal_zip, "brood-#{platform}"),
         emit.(progress("stage")),
         :ok <- stage(target.version, terminal_bin, targets, auto_restart?(request), opts) do
      {:ok, %{version: target.version}}
    end
  end

  # Every on-disk copy of the terminal this daemon can name has to end up on
  # the new version. `BROOD_CLIENT_EXECUTABLE` is only whichever binary
  # launched this daemon — captured once, and a daemon outlives many terminal
  # sessions, so it can name a location the user no longer runs. The request's
  # `terminal_path` is the binary the asking terminal is running from, i.e.
  # the one on the user's PATH. Replacing only the former is how an update
  # reports success while `brood --version` stays behind.
  defp replacement_targets(request, opts) do
    with {:ok, launcher} <- client_executable(opts),
         {:ok, requested} <- requested_terminal(request) do
      installed = requested || launcher
      {:ok, %{installed: installed, paths: distinct_files([installed, launcher])}}
    end
  end

  defp requested_terminal(request) do
    case Map.get(request, "terminal_path") do
      path when is_binary(path) and path != "" ->
        cond do
          Path.type(path) != :absolute -> {:error, "terminal path #{path} is not absolute"}
          not File.regular?(path) -> {:error, "terminal executable not found at #{path}"}
          true -> {:ok, Path.expand(path)}
        end

      _ ->
        {:ok, nil}
    end
  end

  # Two names can be the same file (a PATH symlink, a hard link). Deduplicate
  # by device+inode so a second replacement cannot undo the first.
  defp distinct_files(paths) do
    paths
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
    |> Enum.uniq_by(&file_identity/1)
  end

  defp file_identity(path) do
    case File.stat(path) do
      {:ok, %{inode: inode, major_device: device}} when inode > 0 -> {device, inode}
      _ -> path
    end
  end

  defp client_executable(opts) do
    case Keyword.get(opts, :client_executable, System.get_env("BROOD_CLIENT_EXECUTABLE")) do
      path when is_binary(path) and path != "" ->
        if File.regular?(path),
          do: {:ok, path},
          else: {:error, "terminal executable not found at #{path}"}

      _ ->
        {:error, "BROOD_CLIENT_EXECUTABLE is not set; cannot stage terminal update"}
    end
  end

  defp parse_sums(body) do
    for line <- String.split(body, "\n", trim: true),
        parts = String.split(line, "  ", parts: 2),
        match?([_, _], parts),
        [sha, name] = parts,
        into: %{} do
      {String.trim(name), String.downcase(String.trim(sha))}
    end
  end

  defp verify(sums, name, binary) do
    actual = :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

    case Map.fetch(sums, name) do
      {:ok, ^actual} -> :ok
      {:ok, _other} -> {:error, "checksum mismatch for #{name}"}
      :error -> {:error, "no checksum entry for #{name}"}
    end
  end

  defp unzip_single(zip_binary, expected_name) do
    case :zip.extract(zip_binary, [:memory]) do
      {:ok, entries} ->
        entries
        |> Enum.find(fn {name, _bin} -> Path.basename(to_string(name)) == expected_name end)
        |> case do
          {_name, bin} -> {:ok, bin}
          nil -> {:error, "#{expected_name} missing from downloaded archive"}
        end

      {:error, reason} ->
        {:error, "could not unzip #{expected_name}: #{inspect(reason)}"}
    end
  end

  # The checksum is verified before this point; from here on we only place
  # verified bytes. The atomic terminal rename is the commit point; the
  # pending marker is written after so it never describes an unstaged binary.
  defp auto_restart?(request), do: Map.get(request, "restart_terminals") == true

  defp stage(version, terminal_bin, targets, auto_restart?, opts) do
    state_dir = Keyword.get_lazy(opts, :state_dir, &Paths.state_dir/0)

    record = %{
      terminal_version: version,
      terminal_paths: Enum.map(targets.paths, &Path.expand/1),
      auto_restart: auto_restart?,
      installed_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    with :ok <- replace_executables(targets.paths, terminal_bin),
         :ok <- write_installed_record(state_dir, record),
         :ok <- write_update_pending(state_dir, version, targets.installed) do
      announce_installed(record, opts)
      :ok
    end
  end

  # The installed terminal comes first: it is the copy the user invokes, so a
  # partial failure never leaves PATH stale while some other copy moved on.
  # Any failure aborts before the pending marker, so the terminal sees
  # `update_failed` instead of a success it cannot honor.
  defp replace_executables(paths, contents) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      case replace_executable(path, contents) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, "could not replace terminal at #{path}: #{reason}"}}
      end
    end)
  end

  defp atomic_write(path, contents, mode) do
    temp = path <> ".tmp-#{System.unique_integer([:positive])}"

    with :ok <- write_step(File.write(temp, contents), temp, "write"),
         :ok <- write_step(File.chmod(temp, mode), temp, "chmod"),
         :ok <- write_step(File.rename(temp, path), temp, "rename") do
      :ok
    end
  end

  # Temp file lives in the executable's own directory so the rename is atomic
  # on the same filesystem; the running terminal keeps its old inode.
  defp replace_executable(path, contents) do
    mode =
      case File.stat(path) do
        {:ok, %{mode: mode}} -> mode |> band(0o7777) |> bor(0o700)
        _ -> 0o755
      end

    atomic_write(path, contents, mode)
  end

  defp write_step(:ok, _temp, _step), do: :ok

  defp write_step({:error, reason}, temp, step) do
    File.rm(temp)
    {:error, "could not #{step} #{temp}: #{inspect(reason)}"}
  end

  @installed_record_file "update-installed.json"
  @auto_restart_ttl_seconds 10 * 60

  @doc """
  What the last successful self-update actually installed, or `nil`.

  The record is a file in the state dir, so it outlives the daemon's own
  update restart — which is the point: a session that reconnects afterwards
  has to learn that the binary under its feet was replaced, and which paths
  were replaced. Returns `%{terminal_version: binary, terminal_paths:
  [binary]}`; a missing, unreadable or malformed file reads as "nothing was
  installed" rather than raising, since this sits on the handshake path.
  """
  def installed_record(opts \\ []) do
    state_dir = Keyword.get_lazy(opts, :state_dir, &Paths.state_dir/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, contents} <- File.read(installed_record_path(state_dir)),
         {:ok, decoded} <- Jason.decode(contents) do
      decode_installed_record(decoded, now)
    else
      _ -> nil
    end
  end

  def installed_record_path(state_dir), do: Path.join(state_dir, @installed_record_file)

  defp decode_installed_record(
         %{"terminal_version" => version, "terminal_paths" => paths} = decoded,
         now
       )
       when is_binary(version) and version != "" and is_list(paths) do
    case Enum.filter(paths, &(is_binary(&1) and &1 != "")) do
      [] ->
        nil

      paths ->
        installed_at =
          case Map.get(decoded, "installed_at") do
            ts when is_binary(ts) and ts != "" -> ts
            _ -> nil
          end

        record = %{terminal_version: version, terminal_paths: paths}
        record = if installed_at, do: Map.put(record, :installed_at, installed_at), else: record

        case Map.get(decoded, "auto_restart") do
          true ->
            Map.put(record, :auto_restart, recent_install?(installed_at, now))

          false ->
            Map.put(record, :auto_restart, false)

          _ ->
            record
        end
    end
  end

  defp decode_installed_record(_, _now), do: nil

  defp recent_install?(ts, now) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, installed_at, _offset} ->
        age = DateTime.diff(now, installed_at, :second)
        age >= -60 and age <= @auto_restart_ttl_seconds

      _ ->
        false
    end
  end

  defp recent_install?(_, _now), do: false

  defp write_installed_record(state_dir, record) do
    atomic_write(installed_record_path(state_dir), Jason.encode!(record) <> "\n", 0o600)
  end

  # Sessions already connected never see the ready payload again on their own,
  # so they would learn about the replacement only by reconnecting.
  # Broadcasting the same record as an event is what lets an open terminal
  # offer the restart the moment the new bytes land.
  defp announce_installed(record, opts) do
    broadcast = Keyword.get(opts, :broadcast, &Brood.Server.Agents.broadcast/1)
    broadcast.(%{event: "terminal_installed", terminal_installed: record})
    :ok
  catch
    _, _ -> :ok
  end

  defp write_update_pending(state_dir, version, client_executable) do
    payload =
      Jason.encode!(%{
        terminal_version: version,
        terminal_path: Path.expand(client_executable),
        staged_at: DateTime.utc_now() |> DateTime.to_iso8601()
      })

    atomic_write(Path.join(state_dir, "update-pending.json"), payload <> "\n", 0o600)
  end

  # --- drain / restart -----------------------------------------------------

  # Bounded drain: in-flight tool evaluations checkpoint their REPL state as
  # each evaluation settles, so "no agent is running" means checkpoints are
  # durable. The restart proceeds regardless once the grace period passes.
  defp drain(opts) do
    case Keyword.get(opts, :drain) do
      fun when is_function(fun, 0) ->
        fun.()

      _ ->
        wait_for_idle(System.monotonic_time(:millisecond) + @drain_grace_ms)
    end
  end

  defp wait_for_idle(deadline) do
    busy? =
      try do
        Brood.Server.Agents.list()
        |> Enum.any?(&(Map.get(&1, :status) == "running"))
      catch
        _, _ -> false
      end

    if busy? and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(@drain_poll_ms)
      wait_for_idle(deadline)
    else
      :ok
    end
  end

  # Full clean shutdown (exit 0): a supervised-relaunch exit code would make
  # the OLD supervisor relaunch its OLD embedded server. Only a complete
  # supervisor exit, followed by the terminal relaunching the daemon from the
  # replaced on-disk binary, picks up the new embedded server.
  defp restart(opts) do
    case Keyword.get(opts, :restart) do
      fun when is_function(fun, 0) -> fun.()
      _ -> System.stop(0)
    end
  end

  # --- helpers -------------------------------------------------------------

  defp progress(stage, detail \\ "") do
    %{event: "update_progress", stage: stage, detail: detail}
  end

  defp base_url(opts) do
    Keyword.get_lazy(opts, :base_url, fn ->
      case System.get_env("BROOD_BASE_URL") do
        url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
        _ -> @default_base_url
      end
    end)
  end

  defp platform(opts) do
    Keyword.get_lazy(opts, :platform, fn ->
      os =
        case :os.type() do
          {:unix, :darwin} -> "darwin"
          _ -> "linux"
        end

      arch = :erlang.system_info(:system_architecture) |> to_string()

      cpu =
        if String.starts_with?(arch, "aarch64") or String.starts_with?(arch, "arm"),
          do: "arm64",
          else: "amd64"

      "#{os}-#{cpu}"
    end)
  end

  defp fetch(url, opts) do
    case Keyword.get(opts, :fetch) do
      fun when is_function(fun, 1) ->
        fun.(url)

      _ ->
        case Req.get(url: url, decode_body: false, receive_timeout: 120_000) do
          {:ok, %{status: status, body: body}} when status in 200..299 and is_binary(body) ->
            {:ok, body}

          {:ok, %{status: status}} ->
            {:error, "HTTP #{status} fetching #{url}"}

          {:error, reason} when is_exception(reason) ->
            {:error, Exception.message(reason)}

          {:error, reason} ->
            {:error, inspect(reason)}
        end
    end
  end
end
