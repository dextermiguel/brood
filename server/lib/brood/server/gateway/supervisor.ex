defmodule Brood.Server.Gateway.Supervisor do
  @moduledoc false

  use Supervisor

  require Logger

  alias Brood.Server.Gateway.{Router, Runtime, Vite}

  @local_port 3031

  def start_link(options \\ []) do
    Supervisor.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @impl true
  def init(_options) do
    local_port = env_port("BROOD_WEB_PORT", @local_port)
    endpoint = "ws://127.0.0.1:#{local_port}/socket"

    web_url =
      if Brood.Server.Paths.dev_runtime?(),
        do: "http://127.0.0.1:3030/",
        else: "http://127.0.0.1:#{local_port}/"

    children =
      [
        bandit_child(
          :brood_local_gateway,
          [authentication: :local],
          ip: :loopback,
          port: local_port
        ),
        {Runtime, endpoint: endpoint, web_url: web_url}
      ] ++ remote_children() ++ vite_children()

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp remote_children do
    case present(System.get_env("BROOD_GATEWAY_LISTEN")) do
      nil ->
        []

      listen ->
        with {:ok, ip, port} <- parse_listen(listen),
             {:ok, token_digest} <- load_token(),
             {:ok, transport} <- remote_transport(ip) do
          [
            bandit_child(
              :brood_remote_gateway,
              [authentication: :remote, token_digest: token_digest],
              [ip: ip, port: port] ++ transport
            )
          ]
        else
          {:error, reason} ->
            raise "invalid remote gateway configuration: #{inspect(reason)}"
        end
    end
  end

  defp bandit_child(id, router_options, bandit_options) do
    Supervisor.child_spec(
      {Bandit,
       [
         plug: {Router, router_options},
         websocket_options: [
           max_frame_size: Brood.Server.Gateway.Session.max_message_bytes(),
           max_fragmented_message_size: Brood.Server.Gateway.Session.max_message_bytes(),
           validate_text_frames: true,
           compress: true
         ],
         thousand_island_options: [shutdown_timeout: 5_000]
       ] ++ bandit_options},
      id: id
    )
  end

  defp vite_children do
    if Brood.Server.Paths.dev_runtime?(), do: [Vite], else: []
  end

  defp remote_transport(ip) do
    certfile = present(System.get_env("BROOD_GATEWAY_CERT_FILE"))
    keyfile = present(System.get_env("BROOD_GATEWAY_KEY_FILE"))
    insecure? = truthy?(System.get_env("BROOD_GATEWAY_INSECURE"))

    cond do
      certfile && keyfile ->
        {:ok,
         [
           scheme: :https,
           certfile: certfile,
           keyfile: keyfile,
           cipher_suite: :strong
         ]}

      loopback?(ip) || insecure? ->
        if not loopback?(ip) do
          Logger.warning("remote gateway is using insecure ws:// transport by explicit request")
        end

        {:ok, [scheme: :http]}

      true ->
        {:error, :tls_required_for_non_loopback_gateway}
    end
  end

  defp load_token do
    with path when is_binary(path) <- present(System.get_env("BROOD_GATEWAY_TOKEN_FILE")),
         true <- Path.type(path) == :absolute,
         {:ok, contents} <- File.read(path),
         token when byte_size(token) >= 32 <- String.trim(contents) do
      {:ok, :crypto.hash(:sha256, token)}
    else
      nil -> {:error, :gateway_token_file_required}
      false -> {:error, :gateway_token_file_must_be_absolute}
      {:error, reason} -> {:error, {:gateway_token_file, reason}}
      _ -> {:error, :gateway_token_too_short}
    end
  end

  defp parse_listen(value) do
    uri = URI.parse("//" <> value)
    family = if is_binary(uri.host) && String.contains?(uri.host, ":"), do: :inet6, else: :inet

    with host when is_binary(host) and host != "" <- uri.host,
         port when is_integer(port) and port in 1..65_535 <- uri.port,
         {:ok, ip} <- :inet.getaddr(String.to_charlist(host), family) do
      {:ok, ip, port}
    else
      _ -> {:error, :invalid_gateway_listen}
    end
  end

  defp env_port(name, default) do
    case Integer.parse(System.get_env(name, "")) do
      {port, ""} when port in 1..65_535 -> port
      _ -> default
    end
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_ip), do: false

  defp truthy?(value), do: value in ["1", "true", "TRUE", "yes", "YES"]

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
