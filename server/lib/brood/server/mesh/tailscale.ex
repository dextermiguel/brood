defmodule Brood.Server.Mesh.Tailscale do
  @moduledoc false

  @doc """
  Decoded `tailscale status --json`, or nil.

  Every failure mode - no CLI on PATH, tailnet logged out, a non-zero exit,
  unparseable output - collapses to nil. Mesh discovery is opportunistic: a
  machine with no tailnet still runs a mesh over explicitly configured peers,
  so a missing Tailscale must never raise into a supervisor.
  """
  def status do
    case probe().() do
      {:ok, payload} when is_map(payload) -> payload
      _ -> nil
    end
  end

  @doc "This machine's MagicDNS name (`Self.DNSName`), or nil."
  def self_dns_name(status \\ status())
  def self_dns_name(%{"Self" => %{"DNSName" => name}}) when is_binary(name), do: name
  def self_dns_name(_status), do: nil

  @doc "This machine's Tailscale IPv4 address, or nil."
  def self_ipv4(status \\ status())

  def self_ipv4(%{"Self" => %{"TailscaleIPs" => ips}}) when is_list(ips), do: first_ipv4(ips)
  def self_ipv4(_status), do: nil

  @doc """
  Online tailnet peers as `%{node: slug, ipv4: address}`, excluding this
  machine and anything offline.

  A peer that is offline has no listener to reach, so dialing it only produces
  a reconnect loop against a machine that is asleep.
  """
  def peers(status \\ status())

  def peers(%{"Peer" => peers}) when is_map(peers) do
    peers
    |> Map.values()
    |> Enum.filter(&is_map/1)
    |> Enum.filter(&(&1["Online"] == true))
    |> Enum.map(&peer_entry/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.node)
    |> Enum.sort_by(& &1.node)
  end

  def peers(_status), do: []

  defp peer_entry(peer) do
    with name when is_binary(name) <- peer["DNSName"],
         label when label != "" <- name |> String.split(".") |> List.first() |> slug(),
         ipv4 when is_binary(ipv4) <- first_ipv4(List.wrap(peer["TailscaleIPs"])) do
      %{node: label, ipv4: ipv4}
    else
      _ -> nil
    end
  end

  defp slug(value), do: Brood.Server.Mesh.Config.slugify(value || "")

  defp first_ipv4(ips) do
    Enum.find(ips, fn ip ->
      is_binary(ip) and match?({:ok, {_a, _b, _c, _d}}, :inet.parse_ipv4_address(to_charlist(ip)))
    end)
  end

  # Injectable so tests exercise discovery against a scripted tailnet instead
  # of the developer's actual one, which is neither stable nor reproducible.
  defp probe do
    Application.get_env(:brood_server, :tailscale_status, &run_tailscale/0)
  end

  defp run_tailscale do
    case System.find_executable("tailscale") do
      nil ->
        :error

      executable ->
        case System.cmd(executable, ["status", "--json"], stderr_to_stdout: true) do
          {output, 0} -> Jason.decode(output)
          _ -> :error
        end
    end
  rescue
    _ -> :error
  end
end
