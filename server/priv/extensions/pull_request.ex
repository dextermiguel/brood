defmodule Brood.Server.PullRequest do
  @moduledoc """
  Resolve the GitHub pull request for a git worktree via the installed `gh` CLI.

  Fail-closed: missing `gh`, no git remotes, unauthenticated CLI, timeouts,
  detached HEAD, and branches with no PR all return nil. Command output is
  never logged or returned — only a small allowlisted JSON object is kept.
  """

  use Brood.Extension

  @impl Brood.Extension
  def info do
    %{
      name: "pull_request",
      description: "Resolve GitHub pull requests for git worktrees via the gh CLI",
      exports: [
        "Brood.Server.PullRequest.available?/0",
        "Brood.Server.PullRequest.lookup/2",
        "Brood.Server.PullRequest.attach/2"
      ]
    }
  end

  @default_timeout_ms 4_000
  @json_fields "number,title,url,state,headRefName"

  @type t :: %{
          number: pos_integer(),
          title: String.t(),
          url: String.t(),
          state: String.t(),
          branch: String.t() | nil
        }

  @doc "True when `gh` is on PATH (or a test runner is injected)."
  def available? do
    not is_nil(Application.get_env(:brood_server, :gh_runner)) or
      is_binary(executable())
  end

  @doc """
  The open-or-viewable PR for `path`'s checked-out branch.

  `opts`:
    * `:branch` - skip branch detection and look up this name
  """
  def lookup(path, opts \\ [])

  def lookup(path, opts) when is_binary(path) and is_list(opts) do
    branch = branch_name(path, Keyword.get(opts, :branch))

    cond do
      is_nil(branch) ->
        nil

      not File.dir?(path) ->
        nil

      not ready?(path) ->
        nil

      true ->
        case invoke(["pr", "view", branch, "--json", @json_fields], path) do
          {:ok, output} -> parse_one(output, branch)
          {:error, _} -> nil
        end
    end
  end

  def lookup(_path, _opts), do: nil

  @doc """
  Map of branch name => PR for `trees` in the repository at `root`.

  One `gh pr list` of open PRs, matched on `headRefName`. Returns `%{}`
  when `gh` cannot run.
  """
  def index(root, trees \\ [])

  def index(root, trees) when is_binary(root) and is_list(trees) do
    branches =
      trees
      |> Enum.map(&branch_of/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    cond do
      MapSet.size(branches) == 0 ->
        %{}

      not File.dir?(root) ->
        %{}

      not ready?(root) ->
        %{}

      true ->
        case invoke(
               ["pr", "list", "--state", "open", "--limit", "100", "--json", @json_fields],
               root
             ) do
          {:ok, output} ->
            output
            |> parse_many()
            |> Enum.reduce(%{}, fn pr, acc ->
              if is_binary(pr.branch) and MapSet.member?(branches, pr.branch) do
                Map.put_new(acc, pr.branch, pr)
              else
                acc
              end
            end)

          {:error, _} ->
            %{}
        end
    end
  end

  def index(_root, _trees), do: %{}

  @doc "Put a `:pr` field on each worktree map (`nil` when unknown)."
  def attach(trees, root) when is_list(trees) do
    by_branch = index(root, trees)

    Enum.map(trees, fn tree ->
      branch = branch_of(tree)
      Map.put(tree, :pr, branch && Map.get(by_branch, branch))
    end)
  end

  def attach(trees, _root), do: trees

  defp branch_of(%{branch: branch}), do: present_branch(branch)
  defp branch_of(%{"branch" => branch}), do: present_branch(branch)
  defp branch_of(_), do: nil

  defp branch_name(path, explicit) do
    case present_branch(explicit) do
      nil -> detect_branch(path)
      branch -> branch
    end
  end

  defp detect_branch(path) do
    case System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"],
           cd: path,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case String.trim(output) do
          "HEAD" -> nil
          branch -> present_branch(branch)
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp present_branch(branch) when is_binary(branch) do
    case String.trim(branch) do
      "" -> nil
      "HEAD" -> nil
      name -> name
    end
  end

  defp present_branch(_), do: nil

  defp ready?(path) do
    cond do
      Application.get_env(:brood_server, :gh_runner) -> true
      is_nil(executable()) -> false
      not has_remote?(path) -> false
      true -> true
    end
  end

  defp has_remote?(path) do
    case System.cmd("git", ["remote"], cd: path, stderr_to_stdout: true) do
      {output, 0} -> String.trim(output) != ""
      _ -> false
    end
  rescue
    _ -> false
  end

  defp executable do
    case Application.get_env(:brood_server, :gh_executable, &System.find_executable/1) do
      fun when is_function(fun, 1) -> fun.("gh")
      fun when is_function(fun, 0) -> fun.()
      bin when is_binary(bin) -> bin
      _ -> nil
    end
  end

  defp invoke(args, cd) do
    timeout = Application.get_env(:brood_server, :gh_timeout_ms, @default_timeout_ms)
    runner = Application.get_env(:brood_server, :gh_runner, &default_runner/2)
    task = Task.async(fn -> runner.(args, cd) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, output}} when is_binary(output) -> {:ok, output}
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, _} -> {:error, :failed}
      nil -> {:error, :timeout}
    end
  end

  defp default_runner(args, cd) do
    case executable() do
      bin when is_binary(bin) -> run_port(bin, args, cd)
      _ -> {:error, :unavailable}
    end
  end

  defp run_port(bin, args, cd) do
    timeout = Application.get_env(:brood_server, :gh_timeout_ms, @default_timeout_ms)

    port =
      Port.open({:spawn_executable, bin}, [
        :binary,
        :exit_status,
        :hide,
        :stderr_to_stdout,
        args: args,
        cd: cd
      ])

    await_port(port, timeout, [])
  end

  defp await_port(port, timeout, chunks) do
    receive do
      {^port, {:data, chunk}} ->
        await_port(port, timeout, [chunks, chunk])

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(chunks)}

      {^port, {:exit_status, _status}} ->
        {:error, :failed}
    after
      timeout ->
        close_port(port)
        {:error, :timeout}
    end
  end

  defp close_port(port) do
    if Port.info(port), do: Port.close(port)

    receive do
      {^port, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp parse_one(output, branch) do
    case Jason.decode(output) do
      {:ok, map} when is_map(map) -> decode_pr(map, branch)
      _ -> nil
    end
  end

  defp parse_many(output) do
    case Jason.decode(output) do
      {:ok, list} when is_list(list) ->
        list
        |> Enum.map(&decode_pr(&1, nil))
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp decode_pr(map, fallback_branch) when is_map(map) do
    number = map["number"]
    title = sanitize_title(map["title"])
    url = map["url"]
    state = map["state"]
    branch = present_branch(map["headRefName"]) || present_branch(fallback_branch)

    if valid_number?(number) and is_binary(title) and valid_url?(url) and is_binary(state) do
      %{
        number: number,
        title: title,
        url: url,
        state: String.upcase(state),
        branch: branch
      }
    else
      nil
    end
  end

  defp decode_pr(_map, _fallback), do: nil

  defp valid_number?(number) when is_integer(number) and number > 0, do: true
  defp valid_number?(_), do: false

  defp valid_url?(url) when is_binary(url), do: String.starts_with?(url, "https://")
  defp valid_url?(_), do: false

  defp sanitize_title(title) when is_binary(title) do
    title
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 200)
    |> case do
      "" -> nil
      cleaned -> cleaned
    end
  end

  defp sanitize_title(_), do: nil
end
