defmodule Brood.Server.Credentials do
  @moduledoc false

  # Providers in onboarding order: the ones a new user is most likely to already
  # have a credential for come first.
  @providers [
    "anthropic",
    "openai",
    "google",
    "vertex",
    "meta",
    "openrouter",
    "teamorouter",
    "fireworks",
    "tinfoil",
    "zai",
    "xai",
    "codex",
    "claude_code",
    "muse_code",
    "antigravity",
    "ollama",
    "llamacpp"
  ]

  @services ["typesafe"]

  @env %{
    "openai" => "OPENAI_API_KEY",
    "anthropic" => "ANTHROPIC_API_KEY",
    "google" => "GEMINI_API_KEY",
    "vertex" => "VERTEX_API_KEY",
    "meta" => "META_API_KEY",
    "openrouter" => "OPENROUTER_API_KEY",
    "teamorouter" => "TEAMOROUTER_API_KEY",
    "fireworks" => "FIREWORKS_API_KEY",
    "tinfoil" => "TINFOIL_API_KEY",
    "zai" => "ZAI_API_KEY",
    "xai" => "XAI_API_KEY",
    "ollama" => "OLLAMA_HOST",
    "llamacpp" => "LLAMA_CPP_HOST",
    "typesafe" => "TYPESAFE_API_KEY"
  }

  # Hard bounds on the claude_code auth probe: it runs on the auth-status path,
  # so it must never hang, and must not respawn a subprocess per status call.
  @claude_auth_timeout_ms 5_000
  @claude_auth_cache_ms 30_000

  @consoles %{
    "anthropic" => "console.anthropic.com/settings/keys",
    "openai" => "platform.openai.com/api-keys",
    "google" => "aistudio.google.com/apikey",
    "vertex" => "console.cloud.google.com/vertex-ai",
    "meta" => "dev.meta.ai",
    "openrouter" => "openrouter.ai/keys",
    "teamorouter" => "teamorouter.com",
    "fireworks" => "fireworks.ai/account/api-keys",
    "tinfoil" => "dash.tinfoil.sh",
    "zai" => "z.ai/manage-apikey/apikey-list",
    "xai" => "console.x.ai",
    "codex" => "sign in with a ChatGPT subscription",
    "claude_code" => "sign in with `claude auth login`",
    "muse_code" => "sign in via `muse login`",
    "antigravity" => "sign in with Google via `agy`",
    "ollama" => "local Ollama host (no API key)",
    "llamacpp" => "local llama.cpp host (no API key)",
    "typesafe" => "console.typesafe.ai"
  }

  # Resolution precedence, applied per provider and documented here because the
  # UI reports the winning source back to the user:
  #
  #   1. an explicit entry in $BROOD_STATE_DIR/auth.json (written by `brood login`)
  #   2. the provider's environment variable (@env)
  #   3. another tool's login on this machine: ~/.grok/auth.json for xai
  #
  # "codex" is subscription-only: it authenticates with the ChatGPT bearer in
  # ~/.codex/auth.json and has neither a stored api_key form nor an env var.
  #
  # Stored credentials are authoritative: a malformed or unsupported entry must
  # not silently fall through to an ambient credential for the same provider.
  def resolve(provider) when is_binary(provider) do
    case File.read(path()) do
      {:ok, contents} -> resolve_stored(provider, contents)
      {:error, :enoent} -> resolve_ambient(provider)
      {:error, reason} -> {:error, "could not read credential store: #{inspect(reason)}"}
    end
  end

  def resolve(_), do: {:error, "invalid provider"}

  def resolve_cli("claude_code", executable) when is_binary(executable),
    do: claude_code_credential(executable)

  def resolve_cli("muse_code", executable) when is_binary(executable),
    do: muse_code_credential(executable)

  def resolve_cli("antigravity", executable) when is_binary(executable),
    do: antigravity_credential(executable)

  def providers, do: @providers

  def env_variable(provider) when is_binary(provider), do: @env[provider]

  def console(provider) when is_binary(provider), do: @consoles[provider]

  @doc """
  The OAuth sign-in another CLI on this machine performs on a provider's behalf.

  xAI starts Grok Build's documented device-code flow through `brood login
  xai`; the resulting renewable session is then reused here. Codex is still an
  ambient ChatGPT login because it has no Brood Agent device flow. xAI also accepts
  an API key.
  """
  def external_login("codex"),
    do: %{
      tool: "codex",
      command: "codex login",
      label: "ChatGPT subscription (OAuth)",
      path: codex_path()
    }

  def external_login("xai"),
    do: %{
      tool: "grok",
      command: "brood login xai",
      label: "xAI device sign-in (via Grok Build)",
      path: grok_path()
    }

  # Claude Code owns its own OAuth flow; Brood Agent only reuses the login it performs.
  def external_login("claude_code"),
    do: %{
      tool: "claude",
      command: "claude auth login",
      label: "Claude subscription (Claude Code OAuth)",
      path: claude_credentials_path()
    }

  def external_login("antigravity"),
    do: %{
      tool: "agy",
      command: "agy",
      label: "Google subscription (Antigravity OAuth)",
      path: antigravity_token_path()
    }

  def external_login("muse_code"),
    do: %{
      tool: "muse",
      command: "muse login",
      label: "Meta subscription (Muse Code)",
      path: muse_credentials_path()
    }

  def external_login(provider) when is_binary(provider), do: nil

  def muse_credentials_path do
    System.get_env("MUSE_AUTH_PATH") ||
      Path.join([
        System.get_env("XDG_CONFIG_HOME") || Path.join(home(), ".config"),
        "muse",
        "auth.json"
      ])
  end

  def antigravity_token_path do
    paths = antigravity_token_paths()
    Enum.find(paths, hd(paths), &non_empty_file?/1)
  end

  def antigravity_token_paths do
    case System.get_env("ANTIGRAVITY_HOME") do
      home when is_binary(home) and home != "" ->
        [
          Path.join(home, "antigravity-oauth-token"),
          Path.join(home, "oauth_creds.json"),
          Path.join(home, "antigravity_state.pbtxt")
        ]

      _ ->
        user_home = home()

        [
          Path.join([user_home, ".gemini", "antigravity-cli", "antigravity-oauth-token"]),
          Path.join([user_home, ".gemini", "oauth_creds.json"]),
          Path.join([user_home, ".gemini", "antigravity", "antigravity_state.pbtxt"])
        ]
    end
  end

  defp non_empty_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> size > 0
      _ -> false
    end
  end

  def path, do: Path.join(root(), "auth.json")

  def grok_path,
    do: Path.join(System.get_env("GROK_HOME", Path.join(home(), ".grok")), "auth.json")

  def codex_path,
    do: Path.join(System.get_env("CODEX_HOME", Path.join(home(), ".codex")), "auth.json")

  @doc """
  Reports whether the credential store itself is usable.

  The terminal refuses to start without a provider, so a store that cannot be
  parsed must be distinguishable from a store that is merely empty: the former
  needs remediation, the latter needs onboarding.
  """
  def store_status do
    case File.read(path()) do
      {:error, :enoent} ->
        :missing

      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, entries} when is_map(entries) ->
            :ok

          {:ok, _other} ->
            {:invalid, "#{path()} must contain a JSON object of providers"}

          {:error, error} ->
            {:invalid, "#{path()} is not valid JSON: #{Exception.message(error)}"}
        end

      {:error, reason} ->
        {:invalid, "could not read #{path()}: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Per-provider credential status for onboarding, `/login`, and `doctor`.

  Every entry carries the source that won resolution so the UI can explain
  which credential is in use without the user guessing.
  """
  def status do
    Enum.map(@providers, &provider_status/1)
  end

  def provider_status(provider) when is_binary(provider) do
    base = %{
      provider: provider,
      env: @env[provider],
      console: @consoles[provider],
      oauth: external_login(provider)
    }

    base = Map.put(base, :importable, importable?(provider))

    case resolve(provider) do
      {:ok, %{source: source, type: type} = credential} ->
        # A configured provider can still owe the user an explanation: claude_code
        # reports here whether it is on a subscription login or falling back to a
        # metered API key.
        Map.merge(base, %{
          configured: true,
          source: source,
          type: type,
          detail: Map.get(credential, :detail)
        })

      {:error, reason} ->
        Map.merge(base, %{configured: false, source: nil, type: nil, detail: reason})
    end
  end

  def configured?, do: Enum.any?(status(), & &1.configured)

  @doc """
  The protocol-shaped credential report sent to the terminal.

  It deliberately carries no key material: the terminal needs to know which
  providers are usable and which source won, never the secret itself.
  """
  def report do
    {store, store_error} =
      case store_status() do
        :ok -> {"ok", nil}
        :missing -> {"missing", nil}
        {:invalid, reason} -> {"invalid", reason}
      end

    conversation = status() ++ Enum.map(registered_providers(), &provider_status/1)
    providers = conversation ++ Enum.map(@services, &provider_status/1)

    %{
      providers: providers,
      configured: Enum.any?(conversation, & &1.configured),
      store: store,
      store_error: store_error,
      store_path: path(),
      # Reported so onboarding can name the exact paths it consulted instead of
      # a guess: CODEX_HOME and GROK_HOME move them.
      foreign_logins:
        @providers
        |> Enum.map(&external_login/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.map(&Map.take(&1, [:tool, :label, :path]))
    }
  end

  @doc """
  Stores an API key for `provider`, replacing any existing entry.

  A store that cannot be parsed is preserved as `auth.json.invalid` rather than
  merged into or silently discarded: `brood login` has to stay usable as the
  escape hatch from a corrupt store, and the old bytes may hold the only copy
  of a key.
  """
  def put(provider, key) when is_binary(provider) and is_binary(key) do
    key = String.trim(key)

    cond do
      provider not in @providers and provider not in @services ->
        {:error, "unknown provider: #{provider}"}

      provider in local_providers() ->
        put_local(provider, key)

      is_nil(@env[provider]) ->
        {:error,
         "#{provider} cannot store an API key; it authenticates with a subscription login"}

      key == "" ->
        {:error, "the API key cannot be empty"}

      true ->
        with {:ok, entries} <- entries_for_write() do
          write(Map.put(entries, provider, %{"type" => "api_key", "key" => key}))
        end
    end
  end

  def put(_provider, _key), do: {:error, "invalid credential"}

  @doc """
  The foreign logins that can be imported from a terminal's machine.

  Each entry maps a provider to the credential file another vendor's CLI writes
  and that `resolve/1` already reads. Import exists because a daemon that is not
  on the user's machine can never be reached by running `codex login` there: the
  file lands on the wrong host. Copying it over the authenticated connection is
  the only way a remote daemon gets a subscription credential.
  """
  def importable do
    %{
      "codex" => %{path: &codex_path/0, tool: "codex", label: "ChatGPT subscription (OAuth)"},
      "xai" => %{path: &grok_path/0, tool: "grok", label: "xAI (Grok Build OAuth)"},
      "claude_code" => %{
        path: &claude_credentials_path/0,
        tool: "claude",
        label: "Claude subscription (Claude Code OAuth)"
      },
      "muse_code" => %{
        path: &muse_credentials_path/0,
        tool: "muse",
        label: "Meta subscription (Muse Code)"
      }
    }
  end

  def importable?(provider) when is_binary(provider),
    do: Map.has_key?(importable(), provider)

  def importable?(_), do: false

  @doc """
  Writes a foreign login imported from a terminal's machine.

  The bytes are the vendor's own file, so they are validated as JSON and written
  verbatim rather than reinterpreted: these formats belong to Codex, Grok Build,
  and Claude Code, and re-encoding them here would silently drop fields those
  CLIs depend on (refresh tokens, issuer metadata, account ids).
  """
  def import_foreign(provider, contents) when is_binary(provider) and is_binary(contents) do
    case importable()[provider] do
      nil ->
        {:error, "#{provider} has no importable login"}

      %{path: path_fun} ->
        contents = String.trim(contents)

        case Jason.decode(contents) do
          {:ok, decoded} when is_map(decoded) and map_size(decoded) > 0 ->
            write_foreign(path_fun.(), contents)

          {:ok, _} ->
            {:error, "the imported credential must be a non-empty JSON object"}

          {:error, error} ->
            {:error, "the imported credential is not valid JSON: #{Exception.message(error)}"}
        end
    end
  end

  def import_foreign(_provider, _contents), do: {:error, "invalid credential"}

  @doc "Removes an imported foreign login, leaving stored API keys untouched."
  def delete_foreign(provider) when is_binary(provider) do
    case importable()[provider] do
      nil ->
        {:error, "#{provider} has no importable login"}

      %{path: path_fun} ->
        case File.rm(path_fun.()) do
          :ok -> :ok
          {:error, :enoent} -> {:error, "no imported credential for #{provider}"}
          {:error, reason} -> {:error, :file.format_error(reason)}
        end
    end
  end

  defp write_foreign(path, contents) do
    if refuse_unisolated_test_write?(path) do
      {:error, "refusing to write vendor credentials at #{path} from tests"}
    else
      do_write_foreign(path, contents)
    end
  end

  defp refuse_unisolated_test_write?(path) do
    Application.get_env(:brood_server, :environment) == :test and
      not isolated_test_path?(path)
  end

  defp isolated_test_path?(path) do
    tmp = Path.expand(System.tmp_dir!())
    expanded = Path.expand(path)
    expanded == tmp or String.starts_with?(expanded, tmp <> "/")
  end

  defp do_write_foreign(path, contents) do
    directory = Path.dirname(path)
    temporary = Path.join(directory, ".import-#{System.unique_integer([:positive])}.json")

    result =
      with :ok <- File.mkdir_p(directory),
           :ok <- File.chmod(directory, 0o700),
           :ok <- File.write(temporary, contents <> "\n", [:write, :binary, :exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           {:ok, io} <- File.open(temporary, [:read, :binary]),
           :ok <- :file.sync(io),
           :ok <- File.close(io),
           :ok <- File.rename(temporary, path) do
        :ok
      end

    if result != :ok, do: File.rm(temporary)

    case result do
      :ok ->
        # A cached failure from before the import would otherwise outlive it and
        # keep reporting the provider as broken until the TTL lapsed.
        forget_cached_resolutions()
        :ok

      {:error, reason} when is_atom(reason) ->
        {:error, :file.format_error(reason)}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  # Resolution memoizes failures (a dead Grok refresh token, an absent Claude
  # login) against file identity. An import changes the answer, so the cache is
  # dropped wholesale: it is small, rebuilt on the next call, and a stale "not
  # configured" right after a successful import is the exact confusion this
  # whole feature exists to remove.
  defp forget_cached_resolutions do
    Enum.each(:persistent_term.get(), fn
      {{:brood_grok_refresh_failure, _} = key, _value} -> :persistent_term.erase(key)
      {{:brood_claude_auth_status, _, _} = key, _value} -> :persistent_term.erase(key)
      _other -> :ok
    end)
  end

  @doc "Removes a stored API key. Environment variables are left untouched."
  def delete(provider) when is_binary(provider) do
    with {:ok, entries} <- entries_for_write() do
      if Map.has_key?(entries, provider) do
        write(Map.delete(entries, provider))
      else
        {:error, "no stored credential for #{provider}"}
      end
    end
  end

  def delete(_provider), do: {:error, "invalid provider"}

  defp entries_for_write do
    case File.read(path()) do
      {:error, :enoent} ->
        {:ok, %{}}

      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, entries} when is_map(entries) -> {:ok, entries}
          _ -> quarantine(contents)
        end

      {:error, reason} ->
        {:error, "could not read credential store: #{:file.format_error(reason)}"}
    end
  end

  defp quarantine(contents) do
    backup = path() <> ".invalid"

    case File.write(backup, contents, [:write, :binary]) do
      :ok ->
        File.chmod(backup, 0o600)
        {:ok, %{}}

      {:error, reason} ->
        {:error, "could not preserve the invalid credential store: #{:file.format_error(reason)}"}
    end
  end

  defp write(entries) do
    directory = Path.dirname(path())
    temporary = Path.join(directory, ".auth-#{System.unique_integer([:positive])}.json")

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

  defp resolve_stored(provider, contents) do
    with {:ok, entries} <- Jason.decode(contents) do
      case entries[provider] do
        nil ->
          resolve_ambient(provider)

        %{"type" => "api_key", "key" => key} when is_binary(key) and key != "" ->
          {:ok, %{type: :api_key, key: key, source: :stored}}

        %{"type" => "local", "host" => host} = entry
        when is_binary(host) and host != "" ->
          resolve_local_entry(provider, entry, :stored)

        %{"type" => "openai", "host" => host} = entry
        when is_binary(host) and host != "" ->
          resolve_openai_entry(provider, entry, :stored)

        _ ->
          {:error, "stored credential for #{provider} is invalid or unsupported"}
      end
    else
      _ -> {:error, "credential store is invalid"}
    end
  end

  # The ChatGPT-backed Codex provider has no API-key form: it uses the bearer
  # token that `codex login` writes to ~/.codex/auth.json.
  defp resolve_ambient("codex") do
    case Brood.Server.CodexCredentials.resolve() do
      {:error, :enoent} -> {:error, "Codex is not logged in"}
      result -> result
    end
  end

  # Claude Code remains the authentication boundary: Brood Agent detects the executable
  # but never reads, imports, or brokers its subscription credentials.
  #
  # The binary existing is not evidence that it can authenticate. Brood Agent used to
  # treat `which claude` as "configured", which silently routed subagents onto
  # whatever ANTHROPIC_API_KEY happened to be in the daemon environment and
  # billed the user's metered API account while claiming a subscription. So ask
  # the CLI instead: `claude auth status --json` is local, non-interactive, and
  # answers in milliseconds with the credential the CLI would actually use --
  # including which one wins when both an OAuth login and ANTHROPIC_API_KEY are
  # present (the OAuth login does).
  defp resolve_ambient("antigravity") do
    agy =
      System.get_env("AGY_EXECUTABLE") ||
        System.find_executable("agy") ||
        find_local_agy()

    case agy do
      path when is_binary(path) ->
        resolve_cli("antigravity", path)

      nil ->
        {:error, "Antigravity CLI is not installed; install the `agy` command"}
    end
  end

  defp resolve_ambient("claude_code") do
    case System.find_executable("claude") do
      path when is_binary(path) ->
        resolve_cli("claude_code", path)

      nil ->
        {:error, "Claude Code is not installed; install the `claude` command"}
    end
  end

  defp resolve_ambient("muse_code") do
    muse =
      System.get_env("MUSE_EXECUTABLE") ||
        System.find_executable("muse") ||
        find_local_muse()

    case muse do
      path when is_binary(path) ->
        resolve_cli("muse_code", path)

      nil ->
        {:error, "Muse Code is not installed; install the `muse` command"}
    end
  end

  # Grok Build's authenticated CLI stores its OAuth/OIDC bearer in ~/.grok/auth.json.
  # It is used only when Brood Agent has no explicit xAI credential or XAI_API_KEY.
  defp resolve_ambient("xai") do
    case resolve_environment("xai") do
      {:ok, _credential} = result ->
        result

      {:error, _} ->
        case File.read(grok_path()) do
          {:ok, contents} ->
            cached_grok_resolution(contents)

          {:error, :enoent} ->
            resolve_environment("xai")

          {:error, reason} ->
            {:error, "could not read Grok Build credentials: #{inspect(reason)}"}
        end
    end
  end

  defp resolve_ambient(provider) do
    if provider in local_providers() do
      variable = @env[provider]

      case System.get_env(variable) do
        host when is_binary(host) and host != "" ->
          resolve_local_entry(provider, %{"host" => host}, :environment)

        _ ->
          {:error, "#{provider} is not configured (no #{variable})"}
      end
    else
      resolve_environment(provider)
    end
  end

  # Local servers store a reachable host, not a secret. The dummy `key`
  # keeps Responses adapters on the same credential shape as API-key providers.
  defp resolve_local_entry(provider, %{"host" => host} = entry, source)
       when is_binary(host) do
    case normalize_local_host(host, default_local_host(provider)) do
      {:ok, host} ->
        credential = %{
          type: :local,
          key: provider,
          host: host,
          source: source,
          detail: host
        }

        case entry["default_model"] do
          model when is_binary(model) and model != "" ->
            {:ok, Map.put(credential, :default_model, model)}

          _ ->
            {:ok, credential}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A custom OpenAI-compatible provider: any endpoint speaking the OpenAI
  # protocol (vLLM, LM Studio, a hosted gateway), registered under a chosen id.
  # Unlike a bare local server it may carry an API key and declares which
  # completion protocol and models path it speaks.
  defp resolve_openai_entry(provider, %{"host" => host} = entry, source)
       when is_binary(host) do
    case normalize_local_host(host, host) do
      {:ok, host} ->
        credential = %{
          type: :openai,
          key: openai_entry_key(entry, provider),
          host: host,
          protocol: openai_entry_protocol(entry),
          models_path: entry["models_path"] || "/v1/models",
          source: source,
          detail: host
        }

        credential =
          case entry["label"] do
            label when is_binary(label) and label != "" -> Map.put(credential, :label, label)
            _ -> credential
          end

        case entry["default_model"] do
          model when is_binary(model) and model != "" ->
            {:ok, Map.put(credential, :default_model, model)}

          _ ->
            {:ok, credential}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp openai_entry_key(entry, provider) do
    case entry["key"] do
      key when is_binary(key) and key != "" -> key
      _ -> provider
    end
  end

  defp openai_entry_protocol(entry) do
    case entry["protocol"] do
      "responses" -> :responses
      _ -> :chat_completions
    end
  end

  defp put_local(provider, host) do
    put_local_host(provider, host, %{})
  end

  def put_local_host(provider, host, meta \\ %{})
      when is_binary(provider) and is_binary(host) and is_map(meta) do
    unless provider in local_providers() do
      {:error, "unknown local provider: #{provider}"}
    else
      default = default_local_host(provider)
      host = if String.trim(host) == "", do: default, else: host

      with {:ok, host} <- normalize_local_host(host, default),
           {:ok, entries} <- entries_for_write() do
        entry = %{"type" => "local", "host" => host}

        entry =
          case meta[:default_model] || meta["default_model"] do
            model when is_binary(model) and model != "" ->
              Map.put(entry, "default_model", model)

            _ ->
              entry
          end

        write(Map.put(entries, provider, entry))
      end
    end
  end

  def local_providers, do: ["ollama", "llamacpp"]

  @custom_id ~r/^[a-z0-9][a-z0-9_-]{0,63}$/

  @doc """
  `:ok` when `id` is a legal custom-provider slug that does not collide with a
  built-in. Used by configure so a bad id never hits the network.
  """
  def validate_custom_id(id) when is_binary(id) do
    cond do
      not Regex.match?(@custom_id, id) ->
        {:error, "invalid provider id: use lowercase letters, digits, - or _"}

      id in @providers or id in @services ->
        {:error, "#{id} is a built-in provider; choose a different id"}

      true ->
        :ok
    end
  end

  def validate_custom_id(_),
    do: {:error, "invalid provider id: use lowercase letters, digits, - or _"}

  @doc """
  Registers a custom OpenAI-compatible provider under `id` (vLLM, LM Studio, a
  hosted gateway). `opts` may carry `:key`, `:protocol` (`:chat_completions` or
  `:responses`), `:models_path`, `:label`, and `:default_model`. The id must be a
  slug that does not collide with a built-in provider.
  """
  def put_custom_provider(id, host, opts \\ [])
      when is_binary(id) and is_binary(host) and is_list(opts) do
    cond do
      match?({:error, _}, validate_custom_id(id)) ->
        validate_custom_id(id)

      String.trim(host) == "" ->
        {:error, "a custom provider needs a reachable host URL"}

      true ->
        with {:ok, host} <- normalize_local_host(host, host),
             {:ok, entries} <- entries_for_write() do
          entry =
            %{"type" => "openai", "host" => host}
            |> maybe_put("key", opt_string(opts[:key]))
            |> maybe_put("protocol", custom_protocol(opts[:protocol]))
            |> maybe_put("models_path", opt_string(opts[:models_path]))
            |> maybe_put("label", opt_string(opts[:label]))
            |> maybe_put("default_model", opt_string(opts[:default_model]))

          write(Map.put(entries, id, entry))
        end
    end
  end

  @doc "Provider ids registered as custom OpenAI-compatible endpoints in the store."
  def registered_providers do
    case File.read(path()) do
      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, entries} when is_map(entries) ->
            for {id, %{"type" => "openai"}} <- entries, do: id

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp opt_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp opt_string(_), do: nil

  defp custom_protocol(protocol) when protocol in [:responses, "responses"], do: "responses"

  defp custom_protocol(protocol) when protocol in [:chat_completions, "chat_completions"],
    do: "chat_completions"

  defp custom_protocol(_), do: nil

  def default_local_host("ollama"), do: "http://127.0.0.1:11434"
  def default_local_host("llamacpp"), do: "http://127.0.0.1:8080"
  def default_local_host(_), do: "http://127.0.0.1:11434"

  def normalize_local_host(raw), do: normalize_local_host(raw, default_local_host("ollama"))

  def normalize_local_host(raw, default) when is_binary(raw) and is_binary(default) do
    trimmed = raw |> String.trim() |> String.trim_trailing("/")

    cond do
      trimmed == "" ->
        {:ok, default}

      String.starts_with?(trimmed, "http://") or String.starts_with?(trimmed, "https://") ->
        {:ok, trimmed}

      String.contains?(trimmed, "://") ->
        {:error, "local host must be an http(s) URL or host[:port]"}

      true ->
        {:ok, "http://" <> trimmed}
    end
  end

  def normalize_local_host(_, _), do: {:error, "local host is invalid"}

  defp find_local_agy do
    candidate = Path.expand("~/.local/bin/agy")
    if File.exists?(candidate), do: candidate, else: nil
  end

  defp antigravity_credential(path) do
    if Enum.any?(antigravity_token_paths(), &non_empty_file?/1) do
      {:ok,
       %{
         provider: "antigravity",
         tier: "subsidized",
         type: :external,
         path: path,
         source: :ambient
       }}
    else
      {:error, "Antigravity CLI is not authenticated"}
    end
  end

  defp find_local_muse do
    candidate = Path.expand("~/.local/bin/muse")
    if File.exists?(candidate), do: candidate, else: nil
  end

  defp muse_code_credential(path) do
    cond do
      muse_cli_credentials?() ->
        {:ok,
         %{
           provider: "muse_code",
           type: :external,
           key: nil,
           executable: path,
           source: :muse_code_subscription,
           tier: "subscription",
           detail: "Muse Code credentials found at #{muse_credentials_path()}"
         }}

      ambient_meta_key?() ->
        muse_code_api_key(path, "META_API_KEY", nil)

      true ->
        {:error,
         "Muse Code is installed but has no usable credential and no META_API_KEY for metered API billing"}
    end
  end

  defp muse_cli_credentials? do
    case File.stat(muse_credentials_path()) do
      {:ok, %{size: size}} -> size > 0
      _ -> false
    end
  end

  defp ambient_meta_key? do
    case System.get_env("META_API_KEY") do
      key when is_binary(key) and key != "" -> true
      _ -> false
    end
  end

  defp muse_code_api_key(path, variable, note) do
    detail =
      "not signed in to Muse Code; falling back to your #{variable} (metered API billing)"

    detail = if note, do: detail <> " (#{note})", else: detail

    {:ok,
     %{
       provider: "muse_code",
       type: :external,
       key: nil,
       executable: path,
       source: :muse_code_api_key,
       tier: "default",
       detail: detail
     }}
  end

  defp claude_code_credential(path) do
    case claude_auth_status(path) do
      {:ok, %{"loggedIn" => true, "authMethod" => "api_key"} = status} ->
        claude_code_api_key(path, status["apiKeySource"] || "ANTHROPIC_API_KEY", nil)

      {:ok, %{"loggedIn" => true} = status} ->
        {:ok,
         %{
           type: :external,
           key: nil,
           executable: path,
           source: :claude_code_subscription,
           tier: "subscription",
           detail: "Claude Code signed in" <> claude_account_suffix(status)
         }}

      {:ok, _signed_out} ->
        {:error, "Claude Code is installed but not signed in"}

      {:error, reason} ->
        claude_code_without_status(path, reason)
    end
  end

  # `claude auth status` is a recent subcommand and a probe can also be killed or
  # time out. Degrade to the credential sources that are still identifiable
  # locally rather than back to "the binary exists", and name which one won so a
  # metered fallback never reads as a subscription.
  defp claude_code_without_status(path, reason) do
    cond do
      claude_cli_credentials?() ->
        {:ok,
         %{
           type: :external,
           key: nil,
           executable: path,
           source: :claude_code_credentials,
           tier: "subscription",
           detail: "Claude Code credentials found at #{claude_credentials_path()} (#{reason})"
         }}

      ambient_anthropic_key?() ->
        claude_code_api_key(path, "ANTHROPIC_API_KEY", reason)

      true ->
        {:error, "Claude Code is installed but has no usable credential (#{reason})"}
    end
  end

  # Configured, but on the user's API account: the tier says so, and the detail
  # says why, because this is real money the subscription label would have hidden.
  defp claude_code_api_key(path, variable, note) do
    detail =
      "not signed in to Claude Code; falling back to your #{variable} (metered API billing)"

    detail = if note, do: detail <> " (#{note})", else: detail

    {:ok,
     %{
       type: :external,
       key: nil,
       executable: path,
       source: :claude_code_api_key,
       tier: "default",
       detail: detail
     }}
  end

  defp claude_account_suffix(status) do
    account = status["email"]
    plan = status["subscriptionType"]

    cond do
      is_binary(account) and is_binary(plan) -> " as #{account} (#{plan} subscription)"
      is_binary(account) -> " as #{account}"
      is_binary(plan) -> " (#{plan} subscription)"
      true -> ""
    end
  end

  defp claude_cli_credentials? do
    case File.stat(claude_credentials_path()) do
      {:ok, %{size: size}} -> size > 0
      _ -> false
    end
  end

  defp ambient_anthropic_key? do
    case System.get_env("ANTHROPIC_API_KEY") do
      key when is_binary(key) and key != "" -> true
      _ -> false
    end
  end

  def claude_credentials_path,
    do:
      Path.join(
        System.get_env("CLAUDE_CONFIG_DIR", Path.join(home(), ".claude")),
        ".credentials.json"
      )

  # Resolution runs on every agent summary and metadata default, so a 200ms
  # subprocess cannot ride every call. Cache against the executable's identity
  # and whether an ambient key is present: reinstalling, signing in, or exporting
  # a key all change the answer, and all three change this fingerprint or expire
  # within the short TTL.
  defp claude_auth_status(path) do
    key = {:brood_claude_auth_status, path, claude_probe_fingerprint(path)}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, :miss) do
      {expires_at, result} when expires_at > now ->
        result

      _ ->
        result = probe_claude_auth(path)
        :persistent_term.put(key, {now + @claude_auth_cache_ms, result})
        result
    end
  end

  defp claude_probe_fingerprint(path) do
    stat =
      case File.stat(path, time: :posix) do
        {:ok, %{mtime: mtime, size: size}} -> {mtime, size}
        _ -> :unknown
      end

    {stat, ambient_anthropic_key?()}
  end

  defp probe_claude_auth(path) do
    probe =
      Application.get_env(:brood_server, :claude_code_auth_probe, &default_claude_auth_probe/1)

    try do
      case probe.(path) do
        {:ok, output} when is_binary(output) -> decode_claude_auth(output)
        {:error, reason} when is_binary(reason) -> {:error, reason}
        {:error, reason} -> {:error, inspect(reason)}
        other -> {:error, "unexpected auth probe result: #{inspect(other)}"}
      end
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp decode_claude_auth(output) do
    case Jason.decode(output) do
      {:ok, %{"loggedIn" => _} = status} ->
        {:ok, status}

      _ ->
        {:error, "`claude auth status --json` returned no usable status"}
    end
  end

  # Non-interactive by construction: stdin is /dev/null so a prompting CLI fails
  # instead of wedging the status path, and the deadline is absolute so a
  # dribbling child cannot extend it.
  defp default_claude_auth_probe(path) do
    command =
      "exec " <> claude_shell_quote(path) <> " auth status --json < /dev/null 2>/dev/null"

    port =
      Port.open({:spawn_executable, System.find_executable("sh") || "/bin/sh"}, [
        :binary,
        :exit_status,
        :hide,
        args: ["-c", command]
      ])

    collect_claude_auth(port, "", System.monotonic_time(:millisecond) + claude_auth_timeout_ms())
  end

  defp claude_auth_timeout_ms,
    do: Application.get_env(:brood_server, :claude_code_auth_timeout_ms, @claude_auth_timeout_ms)

  defp collect_claude_auth(port, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        collect_claude_auth(port, acc <> data, deadline)

      {^port, {:exit_status, 0}} ->
        {:ok, acc}

      {^port, {:exit_status, status}} ->
        {:error, "`claude auth status` exited with status #{status}"}
    after
      remaining ->
        kill_claude_probe(port)

        {:error, "`claude auth status` did not answer within #{claude_auth_timeout_ms()}ms"}
    end
  end

  defp kill_claude_probe(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)

      _ ->
        :ok
    end

    Port.close(port)
  rescue
    _error -> :ok
  end

  defp claude_shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  # A dead refresh token fails with the same error until the user logs in
  # again, but resolution runs on every agent summary and metadata default.
  # Cache the failure against the auth file's mtime so one broken login does
  # not turn every status call into a doomed network round-trip; any rewrite
  # of the file (a new `grok login`) invalidates the cache naturally.
  defp cached_grok_resolution(contents) do
    key = {:brood_grok_refresh_failure, File.stat(grok_path(), time: :posix)}

    case :persistent_term.get(key, :miss) do
      :miss ->
        case resolve_grok_build(contents) do
          {:error, _reason} = error ->
            :persistent_term.put(key, error)
            error

          result ->
            result
        end

      cached ->
        cached
    end
  end

  # Grok Build persists an OIDC access token as `key` and a renewable session as
  # `refresh_token`. Access tokens expire, so using `key` alone eventually turns a
  # previously working login into a 403. Refresh an expired (or nearly expired)
  # token before returning it, and atomically retain any rotated refresh token.
  defp resolve_grok_build(contents) do
    with {:ok, entries} <- Jason.decode(contents),
         {issuer, entry} <- grok_entry(entries),
         {:ok, key} <- usable_grok_key(entries, issuer, entry) do
      {:ok, %{type: :oauth, key: key, source: :grok_build}}
    else
      :not_found -> resolve_environment("xai")
      {:error, reason} -> {:error, "could not refresh Grok Build credentials: #{reason}"}
      _ -> resolve_environment("xai")
    end
  end

  defp grok_entry(entries) do
    Enum.find_value(entries, :not_found, fn
      {issuer, %{"key" => key} = entry} when is_binary(issuer) and is_binary(key) and key != "" ->
        {issuer, entry}

      _ ->
        nil
    end)
  end

  defp usable_grok_key(entries, issuer, entry) do
    if grok_token_expiring?(entry) do
      refresh_grok_build(entries, issuer, entry)
    else
      {:ok, entry["key"]}
    end
  end

  defp grok_token_expiring?(%{"expires_at" => expires_at}) when is_binary(expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, expires_at, _offset} ->
        DateTime.compare(expires_at, DateTime.add(DateTime.utc_now(), 60, :second)) != :gt

      _ ->
        false
    end
  end

  defp grok_token_expiring?(_entry), do: false

  defp refresh_grok_build(entries, issuer, %{"refresh_token" => refresh_token} = entry)
       when is_binary(refresh_token) and refresh_token != "" do
    with {:ok, tokens} when is_map(tokens) <- request_grok_refresh(issuer, entry),
         access_token when is_binary(access_token) and access_token != "" <-
           tokens["access_token"],
         updated_entry <- updated_grok_entry(entry, tokens, access_token),
         :ok <- write_grok_build(Map.put(entries, issuer, updated_entry)) do
      {:ok, access_token}
    else
      nil -> {:error, "refresh response did not include an access token"}
      {:error, reason} -> {:error, format_grok_refresh_error(reason)}
      _ -> {:error, "refresh response did not include an access token"}
    end
  end

  defp refresh_grok_build(_entries, _issuer, _entry),
    do: {:error, "login has no refresh token"}

  defp request_grok_refresh(issuer, entry) do
    refresh = Application.get_env(:brood_server, :grok_oauth_refresh, &default_grok_refresh/2)

    try do
      refresh.(issuer, entry)
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp default_grok_refresh(issuer, entry) do
    endpoint = String.trim_trailing(entry["oidc_issuer"] || issuer, "/") <> "/oauth2/token"

    case Req.post(
           url: endpoint,
           form: [
             grant_type: "refresh_token",
             refresh_token: entry["refresh_token"],
             client_id: entry["oidc_client_id"]
           ]
         ) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 and is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, "token endpoint returned HTTP #{status}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp updated_grok_entry(entry, tokens, access_token) do
    entry
    |> Map.put("key", access_token)
    |> Map.put("refresh_token", tokens["refresh_token"] || entry["refresh_token"])
    |> maybe_put_expiry(tokens["expires_in"])
  end

  defp maybe_put_expiry(entry, expires_in) when is_integer(expires_in) and expires_in > 0,
    do:
      Map.put(
        entry,
        "expires_at",
        DateTime.utc_now() |> DateTime.add(expires_in, :second) |> DateTime.to_iso8601()
      )

  defp maybe_put_expiry(entry, _expires_in), do: entry

  defp write_grok_build(entries) do
    directory = Path.dirname(grok_path())
    temporary = Path.join(directory, ".auth-#{System.unique_integer([:positive])}.json")

    result =
      with {:ok, contents} <- Jason.encode(entries, pretty: true),
           :ok <- File.write(temporary, contents <> "\n", [:write, :binary, :exclusive]),
           :ok <- File.chmod(temporary, 0o600),
           {:ok, io} <- File.open(temporary, [:read, :binary]),
           :ok <- :file.sync(io),
           :ok <- File.close(io),
           :ok <- File.rename(temporary, grok_path()) do
        :ok
      end

    if result != :ok, do: File.rm(temporary)
    result
  end

  defp format_grok_refresh_error(reason) when is_binary(reason), do: reason
  defp format_grok_refresh_error(reason), do: inspect(reason)

  defp resolve_environment(provider) do
    case @env[provider] do
      nil ->
        {:error, "no credential source for #{provider}"}

      variable ->
        case System.get_env(variable) do
          key when is_binary(key) and key != "" ->
            {:ok, %{type: :api_key, key: key, source: :environment}}

          _ ->
            {:error, "#{provider} is not configured (no #{variable})"}
        end
    end
  end

  defp home, do: System.get_env("HOME") || System.user_home!()

  defp root, do: Brood.Server.Paths.state_dir()
end
