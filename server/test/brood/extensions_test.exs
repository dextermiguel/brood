defmodule Brood.ExtensionsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Extensions
  alias Brood.Server.Prompt

  defp start_isolated_extensions(opts \\ []) do
    id = System.unique_integer([:positive])
    harness_dir = Path.join(System.tmp_dir!(), "brood-ext-test-#{id}")
    File.mkdir_p!(harness_dir)

    sup_name = :"ext_sup_#{id}"
    dyn_name = :"ext_dyn_#{id}"
    mgr_name = :"ext_mgr_#{id}"

    start_opts =
      Keyword.merge(
        [
          name: sup_name,
          dynamic_supervisor: dyn_name,
          manager_name: mgr_name,
          harness_dir: harness_dir,
          seed_builtins?: false
        ],
        opts
      )

    {:ok, _sup} = start_supervised({Brood.Server.Extensions.Supervisor, start_opts})

    on_exit(fn ->
      File.rm_rf(harness_dir)
    end)

    %{harness_dir: harness_dir, server: mgr_name, dynamic_supervisor: dyn_name}
  end

  test "loads a pure library extension from harness dir and exposes its module" do
    id = System.unique_integer([:positive])
    mod_name = "ExtTestGreeter#{id}"
    mod_atom = Module.concat([mod_name])

    %{harness_dir: harness_dir, server: server} = start_isolated_extensions()

    File.write!(Path.join(harness_dir, "greeter.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension

      @impl true
      def info do
        %{
          name: "greeter",
          description: "Says hello",
          exports: ["#{mod_name}.hello/1"]
        }
      end

      def hello(who), do: "hello, \#{who}"
    end
    """)

    assert {:ok, [entry]} = Extensions.reload(server: server)
    assert entry.name == "greeter"
    assert entry.module == mod_atom
    assert entry.description == "Says hello"
    assert entry.exports == ["#{mod_name}.hello/1"]
    assert entry.scope == :harness
    assert entry.status == :ok
    assert entry.error == nil
    assert entry.pid == nil
    assert mod_atom.hello("world") == "hello, world"
  end

  test "project .agents/extensions/*.ex overrides same-name harness extension" do
    id = System.unique_integer([:positive])
    mod_name = "ExtTestOverride#{id}"
    mod_atom = Module.concat([mod_name])

    %{harness_dir: harness_dir, server: server} = start_isolated_extensions()
    project_root = Path.join(System.tmp_dir!(), "brood-ext-proj-#{id}")
    proj_ext_dir = Path.join([project_root, ".agents", "extensions"])
    File.mkdir_p!(proj_ext_dir)
    on_exit(fn -> File.rm_rf(project_root) end)

    File.write!(Path.join(harness_dir, "shared.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension

      @impl true
      def info, do: %{name: "shared", description: "harness version"}
      def source, do: :harness
    end
    """)

    File.write!(Path.join(proj_ext_dir, "shared.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension

      @impl true
      def info, do: %{name: "shared", description: "project version"}
      def source, do: :project
    end
    """)

    assert {:ok, [entry]} = Extensions.reload(server: server, project_root: project_root)
    assert entry.name == "shared"
    assert entry.description == "project version"
    assert entry.scope == :project
    assert entry.status == :ok
    assert mod_atom.source() == :project
  end

  test "broken extension file records status: :error without blocking sibling extensions" do
    id = System.unique_integer([:positive])
    mod_name = "ExtTestHealthy#{id}"
    mod_atom = Module.concat([mod_name])

    %{harness_dir: harness_dir, server: server} = start_isolated_extensions()

    File.write!(Path.join(harness_dir, "broken.ex"), """
    defmodule ExtTestBroken#{id} do
      use Brood.Extension
      def oops(
    end
    """)

    File.write!(Path.join(harness_dir, "healthy.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension

      @impl true
      def info, do: %{name: "healthy", description: "Still works"}
      def ping, do: :pong
    end
    """)

    assert {:ok, entries} = Extensions.reload(server: server)
    by_name = Map.new(entries, &{&1.name, &1})

    assert by_name["broken"].status == :error
    assert is_binary(by_name["broken"].error)
    assert by_name["healthy"].status == :ok
    assert by_name["healthy"].module == mod_atom
    assert mod_atom.ping() == :pong
  end

  test "supervised extension starts under DynamicSupervisor, restarts on crash, and restarts on reload" do
    id = System.unique_integer([:positive])
    mod_name = "ExtTestWorker#{id}"

    %{harness_dir: harness_dir, server: server} = start_isolated_extensions()

    File.write!(Path.join(harness_dir, "worker.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension
      use GenServer

      @impl Brood.Extension
      def info, do: %{name: "worker", description: "Supervised worker"}

      def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok)

      @impl GenServer
      def init(:ok), do: {:ok, %{started_at: System.monotonic_time()}}
    end
    """)

    assert {:ok, [entry]} = Extensions.reload(server: server)
    assert entry.status == :ok
    assert is_pid(entry.pid)
    assert Process.alive?(entry.pid)
    first_pid = entry.pid

    # Crash the supervised child and verify DynamicSupervisor restarts it
    ref = Process.monitor(first_pid)
    Process.exit(first_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^first_pid, :killed}

    # Wait briefly for DynamicSupervisor to restart the child
    restarted_pid =
      Enum.reduce_while(1..20, nil, fn _, _ ->
        [updated] = Extensions.list(server: server)

        if is_pid(updated.pid) and updated.pid != first_pid and Process.alive?(updated.pid) do
          {:halt, updated.pid}
        else
          Process.sleep(10)
          {:cont, nil}
        end
      end)

    assert is_pid(restarted_pid)
    assert restarted_pid != first_pid
    assert Process.alive?(restarted_pid)

    # Reload terminates old child and starts a fresh one
    ref2 = Process.monitor(restarted_pid)
    assert {:ok, [reloaded]} = Extensions.reload(server: server)
    assert_receive {:DOWN, ^ref2, :process, ^restarted_pid, _reason}
    assert is_pid(reloaded.pid)
    assert reloaded.pid != restarted_pid
    assert Process.alive?(reloaded.pid)
  end

  test "on_load/0 and on_unload/0 lifecycle hooks run on load and reload" do
    id = System.unique_integer([:positive])
    mod_name = "ExtTestHooks#{id}"
    events_path = Path.join(System.tmp_dir!(), "brood-ext-hooks-#{id}.log")
    on_exit(fn -> File.rm(events_path) end)

    %{harness_dir: harness_dir, server: server} = start_isolated_extensions()

    File.write!(Path.join(harness_dir, "hooks.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension

      @impl true
      def info, do: %{name: "hooks", description: "Lifecycle hooks"}

      @impl true
      def on_load do
        File.write!(#{inspect(events_path)}, "load\\n", [:append])
        :ok
      end

      @impl true
      def on_unload do
        File.write!(#{inspect(events_path)}, "unload\\n", [:append])
        :ok
      end
    end
    """)

    assert {:ok, [_]} = Extensions.reload(server: server)
    assert File.read!(events_path) == "load\n"

    assert {:ok, [_]} = Extensions.reload(server: server)
    assert File.read!(events_path) == "load\nunload\nload\n"
  end

  test "prompt composition renders loaded extensions registry and omits when empty" do
    empty_prompt = Prompt.compose(extensions: [], skills: [], templates: [], mcp: [], soul: "")
    refute empty_prompt =~ "## Extensions registry"
    refute empty_prompt =~ "## Extensions"

    %{harness_dir: harness_dir, server: server} = start_isolated_extensions()
    id = System.unique_integer([:positive])
    mod_name = "ExtTestPrompt#{id}"

    File.write!(Path.join(harness_dir, "prompt_ext.ex"), """
    defmodule #{mod_name} do
      use Brood.Extension

      @impl true
      def info do
        %{
          name: "prompt-ext",
          description: "Visible in system prompt",
          exports: ["#{mod_name}.run/0"]
        }
      end

      def run, do: :ok
    end
    """)

    assert {:ok, [_]} = Extensions.reload(server: server)
    digest = Extensions.digest(server: server)

    prompt = Prompt.compose(extensions: digest, skills: [], templates: [], mcp: [], soul: "")
    assert prompt =~ "## Extensions"
    assert prompt =~ "## Extensions registry"
    assert prompt =~ "- prompt-ext (#{mod_name}): Visible in system prompt [#{mod_name}.run/0]"
  end

  test "Herdr built-in extension seeds, compiles, and returns :herdr_not_found when uninstalled" do
    %{harness_dir: harness_dir, server: server} =
      start_isolated_extensions(seed_builtins?: true)

    assert File.regular?(Path.join(harness_dir, "herdr.ex"))

    entries = Extensions.list(server: server)
    herdr = Enum.find(entries, &(&1.name == "herdr"))

    assert herdr != nil
    assert herdr.status == :ok
    herdr_mod = herdr.module
    assert herdr_mod == Herdr
    assert herdr_mod.info().name == "herdr"
    assert is_list(herdr_mod.info().exports)
    prev_path = System.get_env("HC_BIN_PATH")
    prev_sys_path = System.get_env("PATH")

    on_exit(fn ->
      if prev_path,
        do: System.put_env("HC_BIN_PATH", prev_path),
        else: System.delete_env("HC_BIN_PATH")

      if prev_sys_path, do: System.put_env("PATH", prev_sys_path)
    end)

    System.delete_env("HC_BIN_PATH")
    System.put_env("PATH", "")

    refute herdr_mod.available?()
    assert {:error, :herdr_not_found} = herdr_mod.ls()
    assert {:error, :herdr_not_found} = herdr_mod.get("t1")
    assert {:error, :herdr_not_found} = herdr_mod.read("t1")
    assert {:error, :herdr_not_found} = herdr_mod.send("t1", "hi")
    assert {:error, :herdr_not_found} = herdr_mod.wait("t1")
    assert {:error, :herdr_not_found} = herdr_mod.run(["ls"])
  end

  test "built-in board, pull_request, herdr, and scheduler extensions load and Board runs under DynamicSupervisor" do
    entries = Brood.extensions()
    by_name = Map.new(entries, &{&1.name, &1})

    for name <- ~w(board pull_request herdr scheduler) do
      assert Map.has_key?(by_name, name), "expected built-in extension #{name} to be loaded"
      assert by_name[name].status == :ok
    end

    board_entry = by_name["board"]
    assert board_entry.module == Brood.Server.Board
    assert is_pid(board_entry.pid)
    assert Process.alive?(board_entry.pid)

    children = DynamicSupervisor.which_children(Brood.Server.Extensions.DynamicSupervisor)

    assert Enum.any?(children, fn
             {_, pid, _, mods} ->
               pid == board_entry.pid and Brood.Server.Board in List.wrap(mods)
           end)

    sched_entry = by_name["scheduler"]
    assert sched_entry.module == Scheduler
    assert is_pid(sched_entry.pid)
    assert Process.alive?(sched_entry.pid)
  end

  test "Brood.extensions/0 and Brood.extensions_reload/0 work via the REPL API" do
    assert {:ok, reloaded} = Brood.extensions_reload()
    assert is_list(reloaded)
    assert Brood.extensions() == reloaded
  end
end
