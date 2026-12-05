defmodule Brood.Server.MCP.Config do
  @moduledoc false

  @default_timeout_seconds 30

  def load(path) when is_binary(path) do
    case File.read(path) do
      {:ok, contents} -> decode(contents)
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, "read MCP config: #{:file.format_error(reason)}"}
    end
  end

  def load_contents(contents) when is_binary(contents), do: decode(contents)

  def validate(id, value) when is_binary(id) and is_map(value) do
    value = Map.new(value, fn {key, item} -> {to_string(key), item} end)
    server(id, value)
  end

  def resolve_environment(config) when is_map(config) do
    with {:ok, command} <- interpolate(config.command),
         {:ok, args} <- interpolate_values(config.args),
         {:ok, env} <- interpolate_environment(config.env),
         {:ok, cwd} <- interpolate_optional(config.cwd) do
      {:ok, %{config | command: command, args: args, env: env, cwd: cwd}}
    end
  end

  def save(path, servers) when is_binary(path) and is_list(servers) do
    document = %{
      "servers" =>
        Map.new(servers, fn server ->
          {server.id,
           %{
             "command" => server.command,
             "args" => server.args,
             "env" => server.env,
             "cwd" => server.cwd,
             "timeout_seconds" => div(server.timeout_ms, 1_000)
           }}
        end)
    }

    directory = Path.dirname(path)
    temporary = Path.join(directory, ".mcp-#{System.unique_integer([:positive])}.json")

    result =
      with :ok <- File.mkdir_p(directory),
           {:ok, contents} <- Jason.encode(document, pretty: true),
           :ok <- File.write(temporary, contents <> "\n", [:write, :binary, :exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           {:ok, io} <- File.open(temporary, [:read, :binary]),
           :ok <- :file.sync(io),
           :ok <- File.close(io),
           :ok <- File.rename(temporary, path) do
        :ok
      end

    if result != :ok, do: File.rm(temporary)
    result
  end

  def public(server) do
    %{
      id: server.id,
      command: server.command,
      args: server.args,
      env: server.env,
      cwd: server.cwd,
      timeout_seconds: div(server.timeout_ms, 1_000)
    }
  end

  defp decode(contents) do
    with {:ok, document} <- Jason.decode(contents),
         {:ok, servers} <- server_entries(document) do
      servers
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce_while({:ok, []}, fn {id, value}, {:ok, configured} ->
        case server(id, value) do
          {:ok, nil} -> {:cont, {:ok, configured}}
          {:ok, config} -> {:cont, {:ok, [config | configured]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, configured} -> {:ok, Enum.reverse(configured)}
        error -> error
      end
    else
      {:error, %Jason.DecodeError{} = error} ->
        {:error, "decode MCP config: #{Exception.message(error)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp server_entries(%{"servers" => servers}) when is_map(servers), do: {:ok, servers}
  defp server_entries(%{"mcpServers" => servers}) when is_map(servers), do: {:ok, servers}
  defp server_entries(_), do: {:error, "MCP config must contain a servers object"}

  defp server(id, value) when is_binary(id) and is_map(value) do
    if value["enabled"] == false or value["disabled"] == true do
      {:ok, nil}
    else
      command = value["command"]
      args = Map.get(value, "args", [])
      env = Map.get(value, "env", %{})
      cwd = blank_to_nil(value["cwd"])
      timeout_seconds = Map.get(value, "timeout_seconds", @default_timeout_seconds)

      cond do
        String.trim(id) == "" ->
          {:error, "MCP server id cannot be empty"}

        not Regex.match?(~r/^[A-Za-z0-9_-]+$/, String.trim(id)) ->
          {:error,
           "MCP server #{inspect(id)} id may contain only letters, digits, underscores, and hyphens"}

        not is_binary(command) or String.trim(command) == "" ->
          {:error, "MCP server #{inspect(id)} must have a command"}

        not (is_list(args) and Enum.all?(args, &is_binary/1)) ->
          {:error, "MCP server #{inspect(id)} args must be strings"}

        not valid_env?(env) ->
          {:error, "MCP server #{inspect(id)} env must contain string values"}

        not (is_nil(cwd) or is_binary(cwd)) ->
          {:error, "MCP server #{inspect(id)} cwd must be a string"}

        not (is_integer(timeout_seconds) and timeout_seconds > 0 and timeout_seconds <= 600) ->
          {:error, "MCP server #{inspect(id)} timeout_seconds must be between 1 and 600"}

        true ->
          {:ok,
           %{
             id: String.trim(id),
             command: String.trim(command),
             args: args,
             env: env,
             cwd: cwd,
             timeout_ms: timeout_seconds * 1_000
           }}
      end
    end
  end

  defp server(id, _value), do: {:error, "MCP server #{inspect(id)} must be an object"}

  defp valid_env?(env) when is_map(env) do
    Enum.all?(env, fn {key, value} -> is_binary(key) and is_binary(value) end)
  end

  defp valid_env?(_env), do: false

  defp interpolate_values(values) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, resolved} ->
      case interpolate(value) do
        {:ok, value} -> {:cont, {:ok, [value | resolved]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp interpolate_environment(environment) do
    environment
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, resolved} ->
      case interpolate(value) do
        {:ok, value} -> {:cont, {:ok, Map.put(resolved, key, value)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp interpolate_optional(nil), do: {:ok, nil}
  defp interpolate_optional(value), do: interpolate(value)

  defp interpolate(value) when is_binary(value) do
    case Brood.Server.Secrets.expand(value) do
      {:ok, expanded, _injected} ->
        {:ok, expanded}

      {:error, {:missing, name}} ->
        {:error, "MCP secret or environment variable #{inspect(name)} is not set"}
    end
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value
end
