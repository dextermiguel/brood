defmodule Brood.Server.CommandSandboxTest do
  use ExUnit.Case, async: false

  alias Brood.Server.CommandSandbox

  setup tags do
    previous_home = System.get_env("HOME")
    previous_mode = Application.get_env(:brood_server, :command_sandbox)
    previous_ssh_dir = Application.get_env(:brood_server, :ssh_config_dir)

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

      if previous_ssh_dir,
        do: Application.put_env(:brood_server, :ssh_config_dir, previous_ssh_dir),
        else: Application.delete_env(:brood_server, :ssh_config_dir)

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

  describe "system ssh config" do
    @describetag :requires_bwrap

    test "ssh accepts the system config inside Brood.sh" do
      if System.find_executable("ssh") do
        {output, status} = Brood.sh("ssh -G github.com")
        refute output =~ "Bad owner or permissions"
        assert status == 0
      end
    end

    test "included files belong to the caller, with symlinks resolved", %{home: home} do
      # Root-owned on the host, so it shows up as nobody without the copy.
      dir = ssh_config_dir!(home, %{"10-local.conf" => "Host a\n"})
      File.ln_s!("/etc/passwd", Path.join(dir, "20-linked.conf"))
      File.ln_s!("/nonexistent", Path.join(dir, "30-dangling.conf"))

      {uid, 0} = Brood.sh("id -u")

      assert {output, 0} = Brood.sh("cd #{dir} && stat -c '%n %u %a %F' *")

      assert String.split(output, "\n", trim: true) == [
               "10-local.conf #{String.trim(uid)} 644 regular file",
               "20-linked.conf #{String.trim(uid)} 644 regular file"
             ]

      assert {passwd, 0} = Brood.sh("cat #{dir}/20-linked.conf")
      assert passwd == File.read!("/etc/passwd")
    end

    test "a changed source is picked up by the next command", %{home: home} do
      dir = ssh_config_dir!(home, %{"10-local.conf" => "Host before\n"})
      assert {"Host before\n", 0} = Brood.sh("cat #{dir}/10-local.conf")

      File.write!(Path.join(dir, "10-local.conf"), "Host after\n")
      File.write!(Path.join(dir, "20-new.conf"), "Host new\n")
      assert {"Host after\nHost new\n", 0} = Brood.sh("cat #{dir}/*.conf")
    end

    test "a command cannot edit the config that later commands will use", %{home: home} do
      dir = ssh_config_dir!(home, %{"10-local.conf" => "Host a\n"})
      {_bwrap, args} = CommandSandbox.wrap("/bin/true", [])
      copy = bind_source(args, dir)
      assert File.read!(Path.join(copy, "10-local.conf")) == "Host a\n"

      for target <- [dir, copy] do
        {_output, status} = Brood.sh("printf 'ProxyCommand evil' >> #{target}/10-local.conf")
        assert status != 0
      end

      {_output, status} = Brood.sh("touch #{Path.dirname(copy)}/planted")
      assert status != 0
      assert {"Host a\n", 0} = Brood.sh("cat #{dir}/10-local.conf")
    end

    test "commands still run when there is nothing to mount or the copy fails", %{home: home} do
      missing = Path.join(home, "absent")
      Application.put_env(:brood_server, :ssh_config_dir, missing)
      {_bwrap, args} = CommandSandbox.wrap("/bin/true", [])
      refute missing in args
      assert {"ok", 0} = Brood.sh("printf ok")

      dir = ssh_config_dir!(home, %{"10-local.conf" => "Host a\n"})
      blocked = Path.join(Brood.Server.Paths.state_dir(), "ssh_config")
      File.rm_rf!(blocked)
      File.write!(blocked, "not a directory")
      on_exit(fn -> File.rm_rf!(blocked) end)

      ExUnit.CaptureLog.capture_log(fn ->
        {_bwrap, args} = CommandSandbox.wrap("/bin/true", [])
        refute dir in args
        assert {"ok", 0} = Brood.sh("printf ok")
      end)
    end
  end

  defp ssh_config_dir!(home, files) do
    dir = Path.join(home, "ssh_config.d")
    File.mkdir_p!(dir)
    for {name, contents} <- files, do: File.write!(Path.join(dir, name), contents)
    Application.put_env(:brood_server, :ssh_config_dir, dir)
    dir
  end

  defp bind_source(args, target) do
    assert ["--ro-bind", source, ^target] =
             args |> Enum.chunk_every(3, 1, :discard) |> Enum.find(&(List.last(&1) == target))

    source
  end

  defp existing_auth!(home, contents) do
    dir = Path.join(home, ".codex")
    File.mkdir_p!(dir)
    auth = Path.join(dir, "auth.json")
    File.write!(auth, contents)
    auth
  end
end
