defmodule Brood.Server.ProjectFilesTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Dispatch
  alias Brood.Server.Grep
  alias Brood.Server.ProjectFiles

  setup do
    root =
      Path.join(System.tmp_dir!(), "brood-project-files-#{System.unique_integer([:positive])}")

    outside = root <> "-outside"
    File.mkdir_p!(Path.join(root, "lib"))
    File.mkdir_p!(outside)
    File.write!(Path.join(root, ".gitignore"), ".env\nignored/\n")
    File.write!(Path.join(root, "lib/app.ex"), "defmodule Demo do\nend\n")
    File.write!(Path.join(root, ".env"), "SECRET=do-not-read\n")
    File.write!(Path.join(root, "binary.bin"), <<0, 1, 2>>)
    File.write!(Path.join(root, "large.txt"), String.duplicate("x", 2 * 1024 * 1024))
    File.write!(Path.join(root, "lib/chunky.ex"), String.duplicate("# comment\n", 10_000))
    File.write!(Path.join(outside, "secret.txt"), "outside\n")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(root, "escape.txt"))
    File.ln_s!(outside, Path.join(root, "escape-dir"))
    System.cmd("git", ["init", "-q", root])

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(outside)
    end)

    %{root: root}
  end

  test "reads only listed UTF-8 project files without exposing an absolute path", %{root: root} do
    assert {:ok, file} = ProjectFiles.read(root, "lib/app.ex")
    assert file == %{path: "lib/app.ex", content: "defmodule Demo do\nend\n", bytes: 22}
    refute inspect(file) =~ root
  end

  test "rejects guessed ignored files, traversal, binaries, large files, and symlinks", %{
    root: root
  } do
    assert {:error, :file_not_listed} = ProjectFiles.read(root, ".env")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "../secret.txt")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, Path.join(root, "lib/app.ex"))
    assert {:error, :binary_file} = ProjectFiles.read(root, "binary.bin")
    assert {:error, :file_too_large} = ProjectFiles.read(root, "large.txt")
    assert {:ok, chunky} = ProjectFiles.read(root, "lib/chunky.ex")
    assert chunky.bytes > 64 * 1024
    assert String.starts_with?(chunky.content, "# comment\n")
    listed_paths = ProjectFiles.list(root) |> Enum.map(& &1.path)
    refute "escape.txt" in listed_paths
    refute "escape-dir" in listed_paths
    refute "escape-dir/secret.txt" in listed_paths

    assert {:error, :symlink_not_allowed} = ProjectFiles.read(root, "escape.txt")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "escape-dir/secret.txt")
  end

  test "dispatch list/read honor connection scope, default a missing scope to daemon root",
       %{root: root} do
    assert %{files: files, project_root: ^root} =
             Dispatch.handle(%{"id" => "files", "method" => "project.files"}, root)

    assert %{path: "lib/app.ex", kind: "file"} in files

    assert %{file: %{path: "lib/app.ex", content: "defmodule Demo do\nend\n"}} =
             Dispatch.handle(
               %{
                 "id" => "read",
                 "method" => "project.file.read",
                 "params" => %{"path" => "lib/app.ex", "project_root" => "/"}
               },
               root
             )

    # A missing connection scope resolves to the daemon's own project root, not a
    # null "no scope" state - brood always runs in a project.
    daemon_root = Brood.Server.Paths.project_root()

    assert %{files: none_files, project_root: ^daemon_root} =
             Dispatch.handle(%{"id" => "none", "method" => "project.files"}, nil)

    assert is_list(none_files)
  end

  test "writes listed UTF-8 project files through the real path and rejects unsafe targets", %{
    root: root
  } do
    assert {:ok, file, previous} =
             ProjectFiles.write(root, "lib/app.ex", "defmodule Demo do\n  :ok\nend\n")

    assert previous == "defmodule Demo do\nend\n"
    assert file.path == "lib/app.ex"
    assert file.content == "defmodule Demo do\n  :ok\nend\n"
    assert File.read!(Path.join(root, "lib/app.ex")) == "defmodule Demo do\n  :ok\nend\n"
    refute inspect(file) =~ root

    assert {:error, :file_not_listed} = ProjectFiles.write(root, ".env", "SECRET=nope\n")
    assert File.read!(Path.join(root, ".env")) == "SECRET=do-not-read\n"
    assert {:error, :file_not_listed} = ProjectFiles.write(root, "../secret.txt", "escaped\n")
    assert {:error, :symlink_not_allowed} = ProjectFiles.write(root, "escape.txt", "escaped\n")
    assert {:error, :binary_file} = ProjectFiles.write(root, "lib/app.ex", <<0, 1, 2>>)

    mid = String.duplicate("# ok\n", 20_000)
    assert {:ok, written, _previous} = ProjectFiles.write(root, "lib/app.ex", mid)
    assert written.bytes > 64 * 1024

    assert {:error, :file_too_large} =
             ProjectFiles.write(root, "lib/app.ex", String.duplicate("x", 2 * 1024 * 1024))

    assert File.read!(Path.join(root, "lib/app.ex")) == mid
  end

  test "dispatch write honors connection scope, defaults a missing scope to daemon root",
       %{root: root} do
    assert %{file: %{path: "lib/app.ex", content: "updated\n"}} =
             Dispatch.handle(
               %{
                 "id" => "write",
                 "method" => "project.file.write",
                 "params" => %{
                   "path" => "lib/app.ex",
                   "content" => "updated\n",
                   "project_root" => "/"
                 }
               },
               root,
               connection_id()
             )

    assert File.read!(Path.join(root, "lib/app.ex")) == "updated\n"

    # A missing scope resolves to the daemon project root; writes there stay
    # confined to listed files (safe_path + listed_file), so an unlisted path is
    # refused rather than escaping or silently creating a file.
    assert %{error: :file_not_listed} =
             Dispatch.handle(
               %{
                 "id" => "none-write",
                 "method" => "project.file.write",
                 "params" => %{"path" => "definitely/not/listed.xyz", "content" => "nope\n"}
               },
               nil,
               connection_id()
             )

    assert File.read!(Path.join(root, "lib/app.ex")) == "updated\n"
  end

  test "git repo maintains list/read parity for tracked junk dirs, gitignore, and literal pathspecs",
       %{root: root} do
    File.mkdir_p!(Path.join(root, "ignored"))
    File.mkdir_p!(Path.join(root, "dist"))
    File.mkdir_p!(Path.join(root, "tmp"))
    File.write!(Path.join(root, "ignored/tracked.txt"), "tracked-ignored\n")
    File.write!(Path.join(root, "ignored/untracked.txt"), "untracked-ignored\n")
    File.write!(Path.join(root, "dist/app.js"), "console.log(1)\n")
    File.write!(Path.join(root, "tmp/keep.txt"), "kept\n")
    File.write!(Path.join(root, "lib/literal[1].ex"), "literal\n")

    {_, 0} = System.cmd("git", ["-C", root, "add", "-f", "ignored/tracked.txt"])
    {_, 0} = System.cmd("git", ["-C", root, "add", "dist/app.js", "tmp/keep.txt"])

    listed_paths =
      ProjectFiles.list(root)
      |> Enum.filter(&(&1.kind == "file"))
      |> Enum.map(& &1.path)

    # Tracked files under dist/ and tmp/ appear in list/1 and must be readable/writable.
    for rel <- ["dist/app.js", "tmp/keep.txt", "ignored/tracked.txt"] do
      assert rel in listed_paths
      assert {:ok, %{path: ^rel}} = ProjectFiles.read(root, rel)
    end

    assert {:ok, %{content: "updated-tracked\n"}, "tracked-ignored\n"} =
             ProjectFiles.write(root, "ignored/tracked.txt", "updated-tracked\n")

    # Untracked gitignored files and .git metadata are refused.
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "ignored/untracked.txt")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, ".git/HEAD")

    # Pathspec wildcards are matched literally, never expanded, and unnormalized paths fail.
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "lib/app*.ex")
    assert {:ok, %{content: "literal\n"}} = ProjectFiles.read(root, "lib/literal[1].ex")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "./lib/app.ex")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "lib//app.ex")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "lib/app.ex/")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "lib")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "does/not/exist.ex")
  end

  test "GIT_GLOB_PATHSPECS=1 cannot bypass gitignore or expand wildcards", %{root: root} do
    previous = System.get_env("GIT_GLOB_PATHSPECS")
    System.put_env("GIT_GLOB_PATHSPECS", "1")

    on_exit(fn ->
      if previous,
        do: System.put_env("GIT_GLOB_PATHSPECS", previous),
        else: System.delete_env("GIT_GLOB_PATHSPECS")
    end)

    assert {:error, :file_not_listed} = ProjectFiles.read(root, ".env")
    assert {:error, :file_not_listed} = ProjectFiles.read(root, "lib/app*.ex")
    assert {:ok, %{path: "lib/app.ex"}} = ProjectFiles.read(root, "lib/app.ex")
  end

  test "subdirectory of a git repo has parity between list/1 and read/2", %{root: root} do
    sub = Path.join(root, "packages/web")
    File.mkdir_p!(Path.join(sub, "src"))
    File.write!(Path.join(sub, "src/index.ts"), "export const x = 1\n")
    File.write!(Path.join(sub, ".env"), "SECRET=sub\n")

    listed_files =
      ProjectFiles.list(sub)
      |> Enum.filter(&(&1.kind == "file"))
      |> Enum.map(& &1.path)

    assert "src/index.ts" in listed_files
    refute ".env" in listed_files

    assert {:ok, %{path: "src/index.ts", content: "export const x = 1\n"}} =
             ProjectFiles.read(sub, "src/index.ts")

    assert {:error, :file_not_listed} = ProjectFiles.read(sub, ".env")

    # A symlinked root pointing at a git repo subdir must still discover `.git`
    # and refuse ignored files.
    symlink_root =
      Path.join(System.tmp_dir!(), "brood-symroot-#{System.unique_integer([:positive])}")

    File.ln_s!(sub, symlink_root)
    on_exit(fn -> File.rm_rf!(symlink_root) end)

    sym_listed =
      ProjectFiles.list(symlink_root) |> Enum.filter(&(&1.kind == "file")) |> Enum.map(& &1.path)

    assert "src/index.ts" in sym_listed
    refute ".env" in sym_listed

    assert {:error, :file_not_listed} = ProjectFiles.read(symlink_root, ".env")

    assert {:ok, %{path: "src/index.ts", content: "export const x = 1\n"}} =
             ProjectFiles.read(symlink_root, "src/index.ts")

    # Literal filenames starting with ".." (e.g. "...") maintain list/read parity.
    File.write!(Path.join(root, "..."), "ellipsis\n")

    root_listed =
      ProjectFiles.list(root)
      |> Enum.filter(&(&1.kind == "file"))
      |> Enum.map(& &1.path)

    assert "..." in root_listed
    assert {:ok, %{path: "...", content: "ellipsis\n"}} = ProjectFiles.read(root, "...")
  end

  test "non-git project preserves allowed, junk, missing, and symlink rules" do
    non_git =
      Path.join(System.tmp_dir!(), "brood-project-nongit-#{System.unique_integer([:positive])}")

    outside = non_git <> "-outside"
    File.mkdir_p!(Path.join(non_git, "lib"))
    File.mkdir_p!(Path.join(non_git, "node_modules/pkg"))
    File.mkdir_p!(Path.join(non_git, "_build/dev"))
    File.mkdir_p!(outside)
    File.write!(Path.join(non_git, "lib/mod.ex"), "defmodule Mod, do: :ok\n")
    File.write!(Path.join(non_git, "node_modules/pkg/index.js"), "module.exports = 1\n")
    File.write!(Path.join(non_git, "_build/dev/out.txt"), "compiled\n")
    File.write!(Path.join(outside, "secret.txt"), "outside\n")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(non_git, "escape.txt"))
    File.ln_s!(outside, Path.join(non_git, "escape-dir"))

    on_exit(fn ->
      File.rm_rf!(non_git)
      File.rm_rf!(outside)
    end)

    assert {:ok, %{content: "defmodule Mod, do: :ok\n"}} =
             ProjectFiles.read(non_git, "lib/mod.ex")

    assert {:ok, %{content: "defmodule Mod, do: :v2\n"}, "defmodule Mod, do: :ok\n"} =
             ProjectFiles.write(non_git, "lib/mod.ex", "defmodule Mod, do: :v2\n")

    assert {:error, :file_not_listed} = ProjectFiles.read(non_git, "node_modules/pkg/index.js")
    assert {:error, :file_not_listed} = ProjectFiles.read(non_git, "_build/dev/out.txt")
    assert {:error, :file_not_listed} = ProjectFiles.read(non_git, "missing.ex")
    assert {:error, :file_not_listed} = ProjectFiles.read(non_git, "lib")
    listed_paths = ProjectFiles.list(non_git) |> Enum.map(& &1.path)
    assert "lib/mod.ex" in listed_paths
    refute "escape.txt" in listed_paths
    refute "escape-dir" in listed_paths
    refute "escape-dir/secret.txt" in listed_paths

    assert {:error, :symlink_not_allowed} = ProjectFiles.read(non_git, "escape.txt")
    assert {:error, :symlink_not_allowed} = ProjectFiles.read(non_git, "escape-dir/secret.txt")
  end

  test "read and write stay O(1) without walking unrelated directories in large repos", %{
    root: root
  } do
    for dir_idx <- 1..25 do
      dir = Path.join(root, "bulk/dir_#{dir_idx}")
      File.mkdir_p!(dir)

      for file_idx <- 1..40 do
        File.write!(Path.join(dir, "f_#{file_idx}.txt"), "x")
      end
    end

    # Verify ProjectFiles.list/1 still enumerates the full tree.
    listed = ProjectFiles.list(root)
    assert length(listed) > 1_000

    # Repeated single-file reads and writes should not pay full-repo walk cost.
    {elapsed_us, _} =
      :timer.tc(fn ->
        for _ <- 1..20 do
          assert {:ok, %{path: "lib/app.ex"}} = ProjectFiles.read(root, "lib/app.ex")
        end
      end)

    assert elapsed_us < 2_000_000

    assert {:ok, %{content: "fast write\n"}, _prev} =
             ProjectFiles.write(root, "lib/app.ex", "fast write\n")
  end

  test "git tracked directory replaced by symlink hides indexed children from list and grep", %{
    root: root
  } do
    outside = root <> "-swapped"
    tracked_dir = Path.join(root, "tracked_dir")
    File.mkdir_p!(outside)
    File.mkdir_p!(tracked_dir)
    File.write!(Path.join(tracked_dir, "item.txt"), "swap_needle\n")
    File.write!(Path.join(outside, "item.txt"), "swap_needle\n")

    {_, 0} = System.cmd("git", ["-C", root, "add", "tracked_dir/item.txt"])

    # Sanity check before swapping directory for a symlink.
    assert "tracked_dir/item.txt" in Enum.map(ProjectFiles.list(root), & &1.path)

    File.rm_rf!(tracked_dir)
    File.ln_s!(outside, tracked_dir)
    on_exit(fn -> File.rm_rf!(outside) end)

    listed_paths = Enum.map(ProjectFiles.list(root), & &1.path)
    refute "tracked_dir/item.txt" in listed_paths
    refute "tracked_dir" in listed_paths

    assert {:ok, matches} = Grep.run("swap_needle", [], root)
    refute Enum.any?(matches, &(&1.path == "tracked_dir/item.txt"))
  end

  defp connection_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
