defmodule Brood.CredentialsImportTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Credentials

  setup do
    root = Path.join(System.tmp_dir!(), "brood-import-#{System.unique_integer([:positive])}")
    home = Path.join(root, "home")
    File.mkdir_p!(home)

    previous_state = System.get_env("BROOD_STATE_DIR")
    previous_home = System.get_env("HOME")
    previous_codex = System.get_env("CODEX_HOME")
    previous_claude = System.get_env("CLAUDE_CONFIG_DIR")
    previous_muse_auth = System.get_env("MUSE_AUTH_PATH")
    previous_xdg = System.get_env("XDG_CONFIG_HOME")

    System.put_env("BROOD_STATE_DIR", root)
    System.put_env("HOME", home)
    System.delete_env("CODEX_HOME")
    System.delete_env("CLAUDE_CONFIG_DIR")
    System.delete_env("MUSE_AUTH_PATH")
    System.delete_env("XDG_CONFIG_HOME")

    on_exit(fn ->
      restore = fn
        name, nil -> System.delete_env(name)
        name, value -> System.put_env(name, value)
      end

      restore.("BROOD_STATE_DIR", previous_state)
      restore.("HOME", previous_home)
      restore.("CODEX_HOME", previous_codex)
      restore.("CLAUDE_CONFIG_DIR", previous_claude)
      restore.("MUSE_AUTH_PATH", previous_muse_auth)
      restore.("XDG_CONFIG_HOME", previous_xdg)
      File.rm_rf(root)
    end)

    {:ok, root: root, home: home}
  end

  defp sample_document do
    Jason.encode!(%{
      "claudeAiOauth" => %{
        "accessToken" => "access-token-value",
        "refreshToken" => "refresh-token-value",
        "subscriptionType" => "max"
      }
    })
  end

  test "importable/0 is empty and importable?/1 is false for every provider" do
    assert Credentials.importable() == %{}

    for provider <- ["claude_code", "muse_code", "codex", "antigravity", "xai", "anthropic"] do
      refute Credentials.importable?(provider)
    end

    refute Credentials.importable?(nil)
    refute Credentials.importable?(:claude_code)
  end

  test "import_foreign/2 refuses every provider without writing any files on disk" do
    claude_path = Credentials.claude_credentials_path()
    muse_path = Credentials.muse_credentials_path()
    codex_path = Path.join([System.get_env("HOME"), ".codex", "auth.json"])

    for provider <- ["claude_code", "muse_code", "codex", "xai", "anthropic"] do
      assert {:error, reason} = Credentials.import_foreign(provider, sample_document())
      assert reason =~ "no importable login"
    end

    assert {:error, "invalid credential"} = Credentials.import_foreign(nil, sample_document())
    assert {:error, "invalid credential"} = Credentials.import_foreign("claude_code", nil)

    refute File.exists?(claude_path)
    refute File.exists?(muse_path)
    refute File.exists?(codex_path)
  end

  test "delete_foreign/1 refuses every provider without removing existing vendor files" do
    claude_path = Credentials.claude_credentials_path()
    muse_path = Credentials.muse_credentials_path()

    File.mkdir_p!(Path.dirname(claude_path))
    File.mkdir_p!(Path.dirname(muse_path))
    File.write!(claude_path, sample_document())
    File.write!(muse_path, ~s({"accessToken":"muse-token"}))

    for provider <- ["claude_code", "muse_code", "codex", "xai", "anthropic"] do
      assert {:error, reason} = Credentials.delete_foreign(provider)
      assert reason =~ "no importable login"
    end

    assert File.exists?(claude_path)
    assert File.exists?(muse_path)
  end

  test "the credential report marks every provider as not importable" do
    providers = Credentials.report().providers
    assert providers != []
    assert Enum.all?(providers, &(&1.importable == false))
  end
end
