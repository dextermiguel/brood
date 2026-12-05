defmodule Brood.Server.Mesh.Config do
  @moduledoc false

  alias Brood.Server.Mesh.Tailscale
  alias Brood.Server.Paths

  @default_port 3032
  @truthy ["1", "true", "yes", "on"]
  @falsey ["0", "false", "no", "off"]

  @doc "Absolute path of the mesh configuration file."
  def path, do: Path.join(Paths.state_dir(), "mesh.json")

  @doc """
  Resolve the mesh configuration, or `:disabled`.

  The mesh is enabled when `mesh.json` carries a non-empty `token` (and is not
  explicitly disabled), or when `BROOD_MESH_TOKEN` is set. An unconfigured
  install therefore opens no ports at all: there is nothing to listen for and
  no secret to authenticate with, so starting a listener would only widen the
  attack surface of a feature nobody asked for.
  """
  def load do
    file = read_file()

    case token(file) do
      nil ->
        :disabled

      token ->
        if enabled?(file) do
          {:ok,
           %{
             token: token,
             node_name: node_name(file),
             port: port(file),
             listen_ip: listen_ip(file),
             peers: peers(file),
             discover_tailscale: discover_tailscale?(file)
           }}
        else
          :disabled
        end
    end
  end

  @doc "True when the mesh is configured and enabled."
  def enabled?, do: match?({:ok, _config}, load())

  @doc """
  This daemon's mesh node name.

  Resolved even when the mesh is disabled, so `mesh.status` can name the local
  machine before anything is configured.

  Tailscale's `Self.DNSName` first label is preferred over `HostName`: a macOS
  host name is a human-typed string ("Alice's MacBook Pro") that carries
  spaces and apostrophes, while the MagicDNS label is already the slug every
  other tailnet tool addresses the machine by (`alices-macbook-pro`).
  """
  def node_name(file \\ read_file()) do
    env_name = present(System.get_env("BROOD_MESH_NODE"))
    file_name = present(file["node"]) || present(file["node_name"])

    slug =
      cond do
        env_name -> slugify(env_name)
        file_name -> slugify(file_name)
        true -> slugify(tailscale_node_name() || hostname())
      end

    case slug do
      "" -> "node"
      slug -> slug
    end
  end

  @doc "The TCP port the mesh listener binds, default #{@default_port}."
  def port(file \\ read_file()) do
    with nil <- parse_port(System.get_env("BROOD_MESH_PORT")),
         nil <- parse_port(file["port"]) do
      @default_port
    end
  end

  @doc """
  The address the mesh listener binds.

  Defaults to this machine's Tailscale IPv4 when the tailnet is up, so a mesh
  is reachable by peers without being exposed on a cafe LAN, and falls back to
  loopback when it is not. `0.0.0.0` has to be asked for explicitly, which is
  what a container does.
  """
  def listen_ip(file \\ read_file()) do
    configured =
      present(System.get_env("BROOD_MESH_LISTEN")) || present(file["listen_ip"]) ||
        present(file["listen"])

    configured || Tailscale.self_ipv4() || "127.0.0.1"
  end

  @doc "Explicitly configured peer endpoints, normalized to `ws://host:port/mesh`."
  def peers(file \\ read_file()) do
    raw =
      case present(System.get_env("BROOD_MESH_PEERS")) do
        nil -> List.wrap(file["peers"])
        value -> String.split(value, ",")
      end

    raw
    |> Enum.map(&normalize_endpoint(&1, port(file)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc "True when peers should be discovered from `tailscale status --json` (default true)."
  def discover_tailscale?(file \\ read_file()) do
    case System.get_env("BROOD_MESH_DISCOVER_TAILSCALE") do
      nil -> file["discover_tailscale"] != false
      value -> flag(value, true)
    end
  end

  @doc """
  Normalize one peer endpoint into a `ws://host:port/mesh` URL.

  Accepts `host`, `host:port`, `ws://host:port`, and a full
  `ws://host:port/mesh`, because that is the range of things a human types
  into `--peer` or `mesh.json`. Returns nil for anything unusable rather than
  raising: one malformed entry must not stop the mesh from starting.
  """
  def normalize_endpoint(value, default_port \\ @default_port)

  def normalize_endpoint(value, default_port) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, ["ws://", "wss://"]) ->
        build_endpoint(trimmed, default_port)

      true ->
        build_endpoint("ws://" <> trimmed, default_port)
    end
  end

  def normalize_endpoint(_value, _default_port), do: nil

  defp build_endpoint(value, default_port) do
    uri = URI.parse(value)
    uri = %{uri | port: explicit_port(uri.authority) || default_port}
    assemble(uri, default_port)
  end

  # `URI.parse/1` fills in ws:// 's default port 80, so a bare `host` and
  # `host:80` are indistinguishable from the struct alone. A mesh peer written
  # without a port means "the mesh port", never 80, so the port has to be read
  # back off the authority the user actually typed.
  defp explicit_port(nil), do: nil

  defp explicit_port(authority) do
    case Regex.run(~r/:(\d{1,5})$/, authority) do
      [_match, port] ->
        case Integer.parse(port) do
          {port, ""} when port in 1..65_535 -> port
          _ -> nil
        end

      nil ->
        nil
    end
  end

  defp assemble(%URI{host: host} = uri, default_port)
       when is_binary(host) and host != "" do
    scheme = uri.scheme || "ws"
    port = uri.port || default_port

    path =
      case uri.path do
        nil -> "/mesh"
        "" -> "/mesh"
        "/" -> "/mesh"
        path -> path
      end

    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    "#{scheme}://#{host}:#{port}#{path}"
  end

  defp assemble(_uri, _default_port), do: nil

  @doc """
  Write `mesh.json` with 0600 permissions.

  The token is a shared secret that admits a peer daemon to this one's agent
  roster and message bus, so the file is never group- or world-readable.
  """
  def write(attrs) when is_map(attrs) do
    file = read_file()

    merged =
      file
      |> Map.merge(Map.new(attrs, fn {key, value} -> {to_string(key), value} end))
      |> Map.put_new("enabled", true)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    target = path()
    temp = target <> ".tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- File.write(temp, Jason.encode!(merged) <> "\n"),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, target) do
      {:ok, merged}
    else
      {:error, reason} ->
        File.rm(temp)
        {:error, "cannot write mesh.json: #{:file.format_error(reason)}"}
    end
  end

  @doc "Generate a fresh mesh token: 32 random bytes, base64url, unpadded."
  def generate_token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  @doc """
  Slugify a host label into a mesh node name.

  Node names are routing keys that travel inside `"<node>/<agent>"` targets,
  so they must never contain a slash, whitespace, or an apostrophe.
  """
  def slugify(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.trim("-")
    |> String.slice(0, 63)
    |> String.trim("-")
  end

  def slugify(_value), do: ""

  defp read_file do
    case File.read(path()) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, config} when is_map(config) -> config
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp token(file) do
    present(System.get_env("BROOD_MESH_TOKEN")) || present(file["token"])
  end

  defp enabled?(file) do
    case System.get_env("BROOD_MESH_ENABLED") do
      nil -> file["enabled"] != false
      value -> flag(value, true)
    end
  end

  defp tailscale_node_name do
    case Tailscale.self_dns_name() do
      name when is_binary(name) and name != "" ->
        name |> String.split(".") |> List.first()

      _ ->
        nil
    end
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, name} -> List.to_string(name)
      _ -> "node"
    end
  end

  defp parse_port(value) when is_integer(value) and value in 1..65_535, do: value

  defp parse_port(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {port, ""} when port in 1..65_535 -> port
      _ -> nil
    end
  end

  defp parse_port(_value), do: nil

  defp flag(value, default) do
    normalized = value |> to_string() |> String.trim() |> String.downcase()

    cond do
      normalized in @truthy -> true
      normalized in @falsey -> false
      true -> default
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
