defmodule Brood.DaemonApiTest do
  use ExUnit.Case, async: false

  @tag :tmp_dir
  test "Docker setup delegates exact argv to the supported terminal workflow", %{tmp_dir: tmp} do
    executable = Path.join(tmp, "fake brood")
    args_file = Path.join(tmp, "args")
    project = Path.join(tmp, "project with spaces")
    File.mkdir_p!(project)

    File.write!(
      executable,
      "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$BROOD_DAEMON_ARGS_FILE\"\nprintf ready\n"
    )

    File.chmod!(executable, 0o700)

    previous_executable = System.get_env("BROOD_CLIENT_EXECUTABLE")
    previous_args = System.get_env("BROOD_DAEMON_ARGS_FILE")
    System.put_env("BROOD_CLIENT_EXECUTABLE", executable)
    System.put_env("BROOD_DAEMON_ARGS_FILE", args_file)

    on_exit(fn ->
      restore_env("BROOD_CLIENT_EXECUTABLE", previous_executable)
      restore_env("BROOD_DAEMON_ARGS_FILE", previous_args)
    end)

    assert {:ok, "ready"} =
             Brood.setup_docker_daemon(
               project: project,
               address: "127.0.0.1:7788",
               image: "example/brood:test",
               with_clis: true
             )

    assert File.read!(args_file) |> String.split("\n", trim: true) == [
             "daemon",
             "setup",
             "docker",
             "--project",
             project,
             "--address",
             "127.0.0.1:7788",
             "--image",
             "example/brood:test",
             "--with-clis"
           ]
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
