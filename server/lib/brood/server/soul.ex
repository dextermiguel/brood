defmodule Brood.Server.Soul do
  @moduledoc false
  def read(agent_id) do
    case File.read(path(agent_id)) do
      {:ok, soul} -> soul
      _ -> ""
    end
  end

  def write(agent_id, soul) when is_binary(soul) do
    :ok = File.mkdir_p(Path.dirname(path(agent_id)))
    File.write(path(agent_id), soul)
  end

  def ensure(agent_id),
    do: if(File.exists?(path(agent_id)), do: :ok, else: write(agent_id, "# SOUL\n\n"))

  def path(agent_id), do: Path.join([root(), "agents", agent_id, "SOUL.md"])
  defp root, do: Brood.Server.Paths.state_dir()
end
