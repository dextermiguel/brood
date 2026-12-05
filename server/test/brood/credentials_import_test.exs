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
    previous_grok = System.get_env("GROK_HOME")
    previous_claude = System.get_env("CLAUDE_CONFIG_DIR")

    System.put_env("BROOD_STATE_DIR", root)
    System.put_env("HOME", home)
    # The vendor overrides would otherwise point at the developer's real
    # credentials, and this test writes files.
    System.delete_env("CODEX_HOME")
    System.delete_env("GROK_HOME")
    System.delete_env("CLAUDE_CONFIG_DIR")

    on_exit(fn ->
      restore = fn
        _name, nil -> :ok
        name, value -> System.put_env(name, value)
      end

      restore.("BROOD_STATE_DIR", previous_state)
      restore.("HOME", previous_home)
      restore.("CODEX_HOME", previous_codex)
      restore.("GROK_HOME", previous_grok)
      restore.("CLAUDE_CONFIG_DIR", previous_claude)
      File.rm_rf(root)
    end)

    {:ok, root: root, home: home}
  end

  defp codex_document do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "tokens" => %{"access_token" => "access-token-value", "account_id" => "account-value"}
    })
  end

  test "import refuses a vendor path outside tmp while Mix is in test" do
    System.put_env("CODEX_HOME", Path.join(System.user_home!(), ".codex"))

    assert {:error, reason} = Credentials.import_foreign("codex", codex_document())
    assert reason =~ "refusing to write vendor credentials"
  end

  test "an imported Codex login resolves as a ChatGPT credential" do
    assert :ok = Credentials.import_foreign("codex", codex_document())

    assert {:ok, credential} = Credentials.resolve("codex")
    assert credential.source == :codex_login
    assert credential.access_token == "access-token-value"
    assert credential.account_id == "account-value"
  end

  test "an imported login lands owner-only at the path resolution already reads" do
    assert :ok = Credentials.import_foreign("codex", codex_document())

    path = Credentials.codex_path()
    assert File.exists?(path)
    assert %{mode: mode} = File.stat!(path)
    # Only the low 9 permission bits matter; the file type bits are above them.
    assert Bitwise.band(mode, 0o077) == 0,
           "imported credential is group/world readable: #{inspect(mode, base: :octal)}"
  end

  # The bytes belong to the vendor's CLI. Re-encoding them would drop the fields
  # Brood does not model — refresh tokens, issuer metadata — and silently turn a
  # renewable login into one that dies at the next expiry.
  test "the vendor's own bytes are preserved verbatim" do
    document =
      Jason.encode!(%{
        "https://issuer.example" => %{
          "key" => "access",
          "refresh_token" => "renewable",
          "oidc_client_id" => "client",
          "oidc_issuer" => "https://issuer.example"
        }
      })

    assert :ok = Credentials.import_foreign("xai", document)

    stored = Credentials.grok_path() |> File.read!() |> Jason.decode!()
    assert stored["https://issuer.example"]["refresh_token"] == "renewable"
    assert stored["https://issuer.example"]["oidc_client_id"] == "client"
  end

  test "a provider with no importable login is refused" do
    assert {:error, reason} = Credentials.import_foreign("anthropic", codex_document())
    assert reason =~ "no importable login"

    refute Credentials.importable?("anthropic")
    assert Credentials.importable?("codex")
    assert Credentials.importable?("xai")
    assert Credentials.importable?("claude_code")
  end

  # An import that is not the vendor's format would resolve as "not configured"
  # later, far from the command that caused it.
  test "malformed content is rejected at import rather than at first use" do
    assert {:error, invalid} = Credentials.import_foreign("codex", "not json at all")
    assert invalid =~ "not valid JSON"

    assert {:error, empty} = Credentials.import_foreign("codex", "{}")
    assert empty =~ "non-empty JSON object"

    assert {:error, list} = Credentials.import_foreign("codex", "[1, 2]")
    assert list =~ "non-empty JSON object"

    refute File.exists?(Credentials.codex_path())
  end

  test "an imported login can be removed again" do
    assert :ok = Credentials.import_foreign("codex", codex_document())
    assert {:ok, _} = Credentials.resolve("codex")

    assert :ok = Credentials.delete_foreign("codex")
    refute File.exists?(Credentials.codex_path())
    assert {:error, _} = Credentials.resolve("codex")

    assert {:error, reason} = Credentials.delete_foreign("codex")
    assert reason =~ "no imported credential"
  end

  # Resolution memoizes failures against file identity. Without invalidation an
  # import reports success and `auth status` still says "not configured", which
  # is the exact confusion this feature exists to remove.
  test "a cached resolution failure does not outlive a successful import" do
    assert {:error, _} = Credentials.resolve("xai")

    document =
      Jason.encode!(%{
        "https://issuer.example" => %{"key" => "access-token", "refresh_token" => "renewable"}
      })

    assert :ok = Credentials.import_foreign("xai", document)
    assert {:ok, credential} = Credentials.resolve("xai")
    assert credential.source == :grok_build
  end

  test "the credential report marks which providers accept an import" do
    importable =
      Credentials.report().providers
      |> Enum.filter(& &1.importable)
      |> Enum.map(& &1.provider)
      |> Enum.sort()

    assert importable == ["claude_code", "codex", "muse_code", "xai"]
  end
end
