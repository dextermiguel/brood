defmodule Brood.Server.Tinfoil.ProxyTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Tinfoil.Proxy

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "brood-tinfoil-proxy-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    previous_secret = System.get_env("TINFOIL_CACHE_SECRET")
    System.delete_env("TINFOIL_CACHE_SECRET")

    on_exit(fn ->
      File.rm_rf(tmp)
      restore_env("TINFOIL_CACHE_SECRET", previous_secret)
    end)

    {:ok, tmp: tmp}
  end

  test "starts lazily, parses ready handshake, caches verification, and persists cache secret", %{
    tmp: tmp
  } do
    args_log = Path.join(tmp, "args.log")

    script =
      write_script(tmp, "fake_proxy.sh", """
      #!/bin/sh
      printf '%s\n' "$*" >> "#{args_log}"
      printf '{"type":"ready","listen":"127.0.0.1:45123","base_url":"http://127.0.0.1:45123","transport":"tls","verification":{"enclave":"router-0.tinfoil.sh","platform":"sev-snp","release_tag":"v0.0.180","transport":"tls"}}\n'
      # Block until stdin closes (matching --shutdown-on-stdin-eof)
      cat >/dev/null
      """)

    {:ok, pid} = Proxy.start_link(name: nil, state_dir: tmp, executable: script)
    assert Proxy.verification(server: pid) == :not_started
    assert %{status: :idle} = Proxy.status(server: pid)

    assert {:ok, info1} = Proxy.ensure_started(server: pid)
    assert info1.base_url == "http://127.0.0.1:45123"
    assert info1.transport == "tls"
    assert info1.verification["enclave"] == "router-0.tinfoil.sh"
    assert info1.verification["platform"] == "sev-snp"

    # Second call reuses the live verified proxy without respawning.
    assert {:ok, ^info1} = Proxy.ensure_started(server: pid)
    assert {:ok, %{"enclave" => "router-0.tinfoil.sh"}} = Proxy.verification(server: pid)

    invocations = args_log |> File.read!() |> String.split("\n", trim: true)
    assert length(invocations) == 1
    assert hd(invocations) =~ "__tinfoil_proxy"
    assert hd(invocations) =~ "--shutdown-on-stdin-eof"

    # Cache secret persisted to state_dir and reused across restarts.
    secret_path = Path.join(tmp, "tinfoil_cache_secret")
    secret = secret_path |> File.read!() |> String.trim()
    assert byte_size(secret) == 64
    assert hd(invocations) =~ "--cache-secret #{secret}"

    assert :ok = Proxy.stop(server: pid)
    assert Proxy.verification(server: pid) == :not_started

    assert {:ok, _info2} = Proxy.ensure_started(server: pid)
    invocations2 = args_log |> File.read!() |> String.split("\n", trim: true)
    assert length(invocations2) == 2
    assert List.last(invocations2) =~ "--cache-secret #{secret}"

    assert :ok = Proxy.stop(server: pid)
  end

  test "coalesces concurrent ensure_started callers onto a single proxy process", %{tmp: tmp} do
    spawn_log = Path.join(tmp, "spawns.log")

    script =
      write_script(tmp, "slow_proxy.sh", """
      #!/bin/sh
      echo spawned >> "#{spawn_log}"
      sleep 0.1
      printf '{"type":"ready","listen":"127.0.0.1:45124","base_url":"http://127.0.0.1:45124","transport":"tls","verification":{"enclave":"router-1.tinfoil.sh","platform":"tdx"}}\n'
      cat >/dev/null
      """)

    {:ok, pid} = Proxy.start_link(name: nil, state_dir: tmp, executable: script)

    tasks = for _ <- 1..5, do: Task.async(fn -> Proxy.ensure_started(server: pid) end)
    results = Enum.map(tasks, &Task.await(&1, 5_000))

    assert Enum.all?(results, fn
             {:ok, %{base_url: "http://127.0.0.1:45124"}} -> true
             _ -> false
           end)

    spawns = spawn_log |> File.read!() |> String.split("\n", trim: true)
    assert length(spawns) == 1

    assert :ok = Proxy.stop(server: pid)
  end

  test "fails closed when enclave verification errors and recovers after crash", %{tmp: tmp} do
    fail_script =
      write_script(tmp, "fail_proxy.sh", """
      #!/bin/sh
      printf '{"type":"error","error":"enclave verification failed: sigstore mismatch"}\n'
      exit 1
      """)

    {:ok, pid} = Proxy.start_link(name: nil, state_dir: tmp)

    assert {:error, reason} = Proxy.ensure_started(server: pid, executable: fail_script)
    assert reason =~ "sigstore mismatch"
    assert Proxy.verification(server: pid) == :not_started

    # A crashing proxy clears cached state so the next caller re-verifies cleanly.
    crash_script =
      write_script(tmp, "crash_proxy.sh", """
      #!/bin/sh
      printf '{"type":"ready","listen":"127.0.0.1:45125","base_url":"http://127.0.0.1:45125","transport":"tls","verification":{"enclave":"router-2.tinfoil.sh"}}\n'
      sleep 0.05
      exit 42
      """)

    assert {:ok, %{base_url: "http://127.0.0.1:45125"}} =
             Proxy.ensure_started(server: pid, executable: crash_script)

    Process.sleep(150)
    assert Proxy.verification(server: pid) == :not_started
  end

  test "fails closed on startup timeout", %{tmp: tmp} do
    hang_script =
      write_script(tmp, "hang_proxy.sh", """
      #!/bin/sh
      cat >/dev/null
      """)

    {:ok, pid} = Proxy.start_link(name: nil, state_dir: tmp, executable: hang_script)

    assert {:error, reason} = Proxy.ensure_started(server: pid, timeout: 100)
    assert reason =~ "timed out"
    assert Proxy.verification(server: pid) == :not_started
  end

  defp write_script(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    File.chmod!(path, 0o755)
    path
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
