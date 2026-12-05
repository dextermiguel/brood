defmodule Brood.Server.Paths do
  @moduledoc false

  @doc """
  Resolve the Brood Agent state directory.

  Prefer `BROOD_STATE_DIR`. Otherwise packaged releases use `~/.brood` and
  development daemons use `~/.brood-dev`, so a source build can never share
  state or a socket with the production install.
  """
  def state_dir do
    case System.get_env("BROOD_STATE_DIR") do
      dir when is_binary(dir) and dir != "" ->
        dir

      _ ->
        Path.join(home_dir!(), if(dev_runtime?(), do: ".brood-dev", else: ".brood"))
    end
  end

  @doc """
  True when running from source via `mix run` rather than a packaged release.
  Development daemons keep their state in `~/.brood-dev` and never self-update.
  Deliberately false in the test environment so tests exercise production
  behavior.
  """
  def dev_runtime? do
    Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and Mix.env() == :dev
  end

  @doc "Resolve the project root exposed to agent REPL sessions."
  def project_root do
    case System.get_env("BROOD_PROJECT_ROOT") do
      dir when is_binary(dir) and dir != "" ->
        Path.expand(dir)

      _ ->
        # The daemon inherits its cwd from whoever launched it, which may be a
        # subdirectory of the project. Resolve the enclosing work tree the same
        # way the client computes its scope (git rev-parse --show-toplevel)
        # rather than pattern-matching directory names: an earlier version
        # special-cased a "server" directory with a sibling "client", which is
        # the Brood Agent repo's own layout and silently relocated the root for any
        # user project sharing that extremely common shape.
        project_root_for(File.cwd!())
    end
  end

  @doc false
  # Split out from project_root/0 so the resolution can be exercised against a
  # given directory: File.cd/1 is VM-global and shared by every agent, so a
  # test must never move it.
  def project_root_for(cwd) when is_binary(cwd), do: git_toplevel(cwd) || cwd

  # nil when git is unavailable, the directory is not in a work tree, or the
  # command fails for any reason; the caller then keeps the launch directory.
  defp git_toplevel(cwd) do
    case System.cmd("git", ["-C", cwd, "rev-parse", "--show-toplevel"], stderr_to_stdout: true) do
      {output, 0} ->
        case String.trim(output) do
          "" -> nil
          root -> if File.dir?(root), do: Path.expand(root), else: nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Resolve the working tree for one agent.

  When the agent has attached a linked git worktree (`work_root`), that
  directory is where File, grep, and shell commands run. Otherwise this is
  the roster scope — the checkout the terminal opened.

  A configured `work_root` is kept even when the directory has vanished.
  Falling back to the checkout would let the next edit land in the user's
  open tree. Recovery is explicit: `Brood.use_worktree(:root)` or reattach.
  """
  def agent_project_root(agent_id \\ Process.get(:brood_agent_id))

  def agent_project_root(agent_id) when is_binary(agent_id) do
    metadata = Brood.Server.AgentMetadata.load(agent_id)

    case metadata[:work_root] do
      root when is_binary(root) and root != "" ->
        root

      _ ->
        agent_scope_root(agent_id)
    end
  end

  def agent_project_root(_agent_id), do: project_root()

  @doc """
  True when this agent has a configured `work_root` whose directory is gone.

  This is an isolation failure, not a reason to use the checkout.
  """
  def work_root_missing?(agent_id \\ Process.get(:brood_agent_id))

  def work_root_missing?(agent_id) when is_binary(agent_id) do
    case Brood.Server.AgentMetadata.load(agent_id)[:work_root] do
      root when is_binary(root) and root != "" -> not File.dir?(root)
      _ -> false
    end
  end

  def work_root_missing?(_agent_id), do: false

  @doc """
  A directory that still exists and can run git commands for this agent.

  Prefers the attached worktree; if that vanished, the roster scope. Used by
  worktree listing/create so a missing tree cannot hide the repository.
  """
  def agent_git_root(agent_id \\ Process.get(:brood_agent_id))

  def agent_git_root(agent_id) when is_binary(agent_id) do
    work = Brood.Server.AgentMetadata.load(agent_id)[:work_root]
    scope = agent_scope_root(agent_id)

    cond do
      is_binary(work) and work != "" and File.dir?(work) -> work
      true -> scope
    end
  end

  def agent_git_root(_agent_id), do: project_root()

  @doc """
  Resolve the roster/board scope for one agent.


  Directory-scoped agents record the root of the checkout the terminal
  connection was started in; a linked worktree does not change this, so the
  agent stays visible in that terminal. Legacy and channel-owned agents
  record nothing and fall back to the daemon-global root.
  """
  def agent_scope_root(agent_id \\ Process.get(:brood_agent_id))

  def agent_scope_root(agent_id) when is_binary(agent_id) do
    # A recorded root is durable state: the directory can be renamed or
    # deleted between daemon runs. Falling back to the daemon-global root
    # keeps such an agent usable instead of failing every shell command.
    case Brood.Server.AgentMetadata.load(agent_id)[:project_root] do
      root when is_binary(root) and root != "" ->
        if File.dir?(root), do: root, else: project_root()

      _ ->
        project_root()
    end
  end

  def agent_scope_root(_agent_id), do: project_root()

  @doc """
  Normalize a client-supplied directory into a stable scope key.

  Roots arrive from terminals on other filesystems' conventions: relative
  paths, trailing slashes, and symlinked parents (`/tmp` on macOS) all name
  the same worktree, and two spellings of one directory would otherwise
  split its agents into two scopes. Returns nil for anything unusable.
  """
  def normalize_root(path) when is_binary(path) do
    case String.trim(path) do
      "" ->
        nil

      trimmed ->
        trimmed
        |> Path.expand()
        |> resolve_symlinks()
        |> String.trim_trailing("/")
        |> case do
          "" -> "/"
          resolved -> resolved
        end
    end
  end

  def normalize_root(_path), do: nil

  # Resolve symlinks component by component so a linked parent directory
  # (macOS /tmp -> /private/tmp) normalizes the same way from either spelling.
  defp resolve_symlinks(path), do: resolve_components(Path.split(path), "/", 32)

  defp resolve_components([], resolved, _depth), do: resolved
  defp resolve_components(_components, resolved, 0), do: resolved

  defp resolve_components([component | rest], resolved, depth) do
    candidate = Path.join(resolved, component)

    case :file.read_link(String.to_charlist(candidate)) do
      {:ok, target} ->
        # A link target has parents of its own, which may be links too, so
        # resolution restarts from the root rather than trusting the prefix.
        expanded = Path.expand(List.to_string(target), resolved)
        resolve_components(Path.split(expanded) ++ rest, "/", depth - 1)

      _ ->
        resolve_components(rest, candidate, depth)
    end
  end

  defp home_dir! do
    cond do
      is_binary(h = System.get_env("HOME")) and h != "" -> h
      is_binary(h = System.get_env("USERPROFILE")) and h != "" -> h
      is_binary(h = System.user_home()) -> h
      true -> raise "could not determine home directory"
    end
  end
end
