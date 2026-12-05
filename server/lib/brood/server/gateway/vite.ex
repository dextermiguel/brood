defmodule Brood.Server.Gateway.Vite do
  @moduledoc false

  require Logger

  def child_spec(_options) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [[]]},
      restart: :transient,
      type: :worker
    }
  end

  def start_link(_options) do
    case System.find_executable("bun") do
      nil ->
        Logger.warning("Brood web UI disabled: bun is not installed")
        :ignore

      bun ->
        web_root = Path.expand("../../../../../ui", __DIR__)

        apply(MuonTrap.Daemon, :start_link, [
          bun,
          ["run", "dev", "--", "--host", "127.0.0.1", "--port", "3030"],
          [
            cd: web_root,
            env: [{"BROOD_WEB_PORT", Integer.to_string(gateway_port())}],
            stderr_to_stdout: true,
            log_output: :info,
            log_prefix: "[vite] ",
            exit_status_to_reason: fn status ->
              Logger.error(
                "Vite exited with status #{status}; restart the daemon after fixing it"
              )

              :normal
            end
          ]
        ])
    end
  end

  defp gateway_port do
    case Integer.parse(System.get_env("BROOD_WEB_PORT", "")) do
      {port, ""} when port in 1..65_535 -> port
      _ -> 3031
    end
  end
end
