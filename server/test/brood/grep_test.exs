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
end
