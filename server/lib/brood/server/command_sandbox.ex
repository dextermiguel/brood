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
      binds ++ ["--", executable | args]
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
    unless :persistent_term.get(@warn_key, false) do
      :persistent_term.put(@warn_key, true)

      Logger.warning("Brood.sh is unsandboxed: bwrap is missing or cannot bind /")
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
