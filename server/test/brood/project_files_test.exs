defmodule Brood.Server.ProjectFilesTest do
  use ExUnit.Case, async: false

  alias Brood.Server.Dispatch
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

  defp connection_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
