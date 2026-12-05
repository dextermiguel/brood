defmodule Brood.Server.MCPTest do
  use ExUnit.Case, async: false

  alias Brood.Server.MCP
  alias Brood.Server.MCP.{Client, Config}

  describe "Config" do
    test "parses servers with defaults and rejects malformed entries" do
      {:ok, [server]} =
        Config.load_contents(~s({"servers":{"search":{"command":"npx","args":["-y","x"]}}}))

      assert %{id: "search", command: "npx", args: ["-y", "x"], timeout_ms: 30_000} = server

      assert {:error, reason} = Config.load_contents(~s({"servers":{"bad":{}}}))
      assert reason =~ "must have a command"
    end

    test "disabled servers are skipped" do
      assert {:ok, []} =
               Config.load_contents(~s({"servers":{"off":{"command":"x","enabled":false}}}))
    end

    test "resolve_environment interpolates vault secrets when env is unset" do
      name = "BROOD_MCP_VAULT_" <> Integer.to_string(System.unique_integer([:positive]))
      System.delete_env(name)
      assert :ok = Brood.Server.Secrets.put(name, "vault-value")

      {:ok, [server]} =
        Config.load_contents(
          ~s({"servers":{"s":{"command":"x","env":{"TOKEN":"${) <> name <> ~s(}"}}}})
        )

      assert {:ok, resolved} = Config.resolve_environment(server)
      assert resolved.env["TOKEN"] == "vault-value"
      refute inspect(server.env) =~ "vault-value"
    end
  end

  describe "Client against a fake stdio server" do
    setup do
      %{pid: start_fake_client(%{})}
    end

    test "initializes, lists tools, and round-trips a call", %{pid: pid} do
      assert Enum.any?(Client.list_tools(pid), &(&1.name == "echo"))
      assert {:ok, result} = Client.call_tool(pid, "echo", %{"text" => "hello"})
      assert %{"content" => [%{"text" => "echo: hello"}]} = result
    end
  end

  describe "Client subprocess environment" do
    test "removes unrelated daemon credentials and forwards only configured entries" do
      leaked_name = "BROOD_MCP_UNRELATED_SECRET_#{System.unique_integer([:positive])}"
      allowed_name = "BROOD_MCP_CONFIGURED_SECRET_#{System.unique_integer([:positive])}"
      previous = System.get_env(leaked_name)
      System.put_env(leaked_name, "intended-child-value")

      on_exit(fn ->
        if is_nil(previous),
          do: System.delete_env(leaked_name),
          else: System.put_env(leaked_name, previous)
      end)

      pid = start_fake_client(%{allowed_name => "${#{leaked_name}}"})

      assert {:ok, %{"content" => [%{"text" => encoded}]}} =
               Client.call_tool(pid, "inspect_environment", %{
                 "names" => [leaked_name, allowed_name, "PATH"]
               })

      environment = JSON.decode!(encoded)
      assert environment[leaked_name] == nil
      assert environment[allowed_name] == "intended-child-value"
      assert is_binary(environment["PATH"])
      assert environment["PATH"] != ""
    end
  end

  describe "Manager.reload" do
    @tag :tmp_dir
    test "applies config edits without a restart", %{tmp_dir: tmp} do
      path = Path.join(tmp, "mcp.json")

      registry = :"mcp_reload_registry_#{System.unique_integer([:positive])}"
      supervisor = :"mcp_reload_sup_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: registry})
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: supervisor})

      manager =
        start_supervised!(
          {Brood.Server.MCP.Manager,
           config_path: path, client_supervisor: supervisor, client_registry: registry, name: nil}
        )

      fake = Path.expand("../support/fake_mcp_server.exs", __DIR__)

      File.write!(
        path,
        JSON.encode!(%{"servers" => %{"fake" => %{"command" => "elixir", "args" => [fake]}}})
      )

      assert {:ok, ["fake"]} = Brood.Server.MCP.Manager.reload(manager)
      assert [{_pid, _}] = Registry.lookup(registry, "fake")

      File.write!(path, ~s({"servers":{}}))
      assert {:ok, []} = Brood.Server.MCP.Manager.reload(manager)
      # Registry cleanup after terminate_child is asynchronous; poll briefly.
      assert await(fn -> Registry.lookup(registry, "fake") == [] end),
             "client was not unregistered after removal"
    end
  end

  defp await(check, attempts \\ 50) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        await(check, attempts - 1)
    end
  end

  test "registry/0 and call/3 answer for unconnected servers without crashing" do
    assert MCP.registry() == []
    assert {:error, reason} = MCP.call("nope", "tool", %{})
    assert reason =~ "not connected"
  end

  defp start_fake_client(environment) do
    registry = :"mcp_test_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: registry})

    config = %{
      id: "fake-#{System.unique_integer([:positive])}",
      command: System.find_executable("elixir"),
      args: [Path.expand("../support/fake_mcp_server.exs", __DIR__)],
      env: environment,
      cwd: nil,
      timeout_ms: 15_000
    }

    pid = start_supervised!({Client, config: config, registry: registry})
    await_ready(pid, 100)
    pid
  end

  defp await_ready(_pid, 0), do: flunk("MCP client never became ready")

  defp await_ready(pid, attempts) do
    if Client.status(pid).status == "ready" do
      :ok
    else
      Process.sleep(100)
      await_ready(pid, attempts - 1)
    end
  end
end
