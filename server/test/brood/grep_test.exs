defmodule Brood.Server.GrepTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Grep

  setup do
    dir = Path.join(System.tmp_dir!(), "brood_grep_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  test "finds matches in text files and respects include/exclude globs", %{dir: dir} do
    File.write!(Path.join(dir, "keep.ex"), "def hello, do: :world\n")
    File.write!(Path.join(dir, "skip.txt"), "def hello, do: :ignored\n")

    assert {:ok, [%{path: "keep.ex", line: 1, text: "def hello, do: :world"}]} =
             Grep.run("def hello", [include: "*.ex"], dir)

    assert {:ok, [%{path: "keep.ex", line: 1}]} =
             Grep.run("def hello", [exclude: "*.txt"], dir)
  end

  test "skips known binary extensions and oversized files without crashing", %{dir: dir} do
    File.write!(Path.join(dir, "match.ex"), "needle_here\n")
    File.write!(Path.join(dir, "fake.png"), "needle_here\n")

    File.write!(
      Path.join(dir, "huge.txt"),
      String.duplicate("a", 2 * 1024 * 1024 + 10) <> "needle_here\n"
    )

    assert {:ok, [%{path: "match.ex", line: 1}]} = Grep.run("needle_here", [], dir)
  end

  test "list_files returns relative sorted regular files", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "sub"))
    File.write!(Path.join(dir, "b.ex"), "ok")
    File.write!(Path.join(dir, "sub/a.ex"), "ok")

    assert Grep.list_files(dir) == ["b.ex", "sub/a.ex"]
  end

  test "symlink cycles terminate quickly and all symlink kinds are excluded", %{dir: dir} do
    outside = dir <> "-outside"
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)

    File.mkdir_p!(Path.join(dir, "a"))
    File.write!(Path.join(dir, "real.ex"), "needle\n")
    File.write!(Path.join(outside, "ext.ex"), "needle\n")

    # Cycle, external dir/file symlinks, internal file symlink, and dangling symlink.
    File.ln_s!(dir, Path.join(dir, "a/loop"))
    File.ln_s!(outside, Path.join(dir, "ext_dir"))
    File.ln_s!(Path.join(outside, "ext.ex"), Path.join(dir, "ext_file.ex"))
    File.ln_s!(Path.join(dir, "real.ex"), Path.join(dir, "internal_link.ex"))
    File.ln_s!(Path.join(dir, "missing.ex"), Path.join(dir, "dangling.ex"))

    assert Grep.list_files(dir) == ["real.ex"]
    assert {:ok, [%{path: "real.ex", line: 1}]} = Grep.run("needle", [], dir)
  end

  test "symlinked base directory still works", %{dir: dir} do
    File.write!(Path.join(dir, "ok.ex"), "needle\n")
    link = dir <> "-symbase"
    File.ln_s!(dir, link)
    on_exit(fn -> File.rm_rf!(link) end)

    assert Grep.list_files(link) == ["ok.ex"]
    assert {:ok, [%{path: "ok.ex", line: 1}]} = Grep.run("needle", [], link)
  end

  test "discovers dotfiles, keeps regular files named dist/tmp, and prunes junk dirs before descending",
       %{dir: dir} do
    File.write!(Path.join(dir, ".env.sample"), "sample\n")
    File.write!(Path.join(dir, "dist"), "regular file named dist\n")
    File.write!(Path.join(dir, "tmp"), "regular file named tmp\n")
    File.write!(Path.join(dir, "keep.ex"), "keep\n")

    for junk <- ["node_modules", ".git"] do
      junk_path = Path.join(dir, junk)
      File.mkdir_p!(junk_path)

      for i <- 1..30 do
        File.write!(Path.join(junk_path, "junk_#{i}.js"), "ignored\n")
      end
    end

    # If junk dirs were entered, 60+ entries would blow max_entries: 10.
    files = Grep.list_files(dir, max_entries: 10)
    assert files == [".env.sample", "dist", "keep.ex", "tmp"]
  end

  test "BFS max_files budget keeps root sentinel ahead of deep subtree", %{dir: dir} do
    File.write!(Path.join(dir, "root.ex"), "root\n")
    deep = Path.join(dir, "a/b/c")
    File.mkdir_p!(deep)

    for i <- 1..10 do
      File.write!(Path.join(deep, "f_#{i}.ex"), "deep\n")
    end

    files = Grep.list_files(dir, max_files: 3)
    assert "root.ex" in files
    assert length(files) == 3
  end

  test "exhausting max_dirs still collects regular files in already-admitted directories", %{
    dir: dir
  } do
    File.write!(Path.join(dir, "root.ex"), "root\n")
    File.mkdir_p!(Path.join(dir, "d1"))
    File.mkdir_p!(Path.join(dir, "d2"))
    File.write!(Path.join(dir, "d1/a.ex"), "a\n")
    File.write!(Path.join(dir, "d2/b.ex"), "b\n")

    # Root is already charged as 1 directory, so max_dirs: 1 prevents enqueuing d1/d2
    # while still discovering root.ex.
    assert Grep.list_files(dir, max_dirs: 1) == ["root.ex"]

    # max_dirs: 2 admits root + one child dir; root.ex and that child's file are both kept.
    files = Grep.list_files(dir, max_dirs: 2)
    assert "root.ex" in files
    assert length(files) == 2
  end

  test "depth cap includes files at max_depth and excludes deeper files", %{dir: dir} do
    File.write!(Path.join(dir, "l0.ex"), "0\n")
    File.mkdir_p!(Path.join(dir, "d1/d2"))
    File.write!(Path.join(dir, "d1/l1.ex"), "1\n")
    File.write!(Path.join(dir, "d1/d2/l2.ex"), "2\n")

    assert Grep.list_files(dir, max_depth: 0) == ["l0.ex"]
    assert Grep.list_files(dir, max_depth: 1) == ["d1/l1.ex", "l0.ex"]
    assert Grep.list_files(dir, max_depth: 2) == ["d1/d2/l2.ex", "d1/l1.ex", "l0.ex"]
  end

  test "unreadable directories do not crash and still return valid siblings", %{dir: dir} do
    File.write!(Path.join(dir, "ok.ex"), "ok\n")
    unreadable = Path.join(dir, "locked")
    File.mkdir_p!(unreadable)
    File.write!(Path.join(unreadable, "hidden.ex"), "hidden\n")
    File.chmod!(unreadable, 0o000)

    on_exit(fn -> File.chmod(unreadable, 0o755) end)

    files = Grep.list_files(dir)
    assert "ok.ex" in files

    {uid_out, 0} = System.cmd("id", ["-u"])

    if String.trim(uid_out) != "0" do
      refute "locked/hidden.ex" in files
    end
  end

  test "malformed non-UTF-8 raw filename is skipped without crashing", %{dir: dir} do
    File.write!(Path.join(dir, "good.ex"), "good\n")
    bad_path = Path.join(dir, "bad") <> <<0xFF, 0xFE>>

    case :prim_file.write_file(bad_path, "invalid utf8 name") do
      :ok ->
        assert Grep.list_files(dir) == ["good.ex"]

      {:error, _reason} ->
        # Some filesystems refuse non-UTF-8 names; valid sibling must still list.
        assert Grep.list_files(dir) == ["good.ex"]
    end
  end

  test "list_files_in scopes non-git traversal and rejects unsafe or junk dirs", %{dir: dir} do
    outside = dir <> "-outside"
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)

    File.mkdir_p!(Path.join(dir, "lib/nested"))
    File.mkdir_p!(Path.join(dir, "node_modules/pkg"))
    File.write!(Path.join(dir, "root.ex"), "root\n")
    File.write!(Path.join(dir, "lib/a.ex"), "a\n")
    File.write!(Path.join(dir, "lib/nested/b.ex"), "b\n")
    File.write!(Path.join(dir, "node_modules/pkg/index.js"), "junk\n")
    File.write!(Path.join(outside, "ext.ex"), "ext\n")
    File.ln_s!(outside, Path.join(dir, "symdir"))

    assert Grep.list_files_in(dir, "lib") == ["lib/a.ex", "lib/nested/b.ex"]
    assert Grep.list_files_in(dir, "lib/") == ["lib/a.ex", "lib/nested/b.ex"]
    assert Grep.list_files_in(dir, ".") == ["lib/a.ex", "lib/nested/b.ex", "root.ex"]
    assert Grep.list_files_in(dir, "node_modules") == []
    assert Grep.list_files_in(dir, "symdir") == []
    assert Grep.list_files_in(dir, "../") == []
    assert Grep.list_files_in(dir, "/etc") == []
    assert Grep.list_files_in(dir, "~/secret") == []
    assert Grep.list_files_in(dir, "lib\0bad") == []
  end

  test "list_files_in normalizes ./ and // and scopes git repos while rejecting symlinked subdirs",
       %{dir: dir} do
    # Non-git normalization
    File.mkdir_p!(Path.join(dir, "lib/nested"))
    File.write!(Path.join(dir, "lib/a.ex"), "a\n")
    File.write!(Path.join(dir, "lib/nested/b.ex"), "b\n")

    assert Grep.list_files_in(dir, "./lib") == ["lib/a.ex", "lib/nested/b.ex"]
    assert Grep.list_files_in(dir, "lib//nested") == ["lib/nested/b.ex"]

    # Git fixture
    git_dir = Path.join(System.tmp_dir!(), "brood_grep_git_#{System.unique_integer([:positive])}")
    outside = git_dir <> "-outside"
    File.mkdir_p!(Path.join(git_dir, "lib/nested"))
    File.mkdir_p!(outside)
    File.write!(Path.join(git_dir, ".gitignore"), "lib/ignored.ex\n")
    File.write!(Path.join(git_dir, "root.ex"), "root\n")
    File.write!(Path.join(git_dir, "lib/a.ex"), "a\n")
    File.write!(Path.join(git_dir, "lib/ignored.ex"), "ignored\n")
    File.write!(Path.join(git_dir, "lib/nested/b.ex"), "b\n")
    File.write!(Path.join(outside, "ext.ex"), "secret\n")
    File.ln_s!(outside, Path.join(git_dir, "lib/sym"))
    {_, 0} = System.cmd("git", ["init", "-q", git_dir])

    on_exit(fn ->
      File.rm_rf!(git_dir)
      File.rm_rf!(outside)
    end)

    assert Grep.list_files_in(git_dir, "./lib") == ["lib/a.ex", "lib/nested/b.ex"]
    assert Grep.list_files_in(git_dir, "lib//nested") == ["lib/nested/b.ex"]
    assert Grep.list_files_in(git_dir, "lib/sym") == []
    assert Grep.list_files_in(git_dir, "lib/a.ex") == []
  end

  test "non-positive or non-integer walk budget opts fall back to defaults", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "a"))
    File.write!(Path.join(dir, "root.ex"), "root\n")
    File.write!(Path.join(dir, "a/child.ex"), "child\n")

    expected = ["a/child.ex", "root.ex"]

    assert Grep.list_files(dir, max_files: nil, max_dirs: nil, max_entries: nil, max_depth: nil) ==
             expected

    assert Grep.list_files(dir, max_files: 0, max_dirs: 0, max_entries: 0, max_depth: -1) ==
             expected
  end

  test "budget truncation is deterministic across directory entries", %{dir: dir} do
    for name <- ~w(d.ex b.ex e.ex a.ex c.ex) do
      File.write!(Path.join(dir, name), name)
    end

    assert Grep.list_files(dir, max_files: 3) == ["a.ex", "b.ex", "c.ex"]
  end
end
