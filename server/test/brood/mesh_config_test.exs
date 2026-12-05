defmodule Brood.Server.MeshConfigTest do
  # Not async: every case drives BROOD_STATE_DIR, BROOD_MESH_* and the
  # injected tailnet probe, all of which are VM-global.
  use ExUnit.Case, async: false

  alias Brood.Server.Mesh
  alias Brood.Server.Mesh.{Config, Tailscale}

  @mesh_env [
    "BROOD_MESH_ENABLED",
    "BROOD_MESH_NODE",
    "BROOD_MESH_LISTEN",
    "BROOD_MESH_PORT",
    "BROOD_MESH_TOKEN",
    "BROOD_MESH_PEERS",
    "BROOD_MESH_DISCOVER_TAILSCALE"
  ]

  setup %{} do
    state_dir =
      Path.join(System.tmp_dir!(), "mesh-config-#{System.unique_integer([:positive])}")

    File.mkdir_p!(state_dir)
    previous_state_dir = System.get_env("BROOD_STATE_DIR")
    previous_env = Map.new(@mesh_env, &{&1, System.get_env(&1)})
    previous_probe = Application.get_env(:brood_server, :tailscale_status)

    System.put_env("BROOD_STATE_DIR", state_dir)
    Enum.each(@mesh_env, &System.delete_env/1)
    # No ambient tailnet: a developer's real Tailscale must never decide what
    # these assertions see.
    Application.put_env(:brood_server, :tailscale_status, fn -> :error end)
    Mesh.reset()

    on_exit(fn ->
      Enum.each(previous_env, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      if previous_state_dir,
        do: System.put_env("BROOD_STATE_DIR", previous_state_dir),
        else: System.delete_env("BROOD_STATE_DIR")

      if previous_probe,
        do: Application.put_env(:brood_server, :tailscale_status, previous_probe),
        else: Application.delete_env(:brood_server, :tailscale_status)

      Mesh.reset()
      File.rm_rf(state_dir)
    end)

    %{state_dir: state_dir}
  end

  defp write_mesh(config), do: File.write!(Config.path(), Jason.encode!(config))

  defp tailnet(payload),
    do: Application.put_env(:brood_server, :tailscale_status, fn -> {:ok, payload} end)

  describe "enablement" do
    test "an install with no mesh.json and no env is disabled, so no listener can start" do
      assert Config.load() == :disabled
      refute Config.enabled?()
      assert Brood.Server.Mesh.Supervisor.init([]) == :ignore
    end

    test "a mesh.json token enables the mesh" do
      write_mesh(%{token: "shared-secret-value"})
      assert {:ok, config} = Config.load()
      assert config.token == "shared-secret-value"
    end

    test "an explicit enabled:false keeps a configured token dormant" do
      write_mesh(%{token: "shared-secret-value", enabled: false})
      assert Config.load() == :disabled
    end

    test "BROOD_MESH_TOKEN alone enables the mesh with no file at all" do
      System.put_env("BROOD_MESH_TOKEN", "env-secret")
      assert {:ok, %{token: "env-secret"}} = Config.load()
    end

    test "BROOD_MESH_TOKEN overrides the file token" do
      write_mesh(%{token: "file-secret"})
      System.put_env("BROOD_MESH_TOKEN", "env-secret")
      assert {:ok, %{token: "env-secret"}} = Config.load()
    end

    test "BROOD_MESH_ENABLED=0 disables a token configured in the file" do
      write_mesh(%{token: "file-secret"})
      System.put_env("BROOD_MESH_ENABLED", "0")
      assert Config.load() == :disabled
    end

    test "an empty or whitespace token is not a token" do
      write_mesh(%{token: "   "})
      assert Config.load() == :disabled
    end

    test "unparseable mesh.json leaves the mesh disabled instead of crashing boot" do
      File.write!(Config.path(), "{not json")
      assert Config.load() == :disabled
    end
  end

  describe "node name" do
    test "prefers the Tailscale DNS label over HostName, which can carry spaces" do
      tailnet(%{
        "Self" => %{
          "DNSName" => "work-laptop.tailnet.ts.net.",
          "HostName" => "Work Laptop",
          "TailscaleIPs" => ["100.64.0.1"]
        }
      })

      assert Config.node_name() == "work-laptop"
    end

    test "slugifies a DNS label that is not already a slug" do
      tailnet(%{"Self" => %{"DNSName" => "Dev_Workstation.tailnet.ts.net."}})
      assert Config.node_name() == "dev-workstation"
    end

    test "falls back to a sanitized host name with no tailnet" do
      {:ok, hostname} = :inet.gethostname()
      expected = Config.slugify(List.to_string(hostname))
      assert Config.node_name() == expected
      refute Config.node_name() =~ ~r/[^a-z0-9-]/
    end

    test "an explicit file node wins over the tailnet" do
      tailnet(%{"Self" => %{"DNSName" => "laptop.ts.net."}})
      write_mesh(%{token: "t", node: "node-alpha"})
      assert Config.node_name() == "node-alpha"
    end

    test "BROOD_MESH_NODE wins over the file and is slugified" do
      write_mesh(%{token: "t", node: "node-alpha"})
      System.put_env("BROOD_MESH_NODE", "Node Beta!")
      assert Config.node_name() == "node-beta"
    end

    test "a node name never contains a slash, which addresses depend on" do
      System.put_env("BROOD_MESH_NODE", "weird/name with spaces")
      assert Config.node_name() == "weird-name-with-spaces"
      refute Config.node_name() =~ "/"
    end
  end

  describe "listener address" do
    test "defaults to port 3032" do
      assert Config.port() == 3032
    end

    test "takes the port from the file, then the environment" do
      write_mesh(%{token: "t", port: 4000})
      assert Config.port() == 4000
      System.put_env("BROOD_MESH_PORT", "4100")
      assert Config.port() == 4100
    end

    test "ignores a nonsense port rather than binding one" do
      System.put_env("BROOD_MESH_PORT", "not-a-port")
      assert Config.port() == 3032
    end

    test "binds the Tailscale IPv4 when the tailnet is up" do
      tailnet(%{
        "Self" => %{
          "DNSName" => "host.ts.net.",
          "TailscaleIPs" => ["fd7a:115c::1", "100.64.0.7"]
        }
      })

      assert Config.listen_ip() == "100.64.0.7"
    end

    test "falls back to loopback with no tailnet, never a wildcard" do
      assert Config.listen_ip() == "127.0.0.1"
    end

    test "BROOD_MESH_LISTEN wins, which is how a container binds the wildcard" do
      tailnet(%{"Self" => %{"TailscaleIPs" => ["100.64.0.7"]}})
      System.put_env("BROOD_MESH_LISTEN", "0.0.0.0")
      assert Config.listen_ip() == "0.0.0.0"
    end
  end

  describe "peers" do
    test "normalizes every spelling a human types into a ws://host:port/mesh url" do
      write_mesh(%{
        token: "t",
        peers: ["host-a", "host-b:4000", "ws://host-c:5000", "ws://host-d:6000/mesh"]
      })

      assert Config.peers() == [
               "ws://host-a:3032/mesh",
               "ws://host-b:4000/mesh",
               "ws://host-c:5000/mesh",
               "ws://host-d:6000/mesh"
             ]
    end

    test "a bare host inherits the configured mesh port" do
      write_mesh(%{token: "t", port: 4242, peers: ["host-a"]})
      assert Config.peers() == ["ws://host-a:4242/mesh"]
    end

    test "BROOD_MESH_PEERS replaces the file list and splits on commas" do
      write_mesh(%{token: "t", peers: ["host-a"]})
      System.put_env("BROOD_MESH_PEERS", "node-beta:3032, node-gamma")
      assert Config.peers() == ["ws://node-beta:3032/mesh", "ws://node-gamma:3032/mesh"]
    end

    test "unusable entries are dropped, not fatal" do
      write_mesh(%{token: "t", peers: ["", "   ", 42, "good-host"]})
      assert Config.peers() == ["ws://good-host:3032/mesh"]
    end

    test "duplicate spellings of one endpoint collapse to one link" do
      write_mesh(%{token: "t", peers: ["host-a", "ws://host-a:3032", "host-a:3032/mesh"]})
      assert Config.peers() == ["ws://host-a:3032/mesh"]
    end
  end

  describe "tailscale discovery flag" do
    test "is on by default" do
      assert Config.discover_tailscale?()
    end

    test "can be turned off in the file or the environment" do
      write_mesh(%{token: "t", discover_tailscale: false})
      refute Config.discover_tailscale?()

      write_mesh(%{token: "t"})
      System.put_env("BROOD_MESH_DISCOVER_TAILSCALE", "no")
      refute Config.discover_tailscale?()
    end
  end

  describe "writing mesh.json" do
    test "writes an owner-only file that load/0 reads back" do
      token = Config.generate_token()
      assert {:ok, _written} = Config.write(%{token: token, node: "node-alpha", port: 4321})

      assert {:ok, %File.Stat{mode: mode}} = File.stat(Config.path())
      assert Bitwise.band(mode, 0o777) == 0o600

      assert {:ok, config} = Config.load()
      assert config.token == token
      assert config.node_name == "node-alpha"
      assert config.port == 4321
    end

    test "a generated token is long enough to be a shared secret and unique per call" do
      first = Config.generate_token()
      second = Config.generate_token()
      refute first == second
      assert byte_size(first) >= 40
      assert {:ok, decoded} = Base.url_decode64(first, padding: false)
      assert byte_size(decoded) == 32
    end

    test "writing preserves keys it was not asked to change" do
      assert {:ok, _} = Config.write(%{token: "t", peers: ["host-a"]})
      assert {:ok, _} = Config.write(%{port: 9000})
      assert {:ok, config} = Config.load()
      assert config.peers == ["ws://host-a:9000/mesh"]
      assert config.port == 9000
    end
  end

  describe "tailscale probe" do
    test "a missing or failing CLI yields no peers and no addresses" do
      Application.put_env(:brood_server, :tailscale_status, fn -> :error end)
      assert Tailscale.status() == nil
      assert Tailscale.self_ipv4() == nil
      assert Tailscale.self_dns_name() == nil
      assert Tailscale.peers() == []
    end

    test "offline peers and IPv6-only peers are not dialable and are skipped" do
      tailnet(%{
        "Self" => %{"DNSName" => "self.ts.net.", "TailscaleIPs" => ["100.64.0.1"]},
        "Peer" => %{
          "a" => %{
            "DNSName" => "node-beta.ts.net.",
            "Online" => true,
            "TailscaleIPs" => ["100.64.0.2"]
          },
          "b" => %{
            "DNSName" => "asleep.ts.net.",
            "Online" => false,
            "TailscaleIPs" => ["100.64.0.3"]
          },
          "c" => %{"DNSName" => "v6.ts.net.", "Online" => true, "TailscaleIPs" => ["fd7a::9"]}
        }
      })

      assert Tailscale.peers() == [%{node: "node-beta", ipv4: "100.64.0.2"}]
    end
  end
end
