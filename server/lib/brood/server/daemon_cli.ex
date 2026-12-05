defmodule Brood.Server.DaemonCLI do
  @moduledoc false

  def run(args, opts \\ []) when is_list(args) do
    with {:ok, executable} <- executable() do
      case System.cmd(executable, args,
             stderr_to_stdout: true,
             cd: Keyword.get(opts, :cd, File.cwd!())
           ) do
        {output, 0} -> {:ok, output}
        {output, status} -> {:error, %{status: status, output: output}}
      end
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp executable do
    case System.get_env("BROOD_CLIENT_EXECUTABLE") || System.find_executable("brood") do
      path when is_binary(path) and path != "" -> {:ok, path}
      _ -> {:error, "Brood terminal executable was not found"}
    end
  end
end
