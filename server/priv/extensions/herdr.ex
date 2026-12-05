defmodule Herdr do
  @moduledoc """
  Userland extension for inspecting and controlling Herdr Core (`hc`) terminals
  and agents from the Brood Agent REPL.
  """

  use Brood.Extension

  @impl true
  def info do
    %{
      name: "herdr",
      description: "Inspect and control Herdr Core (`hc`) terminals and agents from the REPL",
      exports: [
        "Herdr.available?/0",
        "Herdr.ls/1",
        "Herdr.get/1",
        "Herdr.read/1",
        "Herdr.send/2",
        "Herdr.wait/2",
        "Herdr.run/1"
      ]
    }
  end

  @doc "Returns true when the `hc` (herdr-core) executable is available."
  def available? do
    not is_nil(executable())
  end

  @doc "Lists live Herdr terminals (`all: true` includes finished ones)."
  def ls(opts \\ []) when is_list(opts) do
    args = ["ls", "--json"] ++ if(Keyword.get(opts, :all, false), do: ["--all"], else: [])
    run(args)
  end

  @doc "Inspects a specific Herdr terminal by address (e.g. `t3k`)."
  def get(target) do
    run(["get", to_string(target), "--json"])
  end

  @doc "Reads screen and history output from a Herdr terminal."
  def read(target) do
    run(["read", to_string(target)])
  end

  @doc "Sends text + Enter to a Herdr terminal."
  def send(target, text) do
    run(["send", to_string(target), to_string(text)])
  end

  @doc "Waits for a Herdr terminal to stop working (`output:` waits for matching text)."
  def wait(target, opts \\ []) when is_list(opts) do
    args =
      ["wait", to_string(target), "--json"] ++
        case Keyword.get(opts, :output) do
          nil -> []
          pattern -> ["--output", to_string(pattern)]
        end

    run(args)
  end

  @doc "Runs an arbitrary non-interactive `hc` subcommand."
  def run(arg) when is_binary(arg), do: run([arg])

  def run(args) when is_list(args) do
    args = Enum.map(args, &to_string/1)

    case executable() do
      nil ->
        {:error, :herdr_not_found}

      bin ->
        exec(bin, args)
    end
  end

  defp exec(bin, args) do
    case System.cmd(bin, args, stderr_to_stdout: true) do
      {output, 0} ->
        trimmed = String.trim(output)

        case Jason.decode(trimmed) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _} -> {:ok, trimmed}
        end

      {output, status} ->
        {:error, %{status: status, output: String.trim(output)}}
    end
  rescue
    e in [ErlangError] ->
      {:error, Exception.message(e)}
  end

  defp executable do
    case System.get_env("HC_BIN_PATH") do
      path when is_binary(path) and path != "" ->
        if File.regular?(path), do: path, else: System.find_executable(path)

      _ ->
        System.find_executable("hc")
    end
  end
end
