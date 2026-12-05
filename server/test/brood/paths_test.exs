defmodule Brood.Server.PathsTest do
  use ExUnit.Case, async: false

  setup do
    previous = System.get_env("BROOD_STATE_DIR")
    project_root_previous = System.get_env("BROOD_PROJECT_ROOT")
    home_prev = System.get_env("HOME")
    profile_prev = System.get_env("USERPROFILE")

    tmp =
      Path.join(
        System.tmp_dir!(),
        "brood-paths-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    File.rm_rf!(tmp)
    File.mkdir_p!(tmp)
    System.put_env("HOME", tmp)
    System.delete_env("USERPROFILE")
    # BROOD_STATE_DIR stays set here so background processes from earlier
    # tests keep resolving their own state dir while HOME is swapped. Tests
    # that exercise the no-env fallback delete it themselves after preparing
    # the filesystem they assert on.
    System.delete_env("BROOD_PROJECT_ROOT")

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else: System.delete_env("BROOD_STATE_DIR")

      if project_root_previous,
        do: System.put_env("BROOD_PROJECT_ROOT", project_root_previous),
        else: System.delete_env("BROOD_PROJECT_ROOT")

      if home_prev, do: System.put_env("HOME", home_prev), else: System.delete_env("HOME")

      if profile_prev,
        do: System.put_env("USERPROFILE", profile_prev),
        else: System.delete_env("USERPROFILE")

      File.rm_rf(tmp)
    end)

    %{tmp: tmp}
  end

  test "a project laid out like the Brood repo is not relocated to its parent" do
    # The daemon's cwd is inherited from whoever launched it. An earlier
    # version resolved the root by pattern-matching a "server" directory with
    # a sibling "client" - the Brood repo's own layout - so any user project
    # sharing that very common shape silently got its parent as the root.
    outside_git =
      Path.join(System.tmp_dir!(), "brood-layout-#{System.unique_integer([:positive])}")

    server_dir = Path.join(outside_git, "server")
    File.mkdir_p!(server_dir)
    File.mkdir_p!(Path.join(outside_git, "client"))
    on_exit(fn -> File.rm_rf(outside_git) end)

    assert Brood.Server.Paths.project_root_for(server_dir) == server_dir
  end

  test "resolves the enclosing work tree when launched from a subdirectory of one" do
    repo = Path.join(System.tmp_dir!(), "brood-worktree-#{System.unique_integer([:positive])}")
    nested = Path.join([repo, "apps", "api"])
    File.mkdir_p!(nested)
    on_exit(fn -> File.rm_rf(repo) end)

    {_, 0} = System.cmd("git", ["-C", repo, "init", "--quiet"], stderr_to_stdout: true)

    assert Brood.Server.Paths.project_root_for(nested) ==
             Path.expand(
               String.trim(
                 elem(System.cmd("git", ["-C", repo, "rev-parse", "--show-toplevel"]), 0)
               )
             )
  end

  test "the suite never runs against a live daemon's state directory" do
    # A Brood agent developing Brood inherits BROOD_STATE_DIR from the daemon
    # that launched it, so `mix test` wrote test cards into the live board.
    state_dir = Application.fetch_env!(:brood_server, :test_state_dir)
    inherited = Application.get_env(:brood_server, :inherited_state_dir)

    assert String.starts_with?(state_dir, System.tmp_dir!())

    if is_binary(inherited) and File.exists?(Path.join(inherited, "runtime.json")) do
      assert state_dir != inherited,
             "tests inherited the live daemon state dir: #{inherited}"
    end
  end

  test "honors BROOD_PROJECT_ROOT as an absolute path", %{tmp: tmp} do
    override = Path.join(tmp, "project")
    System.put_env("BROOD_PROJECT_ROOT", override)
    assert Brood.Server.Paths.project_root() == override
  end

  test "honors BROOD_STATE_DIR override", %{tmp: tmp} do
    override = Path.join(tmp, "custom")
    System.put_env("BROOD_STATE_DIR", override)
    assert Brood.Server.Paths.state_dir() == override
  end

  test "defaults to ~/.brood when nothing exists", %{tmp: tmp} do
    System.delete_env("BROOD_STATE_DIR")
    assert Brood.Server.Paths.state_dir() == Path.join(tmp, ".brood")
    refute File.exists?(Path.join(tmp, ".brood"))
  end

  test "resolves home through USERPROFILE when HOME is unset", %{tmp: tmp} do
    profile = Path.join(tmp, "profile")
    File.mkdir_p!(profile)
    System.delete_env("HOME")
    System.put_env("USERPROFILE", profile)
    System.delete_env("BROOD_STATE_DIR")

    assert Brood.Server.Paths.state_dir() == Path.join(profile, ".brood")
  end

  test "falls back to runtime home or raises when env home is unavailable" do
    System.put_env("HOME", "")
    System.put_env("USERPROFILE", "")
    System.delete_env("BROOD_STATE_DIR")

    case System.user_home() do
      nil ->
        assert_raise RuntimeError, ~r/could not determine home directory/, fn ->
          Brood.Server.Paths.state_dir()
        end

      home when is_binary(home) ->
        assert Brood.Server.Paths.state_dir() == Path.join(home, ".brood")
    end
  end
end
