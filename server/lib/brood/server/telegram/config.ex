defmodule Brood.Server.Telegram.Config do
  @moduledoc false

  alias Brood.Server.Paths

  @enabled_values ["1", "true", "yes", "on"]

  def load do
    config = file_config()

    if enabled?(config) do
      with {:ok, token} <- read_token(token_source(config)),
           {:ok, allowed_user_ids} <- allowed_user_ids(config) do
        {:ok,
         token: token,
         allowed_user_ids: allowed_user_ids,
         state_dir: Path.join(Paths.state_dir(), "telegram")}
      end
    else
      :disabled
    end
  end

  def status do
    config = file_config()
    enabled = enabled?(config)
    source = token_source(config)
    token_result = read_token(source)
    ids_result = allowed_user_ids(config)
    configured = match?({:ok, _}, token_result) and match?({:ok, _}, ids_result)

    detail =
      if enabled and not configured do
        [error_detail(ids_result), error_detail(token_result)]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("; ")
      else
        ""
      end

    ids = if match?({:ok, _}, ids_result), do: elem(ids_result, 1), else: []

    %{
      enabled: enabled,
      configured: configured,
      detail: detail,
      config: %{allowed_user_ids: ids, token_source: source}
    }
  end

  def configure(config) when is_map(config) do
    with :ok <- reject_inline_token(config),
         {:ok, ids} <- configured_allowed_user_ids(config),
         {:ok, token_file} <- configured_token_file(config),
         :ok <- validate_token_file(token_file),
         :ok <- write_config(ids, token_file, true) do
      :ok
    end
  end

  def configure(_config), do: {:error, "config must be an object"}

  def disable do
    config = file_config()

    ids =
      case allowed_user_ids(config) do
        {:ok, ids} -> ids
        {:error, _reason} -> []
      end

    token_file = explicit_token_file(config)
    write_config(ids, token_file, false)
  end

  def canonical_path, do: Path.join(Paths.state_dir(), "settings.json")

  def legacy_path, do: Path.join([Paths.state_dir(), "telegram", "config.json"])
  def legacy_backup_path, do: legacy_path() <> ".pre-settings-migration"

  def migrate do
    with {:ok, settings} <- read_settings() do
      if canonical_telegram?(settings) do
        :ok
      else
        migrate_legacy(settings)
      end
    end
  end

  defp file_config do
    case read_settings() do
      {:ok, %{"channels" => %{"telegram" => config}}} when is_map(config) -> config
      {:ok, _settings} -> legacy_config()
      {:error, _reason} -> %{}
    end
  end

  defp read_settings do
    case File.read(canonical_path()) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, settings} when is_map(settings) -> {:ok, settings}
          _ -> {:error, "settings.json must contain a JSON object"}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, "cannot read settings.json: #{:file.format_error(reason)}"}
    end
  end

  defp canonical_telegram?(%{"channels" => channels}) when is_map(channels),
    do: Map.has_key?(channels, "telegram")

  defp canonical_telegram?(_settings), do: false

  defp legacy_config do
    case read_legacy() do
      {:ok, config} -> config
      _ -> %{}
    end
  end

  defp read_legacy do
    case File.read(legacy_path()) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, config} when is_map(config) -> {:ok, config}
          _ -> {:error, "legacy Telegram config must contain a JSON object"}
        end

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        {:error, "cannot read legacy Telegram config: #{:file.format_error(reason)}"}
    end
  end

  defp migrate_legacy(settings) do
    case File.read(legacy_path()) do
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, "cannot read legacy Telegram config: #{:file.format_error(reason)}"}

      {:ok, bytes} ->
        with :ok <- ensure_legacy_backup(bytes),
             {:ok, legacy} <- decode_legacy(bytes) do
          enabled = legacy["enabled"] == true

          with {:ok, ids} <- migration_allowed_user_ids(legacy, enabled),
               {:ok, telegram} <- migration_config(legacy, enabled, ids) do
            put_telegram(settings, telegram)
          end
        end
    end
  end

  defp decode_legacy(bytes) do
    case Jason.decode(bytes) do
      {:ok, config} when is_map(config) -> {:ok, config}
      _ -> {:error, "legacy Telegram config must contain a JSON object"}
    end
  end

  defp ensure_legacy_backup(bytes) do
    backup = legacy_backup_path()

    case File.lstat(backup) do
      {:ok, %{type: :regular}} ->
        :ok

      {:ok, _stat} ->
        {:error, "legacy Telegram backup path is not a regular file: #{backup}"}

      {:error, :enoent} ->
        publish_legacy_backup(backup, bytes)

      {:error, reason} ->
        {:error, "cannot inspect legacy Telegram backup: #{:file.format_error(reason)}"}
    end
  end

  defp publish_legacy_backup(backup, bytes) do
    temp = backup <> ".tmp-#{System.unique_integer([:positive])}"

    result =
      with :ok <- File.write(temp, bytes, [:binary, :exclusive]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- publish_backup_link(temp, backup) do
        :ok
      else
        {:error, reason} when is_atom(reason) ->
          {:error, "cannot create legacy Telegram backup: #{:file.format_error(reason)}"}

        {:error, _reason} = error ->
          error
      end

    File.rm(temp)
    result
  end

  defp publish_backup_link(temp, backup) do
    case File.ln(temp, backup) do
      :ok ->
        :ok

      {:error, :eexist} ->
        case File.lstat(backup) do
          {:ok, %{type: :regular}} -> :ok
          _ -> {:error, "legacy Telegram backup path is not a regular file: #{backup}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp migration_allowed_user_ids(config, false) do
    case configured_ids_value(config) do
      nil -> {:ok, []}
      value -> normalize_allowed_user_ids(value)
    end
  end

  defp migration_allowed_user_ids(config, true),
    do: config |> configured_ids_value() |> normalize_allowed_user_ids()

  defp migration_config(legacy, enabled, ids) do
    token_file = legacy["token_file"] || default_token_file_setting()

    if is_binary(token_file) and token_file != "" do
      {:ok,
       %{
         "enabled" => enabled,
         "allowed_user_ids" => ids,
         "token_file" => token_file
       }}
    else
      {:error, "legacy token_file must be a path"}
    end
  end

  defp enabled?(config) do
    case System.get_env("BROOD_TELEGRAM_ENABLED") do
      nil -> config["enabled"] == true
      value -> String.downcase(String.trim(value)) in @enabled_values
    end
  end

  defp token_source(config) do
    configured = explicit_token_file(config) || default_token_file_setting()
    System.get_env("BROOD_TELEGRAM_TOKEN_FILE") || expand_token_file(configured)
  end

  defp default_token_file_setting, do: Path.join("credentials", "telegram-token")

  defp expand_token_file(path) do
    if Path.type(path) == :absolute, do: path, else: Path.join(Paths.state_dir(), path)
  end

  defp explicit_token_file(config) do
    case config["token_file"] do
      path when is_binary(path) and path != "" -> path
      _ -> nil
    end
  end

  defp read_token(path) do
    case File.read(path) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> {:error, "token file is empty: #{path}"}
          token -> {:ok, token}
        end

      {:error, reason} ->
        {:error, "cannot read token file #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp allowed_user_ids(config) do
    value =
      case System.get_env("BROOD_TELEGRAM_ALLOWED_USER_IDS") do
        nil -> System.get_env("BROOD_TELEGRAM_ALLOWED_USER_ID") || configured_ids_value(config)
        plural -> plural
      end

    normalize_allowed_user_ids(value)
  end

  defp configured_ids_value(config) do
    cond do
      Map.has_key?(config, "allowed_user_ids") -> config["allowed_user_ids"]
      Map.has_key?(config, "allowed_user_id") -> [config["allowed_user_id"]]
      true -> nil
    end
  end

  defp reject_inline_token(config) do
    if Enum.any?(["token", :token, "bot_token", :bot_token], &Map.has_key?(config, &1)) do
      {:error, "token content is not accepted; provide token_file instead"}
    else
      :ok
    end
  end

  defp configured_allowed_user_ids(config) do
    value =
      Map.get(config, "allowed_user_ids") ||
        Map.get(config, :allowed_user_ids) ||
        Map.get(config, "allowed_user_id") ||
        Map.get(config, :allowed_user_id)

    normalize_allowed_user_ids(value)
  end

  defp normalize_allowed_user_ids(nil),
    do: {:error, "allowed_user_ids must contain at least one positive integer"}

  defp normalize_allowed_user_ids(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> normalize_allowed_user_ids()
  end

  defp normalize_allowed_user_ids(value) when is_integer(value),
    do: normalize_allowed_user_ids([value])

  defp normalize_allowed_user_ids(values) when is_list(values) do
    with {:ok, ids} <- parse_ids(values),
         :ok <- validate_ids(ids) do
      {:ok, ids}
    end
  end

  defp normalize_allowed_user_ids(_value),
    do: {:error, "allowed_user_ids must be a list of positive integers"}

  defp parse_ids(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, ids} ->
      case parse_id(value) do
        {:ok, id} -> {:cont, {:ok, ids ++ [id]}}
        :error -> {:halt, {:error, "allowed_user_ids must be a list of positive integers"}}
      end
    end)
  end

  defp parse_id(id) when is_integer(id) and id > 0, do: {:ok, id}

  defp parse_id(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {id, ""} when id > 0 -> {:ok, id}
      _ -> :error
    end
  end

  defp parse_id(_value), do: :error

  defp validate_ids([]),
    do: {:error, "allowed_user_ids must contain at least one positive integer"}

  defp validate_ids(ids) do
    if Enum.uniq(ids) == ids,
      do: :ok,
      else: {:error, "allowed_user_ids must be unique"}
  end

  defp configured_token_file(config) do
    present? =
      Map.has_key?(config, "token_file") or Map.has_key?(config, :token_file)

    value = Map.get(config, "token_file") || Map.get(config, :token_file)

    cond do
      not present? -> {:ok, nil}
      not is_binary(value) or value == "" -> {:error, "token_file must be an absolute path"}
      Path.type(value) != :absolute -> {:error, "token_file must be an absolute path"}
      true -> {:ok, value}
    end
  end

  defp validate_token_file(explicit) do
    source =
      System.get_env("BROOD_TELEGRAM_TOKEN_FILE") || explicit ||
        Path.join([Paths.state_dir(), "credentials", "telegram-token"])

    case read_token(source) do
      {:ok, _token} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_config(ids, token_file, enabled) do
    telegram = %{
      "enabled" => enabled,
      "allowed_user_ids" => ids,
      "token_file" => token_file || default_token_file_setting()
    }

    with {:ok, settings} <- read_settings() do
      put_telegram(settings, telegram)
    end
  end

  defp put_telegram(settings, telegram) do
    channels =
      case settings["channels"] do
        channels when is_map(channels) -> channels
        nil -> %{}
        _other -> :invalid
      end

    if channels == :invalid do
      {:error, "settings.json channels must contain a JSON object"}
    else
      write_settings(Map.put(settings, "channels", Map.put(channels, "telegram", telegram)))
    end
  end

  defp write_settings(settings) do
    path = canonical_path()
    temp = path <> ".tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temp, Jason.encode!(settings) <> "\n"),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(temp)
        {:error, "cannot write settings.json: #{:file.format_error(reason)}"}
    end
  end

  defp error_detail({:error, reason}), do: reason
  defp error_detail(_result), do: nil
end
