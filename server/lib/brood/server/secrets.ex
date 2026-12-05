defmodule Brood.Server.Secrets do
  @moduledoc false

  # Agent-blind secret vault. Values live in $BROOD_STATE_DIR/secrets.json
  # (0600, directory 0700) and are resolved only by trusted server paths
  # (MCP interpolation, the secret.submit handler). The Brood.* REPL API
  # never returns a value.

  @name_re ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  @max_name 64
  @max_value 8192

  def path, do: Path.join(Brood.Server.Paths.state_dir(), "secrets.json")

  def valid_name?(name) when is_binary(name) do
    String.length(name) in 1..@max_name and Regex.match?(@name_re, name)
  end

  def valid_name?(_), do: false

  @doc "Stores a secret. `meta` may carry `:prompt`. Never logs the value."
  def put(name, value, meta \\ %{})

  def put(name, value, meta) when is_binary(name) and is_binary(value) and is_map(meta) do
    value = String.trim(value)

    cond do
      not valid_name?(name) ->
        {:error, "secret name must be an env-style identifier"}

      value == "" ->
        {:error, "the secret cannot be empty"}

      byte_size(value) > @max_value ->
        {:error, "the secret is too long"}

      true ->
        with {:ok, entries} <- entries_for_write() do
          entry = %{
            "value" => value,
            "prompt" => prompt_of(meta),
            "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()
          }

          write(Map.put(entries, name, entry))
        end
    end
  end

  def put(_name, _value, _meta), do: {:error, "invalid secret"}

  def delete(name) when is_binary(name) do
    with {:ok, entries} <- entries_for_write() do
      if Map.has_key?(entries, name) do
        write(Map.delete(entries, name))
      else
        {:error, "unknown secret: #{name}"}
      end
    end
  end

  def delete(_), do: {:error, "invalid secret name"}

  def exists?(name) when is_binary(name) do
    match?({:ok, _}, fetch(name))
  end

  def exists?(_), do: false

  @doc "Internal: the raw value. Not part of the agent-facing Brood API."
  def fetch(name) when is_binary(name) do
    case entries() do
      {:ok, entries} ->
        case entries[name] do
          %{"value" => value} when is_binary(value) and value != "" -> {:ok, value}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  def fetch(_), do: :error

  @doc "Vault first, then the process environment. Never invents a value."
  def resolve(name) when is_binary(name) do
    case fetch(name) do
      {:ok, value} -> {:ok, value}
      :error -> System.fetch_env(name)
    end
  end

  def resolve(_), do: :error

  @placeholder_re ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/
  @redact_min_bytes 4

  @doc """
  Expands `${NAME}` placeholders via `resolve/1` (vault first, then process env).

  Returns `{:ok, expanded, injected}` where `injected` is `{name, value}`
  pairs that were substituted. Fails closed on the first unresolved name:
  `{:error, {:missing, name}}`.
  """
  def expand(value) when is_binary(value) do
    names =
      @placeholder_re
      |> Regex.scan(value, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()

    case resolve_all(names) do
      {:ok, pairs} ->
        lookup = Map.new(pairs)

        expanded =
          Regex.replace(@placeholder_re, value, fn _match, name -> Map.fetch!(lookup, name) end)

        {:ok, expanded, pairs}

      {:error, _} = error ->
        error
    end
  end

  def expand(_), do: {:error, :invalid_env}

  @doc """
  Builds a child-process environment from `env` pairs (values may contain
  `${NAME}`) and an optional list of `secrets` names to inject.

  Returns `{:ok, env, redactions}` where `redactions` are `{name, value}`
  pairs taken from the vault or process environment. The caller must redact
  those values from anything that returns to an agent. Explicit `env` entries
  override injected `secrets` of the same name.
  """
  def child_env(env, secrets \\ [])

  def child_env(env, secrets) when is_list(env) and is_list(secrets) do
    with {:ok, secret_pairs, secret_redactions} <- resolve_named(secrets),
         {:ok, env_pairs, env_redactions} <- expand_pairs(env) do
      overridden = MapSet.new(env_pairs, &elem(&1, 0))

      kept_secret_redactions =
        Enum.reject(secret_redactions, fn {name, _value} -> name in overridden end)

      merged =
        Enum.reduce(env_pairs, secret_pairs, fn {name, value}, acc ->
          List.keystore(acc, name, 0, {name, value})
        end)

      {:ok, merged, kept_secret_redactions ++ env_redactions}
    end
  end

  def child_env(_env, _secrets), do: {:error, :invalid_env}

  @doc """
  Replaces injected secret values in `text` with `[redacted:NAME]`.

  Short values (under 4 bytes) are left alone so a one-character secret
  cannot wipe ordinary command output. Longest values are replaced first.
  """
  def redact(text, redactions) when is_binary(text) and is_list(redactions) do
    redactions
    |> Enum.uniq_by(fn {name, value} -> {name, value} end)
    |> Enum.reject(fn
      {_name, value} when is_binary(value) -> byte_size(value) < @redact_min_bytes
      _ -> true
    end)
    |> Enum.sort_by(fn {_name, value} -> -byte_size(value) end)
    |> Enum.reduce(text, fn {name, value}, acc ->
      String.replace(acc, value, "[redacted:#{name}]")
    end)
  end

  def redact(text, _redactions), do: text

  defp resolve_all(names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case resolve(name) do
        {:ok, value} -> {:cont, {:ok, [{name, value} | acc]}}
        :error -> {:halt, {:error, {:missing, name}}}
      end
    end)
  end

  defp resolve_named(names) do
    Enum.reduce_while(names, {:ok, [], []}, fn name, {:ok, env, redactions} ->
      cond do
        not valid_name?(name) ->
          {:halt, {:error, {:invalid_name, name}}}

        true ->
          case resolve(name) do
            {:ok, value} ->
              {:cont, {:ok, env ++ [{name, value}], redactions ++ [{name, value}]}}

            :error ->
              {:halt, {:error, {:missing, name}}}
          end
      end
    end)
  end

  defp expand_pairs(pairs) do
    Enum.reduce_while(pairs, {:ok, [], []}, fn
      {name, value}, {:ok, env, redactions} when is_binary(value) ->
        case expand(value) do
          {:ok, expanded, injected} ->
            {:cont, {:ok, env ++ [{stringify(name), expanded}], redactions ++ injected}}

          {:error, _} = error ->
            {:halt, error}
        end

      {name, value}, {:ok, env, redactions} ->
        {:cont, {:ok, env ++ [{stringify(name), value}], redactions}}

      _other, _acc ->
        {:halt, {:error, :invalid_env}}
    end)
  end

  defp stringify(name) when is_binary(name), do: name
  defp stringify(name) when is_atom(name), do: Atom.to_string(name)
  defp stringify(name), do: to_string(name)

  @doc "Names and metadata only. Values are stripped."
  def list do
    case entries() do
      {:ok, entries} ->
        entries
        |> Enum.map(fn {name, entry} -> public_entry(name, entry) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(& &1.name)

      _ ->
        []
    end
  end

  defp public_entry(name, entry) when is_binary(name) and is_map(entry) do
    %{
      name: name,
      prompt: blank_to_nil(entry["prompt"] || entry[:prompt]),
      created_at: entry["created_at"] || entry[:created_at]
    }
  end

  defp public_entry(_name, _entry), do: nil

  defp prompt_of(meta) do
    cond do
      is_binary(meta[:prompt]) -> String.trim(meta[:prompt])
      is_binary(meta["prompt"]) -> String.trim(meta["prompt"])
      true -> nil
    end
    |> case do
      "" -> nil
      other -> other
    end
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp entries do
    case File.read(path()) do
      {:ok, contents} -> decode_entries(contents)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, "could not read secret store: #{inspect(reason)}"}
    end
  end

  defp entries_for_write do
    case entries() do
      {:ok, entries} -> {:ok, entries}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_entries(contents) do
    case Jason.decode(contents) do
      {:ok, entries} when is_map(entries) -> {:ok, entries}
      {:ok, _} -> {:error, "secret store must be a JSON object"}
      {:error, error} -> {:error, "secret store is not valid JSON: #{Exception.message(error)}"}
    end
  end

  defp write(entries) do
    directory = Path.dirname(path())
    temporary = Path.join(directory, ".secrets-#{System.unique_integer([:positive])}.json")

    result =
      with :ok <- File.mkdir_p(directory),
           :ok <- File.chmod(directory, 0o700),
           {:ok, contents} <- Jason.encode(entries, pretty: true),
           :ok <- File.write(temporary, contents <> "\n", [:write, :binary, :exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           {:ok, io} <- File.open(temporary, [:read, :binary]),
           :ok <- :file.sync(io),
           :ok <- File.close(io),
           :ok <- File.rename(temporary, path()) do
        :ok
      end

    if result != :ok, do: File.rm(temporary)

    case result do
      :ok -> :ok
      {:error, reason} when is_atom(reason) -> {:error, :file.format_error(reason)}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end
end
