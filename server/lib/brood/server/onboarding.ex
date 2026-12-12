defmodule Brood.Server.Onboarding do
  @moduledoc false

  # First-run completion is durable and independent of credentials: a user who
  # later loses every key still has "been through" onboarding, and the gate
  # that recovers them is a different path from the welcome flow.

  def path, do: Path.join(root(), "onboarding.json")

  def completed? do
    case File.read(path()) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, %{"completed_at" => stamp}} when is_binary(stamp) and stamp != "" -> true
          _ -> false
        end

      {:error, _} ->
        false
    end
  end

  @doc """
  Marks first-run onboarding complete.

  Idempotent: re-running after a successful setup must not fail or rewrite the
  original completion timestamp, so a retry after a flaky client call is safe.
  """
  def complete do
    if completed?() do
      :ok
    else
      File.mkdir_p!(root())

      stamp = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      payload = Jason.encode!(%{"completed_at" => stamp})

      tmp = path() <> ".tmp." <> Integer.to_string(:erlang.unique_integer([:positive]))

      with :ok <- File.write(tmp, payload),
           :ok <- File.rename(tmp, path()) do
        :ok
      else
        {:error, reason} ->
          _ = File.rm(tmp)
          {:error, "could not write onboarding state: " <> inspect(reason)}
      end
    end
  end

  def status do
    %{completed: completed?(), path: path()}
  end

  # Each optional capability has its own versioned decision, independent
  # of the welcome timestamp. Writes are serialized by Agents.
  def decision(feature) when is_atom(feature) do
    with {:ok, bytes} <- File.read(decision_path(feature)),
         {:ok, %{"version" => 1, "enabled" => enabled}} when is_boolean(enabled) <-
           Jason.decode(bytes) do
      enabled
    else
      _ -> nil
    end
  end

  def decide(feature, enabled, only_if_missing) when is_atom(feature) and is_boolean(enabled) do
    if only_if_missing and not is_nil(decision(feature)) do
      :ok
    else
      path = decision_path(feature)
      tmp = path <> ".tmp." <> Integer.to_string(System.unique_integer([:positive]))

      with :ok <- File.mkdir_p(root()),
           :ok <- File.write(tmp, Jason.encode!(%{version: 1, enabled: enabled}), [:exclusive]),
           :ok <- File.rename(tmp, path) do
        :ok
      else
        {:error, _} ->
          File.rm(tmp)
          {:error, "Could not save onboarding decision"}
      end
    end
  end

  defp decision_path(feature), do: Path.join(root(), "onboarding-#{feature}.json")

  defp root,
    do: Brood.Server.Paths.state_dir()
end
