defmodule Brood.Server.CommandSandbox do
  @moduledoc false

  # Brood.sh runs as a child OS tree. Eval is in the daemon BEAM, so File.write
  # wrapping cannot see mix test clobbering ~/.codex. bwrap can: bind / writable,
  # then remount existing credential homes read-only. Missing homes are left
  # alone — creating the mount point would mkdir them on the host.
  #
  # The daemon itself is not wrapped. Token refresh still writes the real file.

  require Logger

  @probe_key {__MODULE__, :probe}
  @warn_key {__MODULE__, :warned}
  @ssh_warn_key {__MODULE__, :ssh_config_warned}

  def wrap(executable, args) when is_binary(executable) and is_list(args) do
    case mode() do
      :off ->
        {executable, args}

      mode ->
        case bwrap() do
          nil ->
            if mode == :required do
              raise "Brood.sh requires bwrap on PATH"
            end

            warn_missing()
            {executable, args}

          path ->
            {path, bwrap_args(executable, args)}
        end
    end
  end

  def available?, do: is_binary(bwrap())

  def write_denylist do
    home = home()

    [
      Path.join(home, ".codex"),
      env_dir("CODEX_HOME"),
      Path.join(home, ".ssh"),
      Path.join(home, ".gnupg"),
      Path.join(home, ".aws"),
      Path.join(home, ".config/gh"),
      Path.join(home, ".grok"),
      env_dir("GROK_HOME"),
      Path.join(home, ".claude"),
      env_dir("CLAUDE_CONFIG_DIR"),
      Path.join(home, ".config/muse"),
      env_dir("MUSE_AUTH_PATH"),
      Path.join(home, ".gemini"),
      Path.join(Brood.Server.Paths.state_dir(), "auth.json")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
    |> Enum.filter(&exists?/1)
  end

  defp bwrap_args(executable, args) do
    binds =
      Enum.flat_map(write_denylist(), fn path ->
        ["--ro-bind", path, path]
      end)

    ["--die-with-parent", "--bind", "/", "/", "--dev-bind", "/dev", "/dev"] ++
      binds ++ ssh_config_binds() ++ ["--", executable | args]
  end

  # Unprivileged bwrap can only map the caller's uid, so root's files look like
  # nobody's inside it. ssh refuses an included config file unless root or the
  # caller owns it, so mount a caller-owned copy over the system directory.
  #
  # The copies' parent is mounted read-only as well: a command that could edit
  # them could plant a ProxyCommand for every later ssh, which is what the
  # read-only ~/.ssh mount prevents.
  defp ssh_config_binds do
    source = Application.get_env(:brood_server, :ssh_config_dir, "/etc/ssh/ssh_config.d")

    with {:ok, %{type: :directory}} <- File.lstat(source),
         [_ | _] = files <- readable_files(source) do
      copies = Path.join(Brood.Server.Paths.state_dir(), "ssh_config")
      copy = Path.join(copies, content_id(files))
      unless File.dir?(copy), do: publish_copy!(copies, copy, files)
      ["--ro-bind", copies, copies, "--ro-bind", copy, source]
    else
      _ -> []
    end
  rescue
    error ->
      warn_once(
        @ssh_warn_key,
        "ssh may reject the system config inside Brood.sh: #{Exception.message(error)}"
      )

      []
  end

  # Follows symlinks, and skips whatever the caller could not read anyway.
  defp readable_files(dir) do
    for name <- dir |> File.ls!() |> Enum.sort(),
        path = Path.join(dir, name),
        File.regular?(path),
        {:ok, contents} <- [File.read(path)] do
      {name, contents}
    end
  end

  defp content_id(files) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(files))
    |> Base.encode16(case: :lower)
  end

  # Built aside and renamed into place, so a concurrent command never mounts a
  # half-written copy. Losing the race is fine: the winner's copy is identical.
  defp publish_copy!(copies, copy, files) do
    File.mkdir_p!(copies)
    File.chmod!(copies, 0o700)
    staging = "#{copy}.#{System.unique_integer([:positive])}"

    try do
      File.mkdir!(staging)
      File.chmod!(staging, 0o700)

      for {name, contents} <- files do
        path = Path.join(staging, name)
        File.write!(path, contents)
        File.chmod!(path, 0o644)
      end

      with {:error, reason} <- File.rename(staging, copy), false <- File.dir?(copy) do
        raise File.RenameError,
          reason: reason,
          action: "rename",
          source: staging,
          destination: copy
      end
    after
      File.rm_rf(staging)
    end
  end

  defp bwrap do
    case :persistent_term.get(@probe_key, :unknown) do
      :unknown ->
        result = probe_bwrap()
        :persistent_term.put(@probe_key, result)
        result

      result ->
        result
    end
  end

  defp probe_bwrap do
    case System.find_executable("bwrap") do
      nil ->
        nil

      path ->
        case System.cmd(
               path,
               [
                 "--die-with-parent",
                 "--bind",
                 "/",
                 "/",
                 "--dev-bind",
                 "/dev",
                 "/dev",
                 "--",
                 "/bin/true"
               ],
               stderr_to_stdout: true
             ) do
          {_, 0} -> path
          _ -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp mode, do: Application.get_env(:brood_server, :command_sandbox, :if_available)

  defp warn_missing do
    warn_once(@warn_key, "Brood.sh is unsandboxed: bwrap is missing or cannot bind /")
  end

  defp warn_once(key, message) do
    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Logger.warning(message)
    end
  end

  defp env_dir(name) do
    case System.get_env(name) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end

  defp exists?(path) do
    match?({:ok, _}, File.lstat(path))
  end

  defp home, do: System.get_env("HOME") || System.user_home!()
end
