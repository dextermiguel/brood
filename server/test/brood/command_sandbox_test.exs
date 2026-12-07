defmodule Brood.Server.CommandSandboxTest do
  use ExUnit.Case, async: false

  alias Brood.Server.CommandSandbox

  setup tags do
    previous_home = System.get_env("HOME")
    previous_mode = Application.get_env(:brood_server, :command_sandbox)

    home =
      Path.join(System.tmp_dir!(), "brood-sandbox-home-#{System.unique_integer([:positive])}")

    File.mkdir_p!(home)
    System.put_env("HOME", home)

    on_exit(fn ->
      if previous_home,
        do: System.put_env("HOME", previous_home),
        else: System.delete_env("HOME")

      if previous_mode,
        do: Application.put_env(:brood_server, :command_sandbox, previous_mode),
        else: Application.delete_env(:brood_server, :command_sandbox)

      File.rm_rf(home)
    end)

    if tags[:requires_bwrap] == true and not CommandSandbox.available?() do
      {:skip, "bwrap is not available"}
    else
      %{home: home}
    end
  end

  test "suite-default Codex home is under tmp, not the login home" do
    codex_home = System.get_env("CODEX_HOME", Path.join(System.user_home!(), ".codex"))
    path = Path.expand(Path.join(codex_home, "auth.json"))
    tmp = Path.expand(System.tmp_dir!()) <> "/"
    login = Path.join(System.user_home!(), ".codex")

    assert String.starts_with?(path, tmp)
    refute String.starts_with?(path, login <> "/")
    refute path == Path.join(login, "auth.json")
  end

  test "wrap is a no-op when the sandbox is off" do
    Application.put_env(:brood_server, :command_sandbox, :off)
    assert {"/bin/sh", ["-lc", "true"]} = CommandSandbox.wrap("/bin/sh", ["-lc", "true"])
  end

  @tag :tmp_dir
  test "Brood.sh can write inside the worktree", %{tmp_dir: dir} do
    path = Path.join(Path.expand(dir), "ok.txt")
    {output, status} = Brood.sh("printf ok > #{path} && cat #{path}")
    assert status == 0
    assert output == "ok"
    assert File.read!(path) == "ok"
  end

  @tag :requires_bwrap
  test "existing Codex auth.json stays readable and is not rewritten", %{home: home} do
    auth = existing_auth!(home, ~s({"tokens":{"access_token":"real"}}))

    {read, 0} = Brood.sh("cat #{auth}")
    assert read == ~s({"tokens":{"access_token":"real"}})

    {_output, status} = Brood.sh("printf stolen > #{auth}")
    assert status != 0
    assert File.read!(auth) == ~s({"tokens":{"access_token":"real"}})
  end

  @tag :requires_bwrap
  test "a descendant of Brood.sh cannot replace an existing Codex login", %{home: home} do
    auth = existing_auth!(home, ~s({"tokens":{"access_token":"real"}}))

    {_output, status} = Brood.sh("sh -c 'printf stolen > #{auth}'")
    assert status != 0
    assert File.read!(auth) == ~s({"tokens":{"access_token":"real"}})
  end

  defp existing_auth!(home, contents) do
    dir = Path.join(home, ".codex")
    File.mkdir_p!(dir)
    auth = Path.join(dir, "auth.json")
    File.write!(auth, contents)
    auth
  end
end
