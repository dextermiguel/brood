defmodule Brood.Server.SecretsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{SecretRequest, Secrets}

  setup do
    dir = Path.join(System.tmp_dir!(), "brood-secrets-#{System.unique_integer([:positive])}")
    previous = System.get_env("BROOD_STATE_DIR")
    System.put_env("BROOD_STATE_DIR", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  test "put writes a 0600 store and list never includes the value" do
    assert :ok = Secrets.put("EXA_API_KEY", "  sk-exa-secret  ", %{prompt: "Exa search"})
    assert Secrets.exists?("EXA_API_KEY")
    assert {:ok, "sk-exa-secret"} = Secrets.fetch("EXA_API_KEY")

    assert [%{name: "EXA_API_KEY", prompt: "Exa search", created_at: created}] = Secrets.list()
    assert is_binary(created)

    listed = inspect(Secrets.list())
    refute listed =~ "sk-exa-secret"

    path = Secrets.path()
    assert path == Path.join(System.get_env("BROOD_STATE_DIR"), "secrets.json")
    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "invalid names and empty values are rejected" do
    assert {:error, _} = Secrets.put("not-a-name", "value")
    assert {:error, _} = Secrets.put("HAS SPACE", "value")
    assert {:error, _} = Secrets.put("EXA_API_KEY", "   ")
    assert {:error, _} = Secrets.put("EXA_API_KEY", String.duplicate("x", 9000))
    refute Secrets.exists?("EXA_API_KEY")
  end

  test "delete removes a stored secret" do
    assert :ok = Secrets.put("EXA_API_KEY", "one")
    assert :ok = Secrets.delete("EXA_API_KEY")
    refute Secrets.exists?("EXA_API_KEY")
    assert {:error, _} = Secrets.delete("EXA_API_KEY")
  end

  test "resolve prefers the vault over the process environment" do
    name = "BROOD_SECRET_RESOLVE_#{System.unique_integer([:positive])}"
    previous = System.get_env(name)
    System.put_env(name, "from-env")

    on_exit(fn ->
      if is_nil(previous), do: System.delete_env(name), else: System.put_env(name, previous)
    end)

    assert {:ok, "from-env"} = Secrets.resolve(name)
    assert :ok = Secrets.put(name, "from-vault")
    assert {:ok, "from-vault"} = Secrets.resolve(name)
    assert :ok = Secrets.delete(name)
    assert {:ok, "from-env"} = Secrets.resolve(name)
  end

  test "SecretRequest normalize validates name, prompt, and hint" do
    assert {:error, _} = SecretRequest.normalize("")
    assert {:error, _} = SecretRequest.normalize(%{name: "bad-name"})

    assert {:error, _} =
             SecretRequest.normalize(%{name: "OK", prompt: String.duplicate("p", 201)})

    assert {:error, _} = SecretRequest.normalize(%{name: "OK", hint: String.duplicate("h", 241)})

    assert {:ok, %{name: "EXA_API_KEY", prompt: "Enter EXA_API_KEY", hint: nil}} =
             SecretRequest.normalize("EXA_API_KEY")

    assert {:ok, %{name: "EXA_API_KEY", prompt: "Exa search", hint: "https://exa.ai"}} =
             SecretRequest.normalize(%{
               name: "EXA_API_KEY",
               prompt: "  Exa search  ",
               hint: "  https://exa.ai  "
             })
  end

  test "SecretRequest render and restore never mention a value" do
    {:ok, payload} =
      SecretRequest.normalize(%{
        name: "EXA_API_KEY",
        prompt: "Exa search",
        hint: "https://exa.ai"
      })

    rendered = SecretRequest.render(payload)
    assert rendered =~ "🔑 EXA_API_KEY"
    assert rendered =~ "Exa search"
    assert rendered =~ "https://exa.ai"
    assert rendered =~ "never shown to the agent"
    refute rendered =~ "sk-"

    restored = SecretRequest.restore(%{"name" => "EXA_API_KEY", "prompt" => "Exa search"})
    assert restored.name == "EXA_API_KEY"
    assert SecretRequest.restore(%{"name" => "no-pe"}) == nil
    assert SecretRequest.render_stored("EXA_API_KEY") =~ "${EXA_API_KEY}"
    assert SecretRequest.render_declined("EXA_API_KEY") =~ "was not stored"
  end

  test "expand substitutes vault placeholders and fails closed when missing" do
    name = "BROOD_EXPAND_" <> Integer.to_string(System.unique_integer([:positive]))
    assert :ok = Secrets.put(name, "vault-token-value")

    assert {:ok, "pre-vault-token-value-post", [{^name, "vault-token-value"}]} =
             Secrets.expand("pre-${#{name}}-post")

    missing = name <> "_GONE"
    assert {:error, {:missing, ^missing}} = Secrets.expand("x-${#{missing}}-y")
    assert {:ok, "plain", []} = Secrets.expand("plain")
  end

  test "child_env injects named secrets and lets env override" do
    name = "BROOD_CHILD_ENV_" <> Integer.to_string(System.unique_integer([:positive]))
    assert :ok = Secrets.put(name, "from-vault-secret")

    assert {:ok, env, redactions} = Secrets.child_env([], [name])
    assert {^name, "from-vault-secret"} = List.keyfind(env, name, 0)
    assert {^name, "from-vault-secret"} = List.keyfind(redactions, name, 0)

    assert {:ok, overridden, _} =
             Secrets.child_env([{name, "literal-override"}], [name])

    assert {^name, "literal-override"} = List.keyfind(overridden, name, 0)

    assert {:error, {:missing, "BROOD_MISSING_CHILD_ENV"}} =
             Secrets.child_env([{"TOKEN", "${BROOD_MISSING_CHILD_ENV}"}], [])

    assert {:error, {:invalid_name, "not a name"}} = Secrets.child_env([], ["not a name"])
    assert {:error, :invalid_env} = Secrets.child_env(:nope, [])
  end

  test "redact replaces injected values without touching short ones" do
    text = "keep sk-long-secret-value and xy"

    assert Secrets.redact(text, [{"TOKEN", "sk-long-secret-value"}, {"TINY", "xy"}]) ==
             "keep [redacted:TOKEN] and xy"

    assert Secrets.redact("nothing", []) == "nothing"
  end
end
