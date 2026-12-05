defmodule BroodApiTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  describe "Brood.edit/4" do
    test "replaces a unique needle and reports the write", %{tmp_dir: dir} do
      path = Path.join(dir, "sample.txt")
      File.write!(path, "alpha\nbeta\ngamma\n")

      assert {:ok, %{path: ^path, replaced: 1}} = Brood.edit(path, "beta", "delta")
      assert File.read!(path) == "alpha\ndelta\ngamma\n"
    end

    test "fails closed when the needle is absent", %{tmp_dir: dir} do
      path = Path.join(dir, "sample.txt")
      File.write!(path, "alpha\n")

      assert {:error, :needle_not_found} = Brood.edit(path, "missing", "delta")
      assert File.read!(path) == "alpha\n"
    end

    test "fails closed on an ambiguous needle without global", %{tmp_dir: dir} do
      path = Path.join(dir, "sample.txt")
      File.write!(path, "x\nx\n")

      assert {:error, {:ambiguous_needle, 2}} = Brood.edit(path, "x", "y")
      assert File.read!(path) == "x\nx\n"
    end

    test "replaces every occurrence with global: true", %{tmp_dir: dir} do
      path = Path.join(dir, "sample.txt")
      File.write!(path, "x\nx\n")

      assert {:ok, %{replaced: 2}} = Brood.edit(path, "x", "y", global: true)
      assert File.read!(path) == "y\ny\n"
    end

    test "rejects a no-op replacement", %{tmp_dir: dir} do
      path = Path.join(dir, "sample.txt")
      File.write!(path, "alpha\n")

      assert {:error, :no_change} = Brood.edit(path, "alpha", "alpha")
    end

    test "propagates file errors for a missing path", %{tmp_dir: dir} do
      assert {:error, :enoent} = Brood.edit(Path.join(dir, "absent.txt"), "a", "b")
    end
  end

  describe "Brood.sh/2" do
    test "merges stderr into stdout and reports exit status" do
      assert {output, 0} = Brood.sh("echo err 1>&2; printf out")
      assert output =~ "err"
      assert output =~ "out"

      assert {_output, 3} = Brood.sh("exit 3")
    end

    test "stdin reads hit EOF instead of blocking" do
      assert {"", 0} = Brood.sh("cat")
    end

    test "honours cd option", %{tmp_dir: dir} do
      real_dir = Path.expand(dir)
      assert {output, 0} = Brood.sh("pwd", cd: real_dir)
      assert String.trim(output) |> Path.expand() == real_dir
    end

    test "resolves a relative cd against the project root" do
      # System.cmd's cd: requires an absolute path; a relative one must resolve
      # against the project root (not the daemon's own cwd), so "cd: server"
      # means project_root/server no matter where the daemon was started.
      project_root = Brood.Server.Paths.project_root()
      assert {output, 0} = Brood.sh("pwd", cd: "server")
      assert String.trim(output) |> Path.expand() == Path.join(project_root, "server")

      assert {output, 0} = Brood.sh("pwd", cd: ".")
      assert String.trim(output) |> Path.expand() == project_root
    end
  end

  describe "Brood.sh/2 timeout" do
    test "kills a command that outlives the cap and reports exit 124" do
      started = System.monotonic_time(:millisecond)
      assert {output, 124} = Brood.sh("sleep 30", timeout: 300)
      elapsed = System.monotonic_time(:millisecond) - started

      assert elapsed < 5_000
      assert output =~ "timed out after 300ms"
    end

    test "the killed command leaves no surviving process" do
      marker = "brood-sh-timeout-#{System.unique_integer([:positive])}"

      assert {_output, 124} = Brood.sh("sleep 45 # #{marker}", timeout: 300)

      Process.sleep(300)
      {survivors, _} = System.cmd("sh", ["-lc", "pgrep -fc '#{marker}' || true"])

      # Only this pgrep itself may match; the timed-out shell must be gone.
      assert String.trim(survivors) in ["0", "1"]

      {listing, _} = System.cmd("sh", ["-lc", "pgrep -af 'sleep 45' || true"])
      refute listing =~ marker
    end

    test "keeps whatever the command printed before the kill" do
      assert {output, 124} = Brood.sh("printf partial-line; sleep 30", timeout: 400)
      assert output =~ "partial-line"
    end

    test "a command finishing inside the cap is unaffected" do
      assert {"quick\n", 0} = Brood.sh("echo quick", timeout: 10_000)
    end

    test "env and cd still apply on the bounded path" do
      assert {"value\n", 0} =
               Brood.sh("printf '%s\\n' \"$BROOD_SH_TEST\"", env: [{"BROOD_SH_TEST", "value"}])
    end
  end

  describe "Brood.reload/1" do
    test "compiles and hot-swaps a module, surviving repeated reloads", %{tmp_dir: dir} do
      path = Path.join(dir, "reload_probe.ex")

      File.write!(path, """
      defmodule BroodReloadProbe do
        def answer, do: 1
      end
      """)

      assert {:ok, [BroodReloadProbe]} = Brood.reload(path)
      assert apply(BroodReloadProbe, :answer, []) == 1

      File.write!(path, """
      defmodule BroodReloadProbe do
        def answer, do: 2
      end
      """)

      assert {:ok, [BroodReloadProbe]} = Brood.reload(path)
      assert apply(BroodReloadProbe, :answer, []) == 2
    after
      :code.purge(BroodReloadProbe)
      :code.delete(BroodReloadProbe)
    end

    test "fails closed on a compile error without loading anything", %{tmp_dir: dir} do
      path = Path.join(dir, "reload_broken.ex")

      File.write!(path, """
      defmodule BroodReloadBroken do
        def answer, do:
      end
      """)

      assert {:error, message} = Brood.reload(path)
      assert message != ""
      refute Code.ensure_loaded?(BroodReloadBroken)
      refute Code.get_compiler_option(:ignore_module_conflict)
    end

    test "returns an error for a missing file" do
      assert {:error, message} = Brood.reload("does/not/exist.ex")
      assert message =~ "exist"
    end
  end

  describe "Brood.grep/2" do
    # Test dirs from @moduletag :tmp_dir live under server/tmp, inside this
    # repo's work tree where tmp/ is gitignored - so the git path would see an
    # empty file set. Tests that want the git path init a repo of their own;
    # tests that want the plain walk use a directory outside any work tree.
    defp walk_dir do
      dir = Path.join(System.tmp_dir!(), "brood-grep-3235")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      dir
    end

    defp init_git(dir) do
      {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
      {_, 0} = System.cmd("git", ["add", "."], cd: dir)
      :ok
    end

    test "sweeps the tree while skipping .gitignore'd files", %{tmp_dir: dir} do
      File.write!(Path.join(dir, ".gitignore"), "dist/\n*.log\n")
      File.mkdir_p!(Path.join([dir, "dist"]))
      File.write!(Path.join([dir, "dist", "bundle.js"]), "console.log(\"needle\")\n")
      File.write!(Path.join(dir, "notes.log"), "needle\n")
      File.write!(Path.join(dir, "src.ex"), "def needle, do: :ok\n")
      File.write!(Path.join(dir, "loose.txt"), "needle here\n")
      init_git(dir)

      assert {:ok, matches} = Brood.grep("needle", cd: dir)
      paths = Enum.map(matches, & &1.path)
      assert "src.ex" in paths
      assert "loose.txt" in paths
      refute "dist/bundle.js" in paths
      refute "notes.log" in paths
      assert Enum.all?(matches, &(&1.line >= 1 and is_binary(&1.text)))
    end

    test "case-insensitive content matching and include/exclude globs are independent",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a.ex"), "Needle\n")
      File.write!(Path.join(dir, "b.go"), "needle\n")
      File.write!(Path.join(dir, "c.exs"), "no match\n")
      init_git(dir)

      # Content matching is case-sensitive by default, insensitive with i: true.
      assert {:ok, matches} = Brood.grep("needle", cd: dir)
      assert Enum.map(matches, & &1.path) == ["b.go"]
      assert {:ok, matches} = Brood.grep("needle", cd: dir, i: true)
      assert Enum.map(matches, & &1.path) |> Enum.sort() == ["a.ex", "b.go"]

      # Globs filter files (case-sensitively, like grep) and compose with i: true.
      assert {:ok, matches} = Brood.grep("needle", cd: dir, i: true, include: "*.ex,*.go")
      assert Enum.map(matches, & &1.path) |> Enum.sort() == ["a.ex", "b.go"]

      assert {:ok, matches} = Brood.grep("needle", cd: dir, i: true, exclude: "*.go")
      assert Enum.map(matches, & &1.path) |> Enum.sort() == ["a.ex"]
    end

    test "path globs match relative paths and limit caps the results", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join([dir, "src"]))
      File.write!(Path.join([dir, "src", "a.ex"]), "needle\n")
      File.write!(Path.join([dir, "src", "b.ex"]), "needle\n")
      File.write!(Path.join(dir, "top.ex"), "needle\n")
      init_git(dir)

      assert {:ok, matches} = Brood.grep("needle", cd: dir, include: "src/*.ex")
      assert Enum.map(matches, & &1.path) |> Enum.sort() == ["src/a.ex", "src/b.ex"]

      assert {:ok, matches} = Brood.grep("needle", cd: dir, limit: 2)
      assert length(matches) == 2
    end

    test "non-git directories fall back to a walk that skips build junk" do
      dir = walk_dir()
      File.mkdir_p!(Path.join([dir, "_build"]))
      File.write!(Path.join([dir, "_build", "junk.ex"]), "needle\n")
      File.write!(Path.join(dir, "real.ex"), "needle\n")

      assert {:ok, matches} = Brood.grep("needle", cd: dir)
      assert Enum.map(matches, & &1.path) == ["real.ex"]
    end

    test "a base nested under a junk-named ancestor still yields matches" do
      # Regression: junk filtering judged absolute ancestors, so any sweep
      # whose base lived under a "tmp"/"deps"/"dist" segment (System.tmp_dir!
      # included) rejected every file and returned [].
      parent = walk_dir()
      dir = Path.join([parent, "deps", "workdir"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "real.ex"), "needle\n")

      assert {:ok, [%{path: "real.ex"}]} = Brood.grep("needle", cd: dir)
    end

    test "accepts a compiled Regex and rejects an invalid pattern" do
      dir = walk_dir()
      File.write!(Path.join(dir, "a.txt"), "NEEDLE\n")

      assert {:ok, [%{text: "NEEDLE"}]} = Brood.grep(~r/needle/i, cd: dir)
      assert {:error, {:invalid_pattern, _}} = Brood.grep("(", cd: dir)
    end
  end

  describe "version/0" do
    test "reports the running server release version" do
      assert "v" <> rest = Brood.version()
      assert rest =~ ~r/^\d+\.\d+\.\d+/
    end
  end
end
