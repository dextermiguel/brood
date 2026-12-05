defmodule Brood.Server.Gateway.Runtime do
  @moduledoc false

  use GenServer

  alias Brood.Server.Paths

  @protocol_version 2

  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  def identity(server \\ __MODULE__), do: GenServer.call(server, :identity)
  def runtime_path, do: Path.join(Paths.state_dir(), "runtime.json")

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    endpoint = Keyword.fetch!(options, :endpoint)

    web_url =
      Keyword.get(
        options,
        :web_url,
        endpoint
        |> URI.parse()
        |> Map.put(:scheme, "http")
        |> Map.put(:path, "/")
        |> URI.to_string()
      )

    token = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    state = %{
      endpoint: endpoint,
      web_url: web_url,
      instance_token: token,
      started_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    :ok = write_runtime(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:identity, _from, state) do
    {:reply,
     %{
       protocol_version: @protocol_version,
       server_version: Brood.Server.Update.current_version(),
       instance_token: state.instance_token
     }, state}
  end

  @impl true
  def terminate(_reason, state) do
    remove_runtime(state.instance_token)
    :ok
  end

  defp write_runtime(state) do
    :ok = File.mkdir_p(Paths.state_dir())

    runtime = %{
      pid: System.pid(),
      instance_token: state.instance_token,
      protocol_version: @protocol_version,
      server_version: Brood.Server.Update.current_version(),
      endpoint: state.endpoint,
      web_url: state.web_url,
      started_at: state.started_at
    }

    path = runtime_path()
    temporary = path <> ".tmp-#{System.unique_integer([:positive])}"
    :ok = File.write(temporary, Jason.encode!(runtime) <> "\n")
    :ok = File.chmod(temporary, 0o600)
    File.rename(temporary, path)
  end

  defp remove_runtime(token) do
    with {:ok, contents} <- File.read(runtime_path()),
         {:ok, %{"instance_token" => ^token}} <- Jason.decode(contents) do
      File.rm(runtime_path())
    else
      _ -> :ok
    end
  end
end
