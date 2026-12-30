defmodule Brood.Server.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(children) do
    Supervisor.start_link(__MODULE__, children, name: __MODULE__)
  end

  @impl true
  def init(children) do
    # Owned directly by the top-level Supervisor process so no killable
    # :one_for_one worker can wipe active metadata-lock ownership.
    :ok = Brood.Server.AgentMetadata.Lock.ensure_table()
    Supervisor.init(children, strategy: :one_for_one)
  end
end

defmodule Brood.Server.Application do
  use Application

  @env Application.compile_env(:brood_server, :environment, :prod)

  @impl true
  def start(_type, _args) do
    # In a dedicated embedded VM, a restart must never turn on listeners,
    # discover providers, run extensions or launch a maintenance worker.
    controller = Brood.Server.ManualTurns.controller!()

    services(controller, @env, is_nil(controller) and Brood.Server.Paths.dev_runtime?())
    |> Brood.Server.Supervisor.start_link()
  end

  @doc false
  def services(controller, env, development?) do
    core = [
      Brood.Server.LiveStatus,
      {Task.Supervisor, name: Brood.Server.TaskSupervisor},
      Brood.Server.Metrics,
      Brood.Server.AgentMetadata.Lock,
      Brood.Server.WorktreeLock
    ]

    agents = [
      Brood.Server.BackgroundJobs.Supervisor,
      {Registry, keys: :unique, name: Brood.Server.AgentRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: Brood.Server.AgentSupervisor},
      {Registry, keys: :unique, name: Brood.Server.MutationRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: Brood.Server.MutationSupervisor}
    ]

    if controller do
      core ++ agents ++ [Brood.Server.Agents]
    else
      core ++
        [Brood.Server.Tinfoil.Proxy] ++
        agents ++
        [
          {Brood.Server.MCP.Supervisor, config_path: mcp_config_path()},
          {Brood.Server.Extensions.Supervisor, extensions_opts()},
          Brood.Server.Agents,
          Brood.Server.AgentReaper,
          Brood.Server.Channels.Supervisor
        ] ++ update_check_children(development?) ++ gateway_children(env) ++ mesh_children(env)
    end
  end

  # A development daemon runs from source: the CDN channel is meaningless for
  # it, and advertising "update available" in a dev terminal invites replacing
  # a source build with a release binary. Only packaged daemons check.
  defp update_check_children(development?) do
    if development?, do: [], else: [{Brood.Server.UpdateCheck, []}]
  end

  defp gateway_children(env) do
    if env == :test, do: [], else: [Brood.Server.Gateway.Supervisor]
  end

  # The mesh binds a real TCP port and dials real peers. Tests start it
  # themselves, on an ephemeral port with a scripted tailnet, so one suite
  # cannot join the developer's actual mesh - or a second test's.
  # Supervisor.init/1 answers :ignore when no token is configured, so an
  # install that never set one opens no socket.
  defp mesh_children(env) do
    if env == :test, do: [], else: [Brood.Server.Mesh.Supervisor]
  end

  defp mcp_config_path do
    if @env == :test do
      # Tests must never boot the developer's real MCP servers; point the
      # manager at a path that does not exist so it starts empty.
      Path.join(System.tmp_dir!(), "brood-mcp-test-#{System.unique_integer([:positive])}.json")
    else
      state_dir =
        Brood.Server.Paths.state_dir()

      Path.join(state_dir, "mcp.json")
    end
  end

  defp extensions_opts do
    if @env == :test do
      # Tests must never load the developer's ~/.brood-dev/extensions; point at
      # an isolated tmp dir and seed built-ins (including Board) there.
      [
        harness_dir:
          Path.join(
            System.tmp_dir!(),
            "brood-extensions-test-#{System.unique_integer([:positive])}"
          )
      ]
    else
      []
    end
  end
end
