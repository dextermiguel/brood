defmodule Brood.ShSecretsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Secrets

  setup do
    dir = Path.join(System.tmp_dir!(), "brood-sh-secrets-#{System.unique_integer([:positive])}")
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

  test "env placeholders inject the vault value and redact it from output" do
    name = "BROOD_SH_VAULT_" <> Integer.to_string(System.unique_integer([:positive]))
    value = "sk-sh-" <> Integer.to_string(System.unique_integer([:positive])) <> "-secret"
    assert :ok = Secrets.put(name, value)

    expected = :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

    {hashed, 0} =
      Brood.sh("printf '%s' \"$#{name}\" | sha256sum", env: [{name, "${#{name}}"}])

    assert hashed =~ expected
    refute hashed =~ value

    {echoed, 0} = Brood.sh("printf '%s' \"$#{name}\"", env: [{name, "${#{name}}"}])
    assert echoed == "[redacted:#{name}]"
    refute echoed =~ value
  end

  test "secrets: injects a named vault entry without an env pair" do
    name = "BROOD_SH_NAMED_" <> Integer.to_string(System.unique_integer([:positive]))
    value = "sk-named-" <> Integer.to_string(System.unique_integer([:positive])) <> "-secret"
    assert :ok = Secrets.put(name, value)

    {output, 0} = Brood.sh("printf '%s' \"$#{name}\"", secrets: [name])
    assert output == "[redacted:#{name}]"
    refute output =~ value
  end

  test "a missing placeholder fails closed without launching the command", %{dir: dir} do
    marker = Path.join(dir, "should-not-run")
    missing = "BROOD_SH_MISSING_" <> Integer.to_string(System.unique_integer([:positive]))

    {output, 1} =
      Brood.sh("printf ran > #{marker}", env: [{"TOKEN", "${#{missing}}"}])

    refute File.exists?(marker)
    assert output =~ "is not set"
    assert output =~ missing
  end

  test "the command string is not interpolated" do
    name = "BROOD_SH_CMD_" <> Integer.to_string(System.unique_integer([:positive]))
    value = "sk-cmd-" <> Integer.to_string(System.unique_integer([:positive])) <> "-secret"
    assert :ok = Secrets.put(name, value)

    {output, 0} = Brood.sh("printf '%s' '${#{name}}'")
    assert output == "${#{name}}"
    refute output =~ value
  end

  test "timeout partial output redacts an injected value" do
    name = "BROOD_SH_TIMEOUT_" <> Integer.to_string(System.unique_integer([:positive]))
    value = "sk-timeout-" <> Integer.to_string(System.unique_integer([:positive])) <> "-secret"
    assert :ok = Secrets.put(name, value)

    {output, 124} =
      Brood.sh("printf '%s' \"$#{name}\"; sleep 30", env: [{name, "${#{name}}"}], timeout: 300)

    refute output =~ value
    assert output =~ "[redacted:#{name}]"
  end

  test "process environment fills a placeholder when the vault has no entry" do
    name = "BROOD_SH_ENVONLY_" <> Integer.to_string(System.unique_integer([:positive]))
    value = "sk-env-" <> Integer.to_string(System.unique_integer([:positive])) <> "-secret"
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if is_nil(previous), do: System.delete_env(name), else: System.put_env(name, previous)
    end)

    {output, 0} = Brood.sh("printf '%s' \"$#{name}\"", env: [{name, "${#{name}}"}])
    assert output == "[redacted:#{name}]"
    refute output =~ value
  end
end
