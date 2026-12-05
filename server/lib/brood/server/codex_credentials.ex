defmodule Brood.Server.CodexCredentials do
  @moduledoc false

  use GenServer

  require Logger

  @refresh_interval_ms :timer.minutes(1)
  @refresh_window_seconds 5 * 60
  @fallback_refresh_days 8
  @token_endpoint "https://auth.openai.com/oauth/token"
  @client_id "app_EMoamEEZ73f0CkXaXp7hrann"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def resolve do
    with {:ok, document} <- read_document(),
         {:ok, document} <- refresh_if_expiring(document) do
      credential(document)
    end
  end

  @doc false
  def refresh_if_needed do
    :global.trans({__MODULE__, path()}, fn ->
      with {:ok, document} <- read_document() do
        if token_expiring?(document), do: refresh(document), else: :ok
      end
    end)
  end

  @doc false
  def refresh_after_unauthorized(%{access_token: rejected_access_token}) do
    :global.trans({__MODULE__, path()}, fn ->
      with {:ok, document} <- read_document() do
        current_access_token = get_in(document, ["tokens", "access_token"])

        if current_access_token == rejected_access_token do
          refresh(document)
        else
          :ok
        end
      end
    end)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @refresh_interval_ms)
    Process.send_after(self(), :refresh, Keyword.get(opts, :initial_delay_ms, 0))
    {:ok, %{interval: interval, terminal_failure: nil}}
  end

  @impl true
  def handle_info(:refresh, %{interval: interval} = state) do
    fingerprint = credential_fingerprint()

    state =
      if state.terminal_failure == fingerprint and not is_nil(fingerprint) do
        state
      else
        case refresh_if_needed() do
          :ok ->
            %{state | terminal_failure: nil}

          {:error, :enoent} ->
            %{state | terminal_failure: nil}

          {:error, reason} ->
            terminal? = terminal_refresh_failure?(reason)

            Logger.warning(
              "Codex credential refresh failed: #{reason}" <>
                if(terminal?,
                  do: "; automatic retries paused until the Codex login changes",
                  else: ""
                )
            )

            %{state | terminal_failure: if(terminal?, do: fingerprint, else: nil)}
        end
      end

    Process.send_after(self(), :refresh, interval)
    {:noreply, state}
  end

  defp credential_fingerprint do
    case File.read(path()) do
      {:ok, contents} -> {:file, :crypto.hash(:sha256, contents)}
      _ -> nil
    end
  end

  defp terminal_refresh_failure?(reason) when is_binary(reason) do
    reason in [
      "token endpoint returned HTTP 400",
      "token endpoint returned HTTP 401",
      "token endpoint returned HTTP 403",
      "could not read Codex credentials"
    ] or String.starts_with?(reason, "Codex login has no refresh token")
  end

  defp terminal_refresh_failure?(_reason), do: false

  defp refresh_if_expiring(document) do
    if token_expiring?(document) do
      with :ok <- refresh_if_needed(), do: read_document()
    else
      {:ok, document}
    end
  end

  defp credential(%{
         "auth_mode" => "chatgpt",
         "tokens" => %{"access_token" => access_token, "account_id" => account_id}
       })
       when is_binary(access_token) and access_token != "" and is_binary(account_id) and
              account_id != "" do
    {:ok,
     %{
       type: :oauth,
       key: access_token,
       access_token: access_token,
       account_id: account_id,
       source: :codex_login
     }}
  end

  defp credential(%{"auth_mode" => auth_mode}) when auth_mode != "chatgpt",
    do: {:error, "Codex is not logged in with a ChatGPT account"}

  defp credential(_document), do: {:error, "could not read Codex credentials"}

  defp read_document do
    with {:ok, contents} <- File.read(path()),
         {:ok, document} when is_map(document) <- Jason.decode(contents) do
      {:ok, document}
    else
      {:error, :enoent} -> {:error, :enoent}
      _ -> {:error, "could not read Codex credentials"}
    end
  end

  defp token_expiring?(%{"tokens" => %{"access_token" => access_token}} = document)
       when is_binary(access_token) do
    case jwt_expiration(access_token) do
      {:ok, expires_at} -> expires_at <= System.system_time(:second) + @refresh_window_seconds
      :error -> stale_last_refresh?(document["last_refresh"])
    end
  end

  defp token_expiring?(_document), do: false

  defp jwt_expiration(token) do
    with [_header, payload, _signature] <- String.split(token, "."),
         {:ok, decoded} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"exp" => expires_at}} when is_integer(expires_at) <- Jason.decode(decoded) do
      {:ok, expires_at}
    else
      _ -> :error
    end
  end

  defp stale_last_refresh?(last_refresh) when is_binary(last_refresh) do
    with {:ok, refreshed_at, _offset} <- DateTime.from_iso8601(last_refresh) do
      DateTime.compare(
        refreshed_at,
        DateTime.add(DateTime.utc_now(), -@fallback_refresh_days, :day)
      ) == :lt
    else
      _ -> false
    end
  end

  defp stale_last_refresh?(_last_refresh), do: false

  defp refresh(%{"tokens" => %{"refresh_token" => refresh_token}} = document)
       when is_binary(refresh_token) and refresh_token != "" do
    with {:ok, response} when is_map(response) <- request_refresh(refresh_token),
         access_token when is_binary(access_token) and access_token != "" <-
           response["access_token"],
         :ok <- write_document(update_document(document, response)) do
      :ok
    else
      nil -> {:error, "Codex token endpoint did not return an access token"}
      {:error, reason} -> {:error, format_error(reason)}
      _ -> {:error, "Codex token endpoint did not return an access token"}
    end
  end

  defp refresh(_document) do
    {:error,
     "Codex login has no refresh token; set `cli_auth_credentials_store = \"file\"` in ~/.codex/config.toml, then run `codex logout` and `codex login --device-auth`"}
  end

  defp request_refresh(refresh_token) do
    refresh = Application.get_env(:brood_server, :codex_oauth_refresh, &default_refresh/1)

    try do
      refresh.(refresh_token)
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp default_refresh(refresh_token) do
    endpoint = System.get_env("CODEX_REFRESH_TOKEN_URL_OVERRIDE", @token_endpoint)
    client_id = System.get_env("CODEX_APP_SERVER_LOGIN_CLIENT_ID", @client_id)

    case Req.post(
           url: endpoint,
           json: %{
             client_id: client_id,
             grant_type: "refresh_token",
             refresh_token: refresh_token
           }
         ) do
      {:ok, %Req.Response{status: status, body: body}}
      when status in 200..299 and is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, "token endpoint returned HTTP #{status}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_document(%{"tokens" => tokens} = document, response) do
    updated_tokens =
      tokens
      |> put_if_present("id_token", response["id_token"])
      |> put_if_present("access_token", response["access_token"])
      |> put_if_present("refresh_token", response["refresh_token"])

    document
    |> Map.put("tokens", updated_tokens)
    |> Map.put(
      "last_refresh",
      DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    )
  end

  defp put_if_present(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp put_if_present(map, _key, _value), do: map

  defp write_document(document) do
    directory = Path.dirname(path())
    temporary = Path.join(directory, ".auth-#{System.unique_integer([:positive])}.json")

    result =
      with {:ok, contents} <- Jason.encode(document, pretty: true),
           :ok <- File.write(temporary, contents <> "\n", [:write, :binary, :exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           {:ok, io} <- File.open(temporary, [:read, :binary]),
           :ok <- :file.sync(io),
           :ok <- File.close(io),
           :ok <- File.rename(temporary, path()) do
        :ok
      end

    if result != :ok, do: File.rm(temporary)
    result
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp path, do: Brood.Server.Credentials.codex_path()
end
