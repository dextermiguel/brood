defmodule Brood.Server.ReplFailure do
  @moduledoc false

  alias Brood.Server.Paths

  @max_files 500
  @owned ~r/^failed-\d+-\d+\.exs$/

  def persist(agent_id, source) when is_binary(source) do
    directory = directory(agent_id)

    # The millisecond stamp is not fine-grained enough to order two failures
    # from the same eval burst, and plain unique_integer/1 is unique but NOT
    # increasing - so "newest first" was a coin flip within a millisecond.
    # :monotonic makes the tiebreaker order-preserving.
    filename =
      "failed-#{System.system_time(:millisecond)}-#{System.unique_integer([:positive, :monotonic])}.exs"

    path = Path.join(directory, filename)
    temporary = path <> ".tmp"

    with :ok <- File.mkdir_p(directory),
         :ok <- File.chmod(directory, 0o700),
         :ok <- File.write(temporary, source, [:binary, :exclusive]),
         :ok <- File.chmod(temporary, 0o600),
         :ok <- File.rename(temporary, path) do
      cleanup(directory, path)
      {:ok, path}
    else
      {:error, reason} ->
        File.rm(temporary)
        {:error, reason}
    end
  end

  @doc "The most recent persisted failure for this agent: {:ok, path, source}."
  def latest(agent_id) do
    case list(agent_id, 1) do
      [%{path: path}] ->
        case File.read(path) do
          {:ok, source} -> {:ok, path, source}
          {:error, reason} -> {:error, reason}
        end

      [] ->
        {:error, :no_failed_eval}
    end
  end

  @doc """
  Recent persisted failures for this agent, newest first, as
  `%{path: path, failed_at: DateTime, preview: first_two_lines}`.
  """
  def list(agent_id, limit \\ 5) when is_integer(limit) and limit > 0 do
    directory = directory(agent_id)

    case File.ls(directory) do
      {:ok, files} ->
        files
        |> Enum.filter(&Regex.match?(@owned, &1))
        |> Enum.sort_by(&numeric_order/1, :desc)
        |> Enum.take(limit)
        |> Enum.map(&entry(Path.join(directory, &1)))

      {:error, _reason} ->
        []
    end
  end

  # A successfully re-run failure is consumed so the same broken script is not
  # left lying around as a live candidate; its source lives on in the
  # transcript.
  def consume(path), do: File.rm(path)

  @doc """
  Whether `path` is one of this agent's own persisted failure scripts. Guards
  consumption so evaluating an ordinary project file never deletes it.
  """
  def own_failure?(agent_id, path) when is_binary(path) do
    Path.dirname(path) == directory(agent_id) and Regex.match?(@owned, Path.basename(path))
  end

  def own_failure?(_agent_id, _path), do: false

  defp numeric_order(filename) do
    [_, millis, unique] = Regex.run(~r/^failed-(\d+)-(\d+)\.exs$/, filename)
    {String.to_integer(millis), String.to_integer(unique)}
  end

  defp entry(path) do
    [_, millis] = Regex.run(~r/^failed-(\d+)-/, Path.basename(path))

    preview =
      case File.read(path) do
        {:ok, source} ->
          source |> String.split("\n") |> Enum.take(2) |> Enum.join("\n")

        {:error, _} ->
          ""
      end

    %{
      path: path,
      failed_at: DateTime.from_unix!(String.to_integer(millis), :millisecond),
      preview: preview
    }
  end

  defp directory(agent_id) do
    owner = if is_binary(agent_id) and agent_id != "", do: agent_id, else: "anonymous"
    Path.join([Paths.state_dir(), "agents", owner, "tmp", "failed-repl"])
  end

  defp cleanup(directory, current) do
    directory
    |> File.ls!()
    |> Enum.filter(&Regex.match?(@owned, &1))
    |> Enum.map(&Path.join(directory, &1))
    |> Enum.reject(&(&1 == current))
    |> Enum.sort()
    |> Enum.drop(-(@max_files - 1))
    |> Enum.each(&File.rm/1)
  rescue
    _ -> :ok
  end
end
