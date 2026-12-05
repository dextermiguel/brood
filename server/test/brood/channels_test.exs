defmodule Brood.Server.ChannelsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Channels
  alias Brood.Server.Telegram.Config

  defmodule FakeWorker do
    use GenServer

    def start_link(options), do: GenServer.start_link(__MODULE__, options)

    @impl true
    def init(options) do
      send(options[:observer], {:channel_started, self(), options[:generation]})
      {:ok, options}
    end
  end

  defmodule FakeAdapter do
    @behaviour Brood.Server.Channels.Adapter

    def info do
      state = state()

      %{
        name: "telegram",
        enabled: state.enabled,
        configured: state.configured,
        detail: state.detail,
        config: %{
          allowed_user_ids: state.allowed_user_ids,
          token_source: "/credentials/telegram-token"
        }
      }
    end

    def load do
      state = state()

      if state.enabled do
        {:ok, observer: state.observer, generation: state.generation}
      else
        :disabled
      end
    end

    def configure(config) do
      ids = Map.get(config, "allowed_user_ids") || Map.get(config, :allowed_user_ids)

      if is_list(ids) and ids != [] do
        Agent.update(agent(), fn state ->
          %{
            state
            | enabled: true,
              configured: true,
              allowed_user_ids: ids,
              generation: state.generation + 1,
              detail: ""
          }
        end)

        :ok
      else
        {:error, "allowed_user_ids must not be empty"}
      end
    end

    def disable do
      Agent.update(agent(), &%{&1 | enabled: false})
      :ok
    end

    def child_spec(options) do
      %{id: FakeWorker, start: {FakeWorker, :start_link, [options]}, restart: :temporary}
    end

    defp state, do: Agent.get(agent(), & &1)
    defp agent, do: Application.fetch_env!(:brood_server, :channels_test_agent)
  end

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "brood-channels-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    env_keys = [
      "BROOD_STATE_DIR",
      "BROOD_TELEGRAM_ENABLED",
      "BROOD_TELEGRAM_ALLOWED_USER_ID",
      "BROOD_TELEGRAM_ALLOWED_USER_IDS",
      "BROOD_TELEGRAM_TOKEN_FILE"
    ]

    previous = Map.new(env_keys, &{&1, System.get_env(&1)})
    System.put_env("BROOD_STATE_DIR", directory)
    Enum.each(tl(env_keys), &System.delete_env/1)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)

      Application.delete_env(:brood_server, :channels_test_agent)
      Application.delete_env(:brood_server, :channels_server)
      File.rm_rf!(directory)
    end)

    %{directory: directory}
  end

  test "legacy singular config loads as a normalized multi-user config", %{directory: directory} do
    File.mkdir_p!(Path.join(directory, "credentials"))
    File.mkdir_p!(Path.join(directory, "telegram"))
    File.write!(Path.join([directory, "credentials", "telegram-token"]), "legacy-token\n")

    File.write!(
      Config.legacy_path(),
      Jason.encode!(%{enabled: true, allowed_user_id: 123})
    )

    assert {:ok, options} = Config.load()
    assert options[:allowed_user_ids] == [123]
    refute Keyword.has_key?(options, :allowed_user_id)

    assert Config.status() == %{
             enabled: true,
             configured: true,
             detail: "",
             config: %{
               allowed_user_ids: [123],
               token_source: Path.join([directory, "credentials", "telegram-token"])
             }
           }
  end

  test "plural environment takes precedence and accepts comma-separated ids", %{
    directory: directory
  } do
    token = Path.join(directory, "telegram-token")
    File.mkdir_p!(directory)
    File.write!(token, "env-token")
    System.put_env("BROOD_TELEGRAM_ENABLED", "true")
    System.put_env("BROOD_TELEGRAM_TOKEN_FILE", token)
    System.put_env("BROOD_TELEGRAM_ALLOWED_USER_ID", "111")
    System.put_env("BROOD_TELEGRAM_ALLOWED_USER_IDS", "222, 333")

    assert {:ok, options} = Config.load()
    assert options[:allowed_user_ids] == [222, 333]
  end

  test "configure writes canonical plural config atomically and preserves sibling adapters", %{
    directory: directory
  } do
    File.mkdir_p!(Path.join(directory, "credentials"))
    token = Path.join([directory, "credentials", "telegram-token"])
    File.write!(token, "secret-token-bytes\n")

    File.write!(
      Config.canonical_path(),
      Jason.encode!(%{"theme" => "dark", "channels" => %{"slack" => %{"enabled" => false}}})
    )

    assert :ok = Config.configure(%{"allowed_user_ids" => [123, 456]})

    persisted = Config.canonical_path() |> File.read!() |> Jason.decode!()
    assert persisted["theme"] == "dark"
    assert persisted["channels"]["slack"] == %{"enabled" => false}

    assert persisted["channels"]["telegram"] == %{
             "enabled" => true,
             "allowed_user_ids" => [123, 456],
             "token_file" => "credentials/telegram-token"
           }

    refute File.read!(Config.canonical_path()) =~ "secret-token-bytes"
    assert Bitwise.band(File.stat!(Config.canonical_path()).mode, 0o777) == 0o600
    assert {:ok, options} = Config.load()
    assert options[:allowed_user_ids] == [123, 456]
  end

  test "configure validates ids and optional absolute token path", %{directory: directory} do
    File.mkdir_p!(Path.join(directory, "credentials"))
    File.write!(Path.join([directory, "credentials", "telegram-token"]), "token")

    assert {:error, reason} =
             Config.configure(%{allowed_user_ids: [123], token: "inline-secret"})

    assert reason =~ "token content is not accepted"

    assert {:error, reason} = Config.configure(%{allowed_user_ids: []})
    assert reason =~ "at least one"

    assert {:error, reason} = Config.configure(%{allowed_user_ids: [123, 123]})
    assert reason =~ "unique"

    assert {:error, reason} = Config.configure(%{allowed_user_ids: [-1]})
    assert reason =~ "positive integers"

    assert {:error, reason} =
             Config.configure(%{allowed_user_ids: [123], token_file: "relative/token"})

    assert reason =~ "absolute path"
    refute File.exists?(Config.canonical_path())
  end

  test "legacy config migrates on disable while preserving other canonical channels" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    File.write!(Config.legacy_path(), Jason.encode!(%{enabled: true, allowed_user_id: 123}))

    File.write!(
      Config.canonical_path(),
      Jason.encode!(%{"locale" => "en", "channels" => %{"slack" => %{"enabled" => true}}})
    )

    assert :ok = Config.disable()
    persisted = Config.canonical_path() |> File.read!() |> Jason.decode!()
    assert persisted["locale"] == "en"
    assert persisted["channels"]["slack"] == %{"enabled" => true}
    assert persisted["channels"]["telegram"]["enabled"] == false
    assert persisted["channels"]["telegram"]["allowed_user_ids"] == [123]
    refute Map.has_key?(persisted["channels"]["telegram"], "allowed_user_id")
  end

  test "migration creates a byte-for-byte owner-only backup" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    bytes = "{\n  \"enabled\": false, \"allowed_user_id\": 123\n}\n"
    File.write!(Config.legacy_path(), bytes)

    assert :ok = Config.migrate()
    assert File.read!(Config.legacy_backup_path()) == bytes
    assert Bitwise.band(File.stat!(Config.legacy_backup_path()).mode, 0o777) == 0o600
    assert File.read!(Config.legacy_path()) == bytes
  end

  test "an existing backup is preserved without overwrite" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    File.write!(Config.legacy_path(), Jason.encode!(%{enabled: false, allowed_user_id: 123}))
    File.write!(Config.legacy_backup_path(), "original-backup")

    assert :ok = Config.migrate()
    assert File.read!(Config.legacy_backup_path()) == "original-backup"
  end

  test "backup failure prevents canonical settings writes" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    File.write!(Config.legacy_path(), Jason.encode!(%{enabled: false, allowed_user_id: 123}))
    File.mkdir_p!(Config.legacy_backup_path())

    assert {:error, reason} = Config.migrate()
    assert reason =~ "backup path"
    refute File.exists?(Config.canonical_path())
  end

  test "restoring the legacy input from backup permits migration again" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    bytes = Jason.encode!(%{enabled: false, allowed_user_ids: [123, 456]})
    File.write!(Config.legacy_path(), bytes)
    assert :ok = Config.migrate()

    settings = Config.canonical_path() |> File.read!() |> Jason.decode!()
    settings = put_in(settings, ["channels"], %{})
    File.write!(Config.canonical_path(), Jason.encode!(settings))
    File.write!(Config.legacy_path(), File.read!(Config.legacy_backup_path()))

    assert :ok = Config.migrate()

    assert Config.canonical_path()
           |> File.read!()
           |> Jason.decode!()
           |> get_in(["channels", "telegram", "allowed_user_ids"]) == [123, 456]
  end

  test "manager startup migrates legacy singular config and preserves unrelated settings" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))

    File.write!(
      Config.legacy_path(),
      Jason.encode!(%{enabled: false, allowed_user_id: 123, token_file: "legacy-token"})
    )

    File.write!(
      Config.canonical_path(),
      Jason.encode!(%{
        "theme" => "dark",
        "channels" => %{"slack" => %{"enabled" => true}}
      })
    )

    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    {:ok, manager} =
      Channels.start_link(
        name: nil,
        supervisor: dynamic,
        adapters: %{"telegram" => Brood.Server.Channels.Telegram}
      )

    assert [%{name: "telegram", enabled: false, status: "stopped"}] = Channels.list(manager)
    persisted = Config.canonical_path() |> File.read!() |> Jason.decode!()
    assert persisted["theme"] == "dark"
    assert persisted["channels"]["slack"] == %{"enabled" => true}

    assert persisted["channels"]["telegram"] == %{
             "enabled" => false,
             "allowed_user_ids" => [123],
             "token_file" => "legacy-token"
           }
  end

  test "startup migration normalizes plural config and a second boot is a no-op" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))

    File.write!(
      Config.legacy_path(),
      Jason.encode!(%{enabled: false, allowed_user_ids: [123, 456]})
    )

    assert :ok = Config.migrate()
    first = File.read!(Config.canonical_path())
    assert :ok = Config.migrate()
    assert File.read!(Config.canonical_path()) == first

    assert Jason.decode!(first)["channels"]["telegram"]["allowed_user_ids"] == [123, 456]
  end

  test "canonical Telegram settings win over conflicting legacy input" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    File.write!(Config.legacy_path(), Jason.encode!(%{enabled: true, allowed_user_id: 999}))

    canonical = %{
      "channels" => %{
        "telegram" => %{
          "enabled" => false,
          "allowed_user_ids" => [123],
          "token_file" => "credentials/telegram-token"
        }
      }
    }

    File.write!(Config.canonical_path(), Jason.encode!(canonical))
    before = File.read!(Config.canonical_path())
    assert :ok = Config.migrate()
    assert File.read!(Config.canonical_path()) == before
  end

  test "malformed legacy config keeps the channel closed without blocking manager startup" do
    File.mkdir_p!(Path.dirname(Config.legacy_path()))
    File.write!(Config.legacy_path(), "not json")
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    assert {:ok, manager} =
             Channels.start_link(
               name: nil,
               supervisor: dynamic,
               adapters: %{"telegram" => Brood.Server.Channels.Telegram}
             )

    assert [%{enabled: false, status: "stopped", detail: detail}] = Channels.list(manager)
    assert detail =~ "legacy Telegram config"
    refute File.exists?(Config.canonical_path())
  end

  test "manager configures, replaces, and disables a channel without restarting itself" do
    observer = self()

    {:ok, config_agent} =
      Agent.start_link(fn ->
        %{
          enabled: false,
          configured: false,
          allowed_user_ids: [],
          generation: 0,
          observer: observer,
          detail: ""
        }
      end)

    Application.put_env(:brood_server, :channels_test_agent, config_agent)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    {:ok, channels} =
      Channels.start_link(
        name: nil,
        supervisor: dynamic,
        adapters: %{"telegram" => FakeAdapter},
        retry_ms: 10
      )

    assert [initial] = Channels.list(channels)
    assert initial.status == "stopped"
    assert initial.enabled == false

    assert %{status: "running", config: %{allowed_user_ids: [123, 456]}} =
             Channels.configure("telegram", %{allowed_user_ids: [123, 456]}, channels)

    assert_receive {:channel_started, first_worker, 1}
    assert Process.alive?(channels)

    assert %{status: "running"} =
             Channels.configure("telegram", %{allowed_user_ids: [789]}, channels)

    assert_receive {:channel_started, second_worker, 2}
    refute first_worker == second_worker
    refute Process.alive?(first_worker)

    assert %{enabled: false, status: "stopped"} = Channels.disable("telegram", channels)
    refute Process.alive?(second_worker)
    assert Process.alive?(channels)
  end

  test "runtime and dispatch APIs return the generic non-secret protocol shape" do
    observer = self()

    {:ok, config_agent} =
      Agent.start_link(fn ->
        %{
          enabled: false,
          configured: false,
          allowed_user_ids: [],
          generation: 0,
          observer: observer,
          detail: ""
        }
      end)

    Application.put_env(:brood_server, :channels_test_agent, config_agent)
    {:ok, dynamic} = DynamicSupervisor.start_link(strategy: :one_for_one)

    {:ok, channels} =
      Channels.start_link(name: nil, supervisor: dynamic, adapters: %{"telegram" => FakeAdapter})

    Application.put_env(:brood_server, :channels_server, channels)

    assert [%{name: "telegram", status: "stopped"}] = Brood.channels()
    assert %{name: "telegram"} = Brood.channel_status("telegram")

    assert %{channel: %{status: "running", configured: true} = summary} =
             Brood.Server.Dispatch.handle(%{
               "id" => "configure",
               "method" => "channels.configure",
               "params" => %{
                 "channel" => "telegram",
                 "config" => %{"allowed_user_ids" => [123, 456]}
               }
             })

    assert summary.config == %{
             allowed_user_ids: [123, 456],
             token_source: "/credentials/telegram-token"
           }

    refute Map.has_key?(summary.config, :token)

    assert %{channels: [%{name: "telegram", status: "running"}]} =
             Brood.Server.Dispatch.handle(%{
               "id" => "list",
               "method" => "channels.list",
               "params" => nil
             })

    assert %{channel: %{enabled: false, status: "stopped"}} =
             Brood.Server.Dispatch.handle(%{
               "id" => "disable",
               "method" => "channels.disable",
               "params" => %{"channel" => "telegram"}
             })
  end
end
