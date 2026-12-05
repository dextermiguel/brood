defmodule Brood.Server.GitWorktree do
  @moduledoc """
  Git worktree porcelain for isolating an agent's working tree from the
  checkout the user has open.

  Brood Agent already scopes agents by project root (one roster per checkout). A
  linked worktree is a second working directory of the same repository, so an
  agent can sit on another branch without `git checkout` in the user's tree
  and without disappearing from that tree's roster. This module is the git
  half; `work_root` on agent metadata is the Brood Agent half.
  """

  alias Brood.Server.Paths

  @type tree :: %{
          path: String.t(),
          head: String.t() | nil,
          branch: String.t() | nil,
          bare?: boolean(),
          detached?: boolean(),
          locked?: boolean(),
          prunable?: boolean()
        }

  @doc """
  Worktrees of the repository that contains `root`.

  `root` may be any directory inside the repo (main checkout or linked
  worktree). Returns `{:error, :not_a_git_repository}` when git is missing
  or `root` is not in a work tree.
  """
  def list(root) when is_binary(root) do
    case git(root, ["worktree", "list", "--porcelain"]) do
      {:ok, output} -> {:ok, parse_list(output)}
      {:error, _} = error -> error
    end
  end

  def list(_root), do: {:error, :not_a_git_repository}

  @doc """
  Create or reuse a worktree for `branch` in the repository of `root`.

  If some worktree already has `branch` checked out, that entry is returned
  with `created?: false` rather than failing the way raw `git worktree add`
  would. A missing branch is created from `opts[:base]` (default `"HEAD"`
  of `root`, so a parent on a feature branch hands that HEAD to the child).

  `opts`:
    * `:base` - start-point for a new branch
    * `:path` - explicit directory; default is Brood Agent-managed under state_dir
  """
  def add(root, branch, opts \\ [])

  def add(root, branch, opts) when is_binary(root) and is_binary(branch) and is_list(opts) do
    branch = String.trim(branch)

    cond do
      branch == "" ->
        {:error, :invalid_branch}

      not git_repo?(root) ->
        {:error, :not_a_git_repository}

      true ->
        do_add(root, branch, opts)
    end
  end

  def add(_root, _branch, _opts), do: {:error, :invalid_branch}

  @doc """
  Remove the worktree at `path`.

  `opts` accepts `force: true` to delete a dirty worktree. Does not refuse
  the main checkout — callers that want that guard use `primary?/2`.
  """
  def remove(root, path, opts \\ [])

  def remove(root, path, opts) when is_binary(root) and is_binary(path) and is_list(opts) do
    args =
      if Keyword.get(opts, :force, false),
        do: ["worktree", "remove", "--force", path],
        else: ["worktree", "remove", path]

    case git(root, args) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def remove(_root, _path, _opts), do: {:error, :invalid_path}

  @doc "Absolute git common dir for `root`, or nil when it is not a repo."
  def common_dir(root) when is_binary(root) do
    case git(root, ["rev-parse", "--git-common-dir"]) do
      {:ok, dir} ->
        dir
        |> String.trim()
        |> case do
          "" -> nil
          relative -> Path.expand(relative, root)
        end

      _ ->
        nil
    end
  end

  def common_dir(_root), do: nil

  @doc "Current branch of `root`, or a short SHA when detached. Nil if unknown."
  def current_branch(root) when is_binary(root) do
    case git(root, ["rev-parse", "--abbrev-ref", "HEAD"]) do
      {:ok, "HEAD"} -> short_head(root)
      {:ok, branch} -> branch
      _ -> nil
    end
  end

  def current_branch(_root), do: nil

  @doc "True when `a` and `b` resolve to the same git repository."
  def same_repository?(a, b) when is_binary(a) and is_binary(b) do
    case {common_dir(a), common_dir(b)} do
      {dir, dir} when is_binary(dir) -> true
      _ -> false
    end
  end

  def same_repository?(_a, _b), do: false

  @doc "True when `path` is the repository's main (first-listed) worktree."
  def primary?(root, path) when is_binary(root) and is_binary(path) do
    case list(root) do
      {:ok, [first | _]} -> same_path?(first.path, path)
      _ -> false
    end
  end

  def primary?(_root, _path), do: false

  @doc """
  Resolve `target` (absolute/relative path or branch name) to one worktree
  of `root`'s repository.
  """
  def resolve(root, target) when is_binary(root) and is_binary(target) do
    target = String.trim(target)

    case list(root) do
      {:ok, trees} ->
        cond do
          tree = Enum.find(trees, &same_path?(&1.path, Path.expand(target, root))) ->
            {:ok, tree}

          tree = Enum.find(trees, &(&1.branch == target)) ->
            {:ok, tree}

          true ->
            {:error, :not_found}
        end

      {:error, _} = error ->
        error
    end
  end

  def resolve(_root, _target), do: {:error, :not_found}

  @doc "True when `path` sits under Brood Agent's managed worktrees directory."
  def managed_path?(path) when is_binary(path) do
    managed = Path.expand(managed_root())
    candidate = Path.expand(path)
    candidate == managed or String.starts_with?(candidate, managed <> "/")
  end

  def managed_path?(_path), do: false

  @doc "Brood Agent-managed directory for a new worktree of `branch` in `root`'s repo."
  def default_path(root, branch) when is_binary(root) and is_binary(branch) do
    slug = slugify(branch)
    repo_id = repo_id(root)
    path = Path.join([managed_root(), repo_id, slug])

    if File.exists?(path) do
      Path.join([
        managed_root(),
        repo_id,
        slug <> "-" <> Integer.to_string(System.unique_integer([:positive]))
      ])
    else
      path
    end
  end

  def default_path(_root, _branch), do: nil

  defp do_add(root, branch, opts) do
    _ = git(root, ["worktree", "prune"])

    case list(root) do
      {:ok, trees} ->
        case Enum.find(trees, &(&1.branch == branch and not &1.prunable?)) do
          %{} = tree ->
            {:ok, Map.put(tree, :created?, false)}

          nil ->
            create_worktree(root, branch, opts)
        end

      {:error, _} = error ->
        error
    end
  end

  defp create_worktree(root, branch, opts) do
    path = Keyword.get_lazy(opts, :path, fn -> default_path(root, branch) end)
    base = Keyword.get(opts, :base) || "HEAD"

    cond do
      not is_binary(path) or String.trim(path) == "" ->
        {:error, :invalid_path}

      File.exists?(path) ->
        {:error, :path_exists}

      true ->
        File.mkdir_p!(Path.dirname(path))

        start = branch_start_point(root, branch)

        args =
          case start do
            {:local, ^branch} ->
              ["worktree", "add", "--", path, branch]

            {:remote, remote_ref} ->
              ["worktree", "add", "-b", branch, "--", path, remote_ref]

            :missing ->
              ["worktree", "add", "-b", branch, "--", path, base]

            {:error, _} = error ->
              throw(error)
          end

        case git(root, args) do
          {:ok, _} ->
            maybe_track_remote(root, branch, start)

            case resolve(root, path) do
              {:ok, tree} -> {:ok, Map.put(tree, :created?, true)}
              {:error, _} -> {:ok, %{path: path, branch: branch, head: nil, created?: true}}
            end

          {:error, _} = error ->
            File.rmdir(path)
            error
        end
    end
  catch
    {:error, _} = error -> error
  end

  # Local branch wins. A unique remote-tracking ref (prefer origin/) becomes
  # the start-point so `worktree_add("feat/foo")` checks out origin/feat/foo
  # instead of minting an empty local branch from HEAD.
  defp branch_start_point(root, branch) do
    cond do
      ref_exists?(root, "refs/heads/" <> branch) ->
        {:local, branch}

      true ->
        case pick_remote_ref(remote_tracking_refs(root, branch)) do
          {:ok, remote_ref} -> {:remote, remote_ref}
          :none -> :missing
          {:error, _} = error -> error
        end
    end
  end

  defp ref_exists?(root, ref) do
    match?({:ok, _}, git(root, ["show-ref", "--verify", "--quiet", ref]))
  end

  defp remote_tracking_refs(root, branch) do
    case git(root, ["for-each-ref", "--format=%(refname)", "refs/remotes/"]) do
      {:ok, output} ->
        suffix = "/" <> branch

        output
        |> String.split("\n", trim: true)
        |> Enum.filter(&(String.ends_with?(&1, suffix) and not String.ends_with?(&1, "/HEAD")))

      _ ->
        []
    end
  end

  defp pick_remote_ref([]), do: :none
  defp pick_remote_ref([ref]), do: {:ok, ref}

  defp pick_remote_ref(refs) do
    case Enum.find(refs, &String.starts_with?(&1, "refs/remotes/origin/")) do
      nil -> {:error, :ambiguous_remote_branch}
      ref -> {:ok, ref}
    end
  end

  defp maybe_track_remote(root, branch, {:remote, remote_ref}) do
    _ = git(root, ["branch", "--set-upstream-to=" <> remote_ref, branch])
    :ok
  end

  defp maybe_track_remote(_root, _branch, _start), do: :ok

  defp short_head(root) do
    case git(root, ["rev-parse", "--short", "HEAD"]) do
      {:ok, sha} -> sha
      _ -> nil
    end
  end

  defp git_repo?(root) do
    match?({:ok, "true"}, git(root, ["rev-parse", "--is-inside-work-tree"]))
  end

  defp git(root, args) do
    if File.dir?(root) do
      case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
        {output, 0} ->
          {:ok, String.trim(output)}

        {output, _} ->
          reason = String.trim(output)

          cond do
            reason == "" -> {:error, :git_failed}
            not_a_repo?(reason) -> {:error, :not_a_git_repository}
            true -> {:error, reason}
          end
      end
    else
      {:error, :directory_not_found}
    end
  rescue
    _ -> {:error, :git_unavailable}
  end

  defp not_a_repo?(reason) do
    String.contains?(reason, "not a git repository") or
      String.contains?(reason, "not a git work tree")
  end

  defp parse_list(output) do
    output
    |> String.split(~r/\n{2,}/, trim: true)
    |> Enum.flat_map(&parse_entry/1)
  end

  defp parse_entry(block) do
    lines = String.split(block, "\n", trim: true)

    case Enum.find_value(lines, &path_line/1) do
      nil ->
        []

      path ->
        [
          %{
            path: path,
            head: Enum.find_value(lines, &prefixed/1),
            branch: branch_line(lines),
            bare?: Enum.any?(lines, &(&1 == "bare")),
            detached?: Enum.any?(lines, &(&1 == "detached")),
            locked?: Enum.any?(lines, &String.starts_with?(&1, "locked")),
            prunable?: Enum.any?(lines, &String.starts_with?(&1, "prunable"))
          }
        ]
    end
  end

  defp path_line("worktree " <> path), do: path
  defp path_line(_), do: nil

  defp prefixed("HEAD " <> sha), do: sha
  defp prefixed(_), do: nil

  defp branch_line(lines) do
    case Enum.find_value(lines, fn
           "branch refs/heads/" <> name -> name
           _ -> nil
         end) do
      "" -> nil
      name -> name
    end
  end

  defp same_path?(a, b) do
    Paths.normalize_root(a) == Paths.normalize_root(b)
  end

  defp managed_root, do: Path.join(Paths.state_dir(), "worktrees")

  defp repo_id(root) do
    case common_dir(root) do
      dir when is_binary(dir) ->
        :crypto.hash(:sha256, Paths.normalize_root(dir) || dir)
        |> Base.encode16(case: :lower)
        |> String.slice(0, 12)

      _ ->
        "unknown"
    end
  end

  defp slugify(branch) do
    slug =
      branch
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")

    if slug == "", do: "worktree", else: slug
  end
end
