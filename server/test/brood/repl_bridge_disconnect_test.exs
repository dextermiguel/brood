defmodule Brood.Server.ReplBridgeDisconnectTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentRepl, ReplBridge}

  test "TCP disconnect mid-eval kills the eval worker and unblocks the next bridge call" do
    {:ok, repl} = AgentRepl.start_link([])
    assert {:ok, "42"} = AgentRepl.eval(repl, "kept = 42")

    bridge = ReplBridge.start(repl)
    on_exit(fn -> ReplBridge.stop(bridge) end)

    {:ok, sock1} = connect(bridge.port)
    test_pid = self()
    pid_literal = inspect(:erlang.pid_to_list(test_pid))

    hung_code = """
    send(:erlang.list_to_pid(#{pid_literal}), {:worker_pid, self()})
    partial = :should_not_commit
    Process.sleep(:infinity)
    """

    :ok = send_eval(sock1, bridge.token, 1, hung_code)

    assert_receive {:worker_pid, worker_pid}, 2_000
    worker_mon = Process.monitor(worker_pid)

    # Simulate an MCP client timing out and closing its TCP socket mid-eval.
    :ok = :gen_tcp.close(sock1)

    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, 1_000

    # A new client connection succeeds immediately with prior bindings intact.
    {:ok, sock2} = connect(bridge.port)

    try do
      assert %{"id" => 2, "status" => "success", "output" => "42"} =
               eval(sock2, bridge.token, 2, "kept")

      assert %{"id" => 3, "status" => "failure"} = eval(sock2, bridge.token, 3, "partial")
    after
      :gen_tcp.close(sock2)
    end
  end

  test "pipelined requests on one TCP connection are preserved in order" do
    {:ok, repl} = AgentRepl.start_link([])
    bridge = ReplBridge.start(repl)
    on_exit(fn -> ReplBridge.stop(bridge) end)

    {:ok, socket} = connect(bridge.port)

    try do
      :ok = send_eval(socket, bridge.token, 1, "Process.sleep(100); a = 10")
      :ok = send_eval(socket, bridge.token, 2, "a + 5")

      {:ok, line1} = :gen_tcp.recv(socket, 0, 5_000)
      {:ok, line2} = :gen_tcp.recv(socket, 0, 5_000)

      assert %{"id" => 1, "status" => "success", "output" => "10"} = Jason.decode!(line1)
      assert %{"id" => 2, "status" => "success", "output" => "15"} = Jason.decode!(line2)
    after
      :gen_tcp.close(socket)
    end
  end

  test "ReplBridge.stop/1 kills an in-flight eval worker and leaves AgentRepl usable" do
    {:ok, repl} = AgentRepl.start_link([])
    assert {:ok, "7"} = AgentRepl.eval(repl, "kept = 7")

    bridge = ReplBridge.start(repl)
    {:ok, socket} = connect(bridge.port)

    try do
      test_pid = self()
      pid_literal = inspect(:erlang.pid_to_list(test_pid))

      hung_code = """
      send(:erlang.list_to_pid(#{pid_literal}), {:worker_pid, self()})
      Process.sleep(:infinity)
      """

      :ok = send_eval(socket, bridge.token, 1, hung_code)

      assert_receive {:worker_pid, worker_pid}, 2_000
      worker_mon = Process.monitor(worker_pid)

      assert :ok = ReplBridge.stop(bridge)

      assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, 1_000
      assert {:ok, "7"} = AgentRepl.eval(repl, "kept")
    after
      :gen_tcp.close(socket)
    end
  end

  test "ReplBridge.stop/1 called from a non-owner kills the in-flight worker without killing the owner" do
    {:ok, repl} = AgentRepl.start_link([])
    assert {:ok, "9"} = AgentRepl.eval(repl, "kept = 9")

    test_pid = self()

    owner =
      spawn(fn ->
        bridge = ReplBridge.start(repl)
        send(test_pid, {:bridge_started, bridge})
        receive do: (:stop_owner -> :ok)
      end)

    owner_mon = Process.monitor(owner)
    assert_receive {:bridge_started, bridge}, 2_000

    {:ok, socket} = connect(bridge.port)

    try do
      pid_literal = inspect(:erlang.pid_to_list(test_pid))

      hung_code = """
      send(:erlang.list_to_pid(#{pid_literal}), {:worker_pid, self()})
      Process.sleep(:infinity)
      """

      :ok = send_eval(socket, bridge.token, 1, hung_code)
      assert_receive {:worker_pid, worker_pid}, 2_000
      worker_mon = Process.monitor(worker_pid)

      # Call ReplBridge.stop/1 from a different process than `owner`.
      stopper = Task.async(fn -> ReplBridge.stop(bridge) end)
      assert :ok = Task.await(stopper, 2_000)

      assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, 1_000
      refute_receive {:DOWN, ^owner_mon, :process, ^owner, _}, 100
      assert Process.alive?(owner)

      assert {:ok, "9"} = AgentRepl.eval(repl, "kept")
    after
      :gen_tcp.close(socket)
      send(owner, :stop_owner)
    end
  end

  test "TCP disconnect is still detected after 64 pipelined lines and 65th line disconnects cleanly" do
    {:ok, repl} = AgentRepl.start_link([])
    assert {:ok, "11"} = AgentRepl.eval(repl, "kept = 11")

    bridge = ReplBridge.start(repl)
    on_exit(fn -> ReplBridge.stop(bridge) end)

    test_pid = self()
    pid_literal = inspect(:erlang.pid_to_list(test_pid))

    hung_code = """
    send(:erlang.list_to_pid(#{pid_literal}), {:worker_pid, self()})
    Process.sleep(:infinity)
    """

    # 1. Pipeline 64 lines while eval is running, then close TCP -> worker still killed promptly.
    {:ok, sock1} = connect(bridge.port)
    :ok = send_eval(sock1, bridge.token, 1, hung_code)
    assert_receive {:worker_pid, worker1}, 2_000
    mon1 = Process.monitor(worker1)

    for i <- 2..65 do
      :ok = send_eval(sock1, bridge.token, i, "1 + 1")
    end

    :ok = :gen_tcp.close(sock1)
    assert_receive {:DOWN, ^mon1, :process, ^worker1, :killed}, 1_000

    # 2. Pipeline 65 lines (overflowing the 64-line cap) -> worker killed & socket closed.
    {:ok, sock2} = connect(bridge.port)

    try do
      :ok = send_eval(sock2, bridge.token, 100, hung_code)
      assert_receive {:worker_pid, worker2}, 2_000
      mon2 = Process.monitor(worker2)

      for i <- 101..165 do
        _ = send_eval(sock2, bridge.token, i, "1 + 1")
      end

      assert_receive {:DOWN, ^mon2, :process, ^worker2, :killed}, 1_000
      assert {:error, :closed} = :gen_tcp.recv(sock2, 0, 1_000)
    after
      :gen_tcp.close(sock2)
    end

    # Bridge stays healthy for subsequent clients.
    {:ok, sock3} = connect(bridge.port)

    try do
      assert %{"id" => 200, "status" => "success", "output" => "11"} =
               eval(sock3, bridge.token, 200, "kept")
    after
      :gen_tcp.close(sock3)
    end
  end

  defp connect(port) do
    :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false])
  end

  defp send_eval(socket, token, id, code) do
    payload =
      Jason.encode!(%{
        id: id,
        token: token,
        code: code,
        description: "Test eval"
      }) <> "\n"

    :gen_tcp.send(socket, payload)
  end

  defp eval(socket, token, id, code) do
    :ok = send_eval(socket, token, id, code)
    {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
    Jason.decode!(line)
  end
end
