defmodule Brood.Server.WorktreeDiffTest do
  # Not async: the store-reload tests swap BROOD_STATE_DIR, which is
  # process-global. Git fixtures live under System.tmp_dir!/1, never inside
  # this repository: a repo nested inside the project would resolve to the
  # parent .git and capture the project's own index.
  use ExUnit.Case, async: false

  alias Brood.Server.{ConversationStore, WorktreeDiff, WorktreeStats}

  describe "capture" do
    test "captures a File.write! edit as a unified diff" do
      tmp = new_repo!()
      write!(tmp, "lib/app.ex", "defmodule App do\n  def hi, do: 1\nend\n")
      commit_all!(tmp, "app baseline")

      before = WorktreeStats.capture(tmp)

      write!(
        tmp,
        "lib/app.ex",
        "defmodule App do\n  def hi, do: 1\n  def hello, do: :world\nend\n"
      )

      current = WorktreeStats.capture(tmp)

      changes = WorktreeStats.changes(before, current)
      assert changes.files_changed == 1
      assert changes.lines_changed == 1
      assert [entry] = changes.diff
      assert entry.path == "lib/app.ex"
      assert entry.status == "modified"
      assert entry.added == 1
      assert entry.removed == 0
      assert entry.truncated == false
      assert entry.patch =~ "diff --git a/lib/app.ex b/lib/app.ex"
      assert entry.patch =~ "+  def hello, do: :world"
    end

    test "a commit without worktree edits does not double-count settled diffs" do
      tmp = new_repo!()
      write!(tmp, "lib/app.ex", "defmodule App do\nend\n")
      write!(tmp, "notes.txt", "one\n")
      commit_all!(tmp, "baseline files")

      write!(
        tmp,
        "lib/app.ex",
        "defmodule App do\n  def hi, do: :ok\nend\n"
      )

      write!(tmp, "notes.txt", "one\ntwo\n")

      before = WorktreeStats.capture(tmp)
      commit_all!(tmp, "land the edits")
      current = WorktreeStats.capture(tmp)

      assert WorktreeStats.changes(before, current) == %{
               files_changed: 0,
               lines_changed: 0,
               diff: []
             }
    end

    test "captures a shell-command edit into the worktree" do
      tmp = new_repo!()
      write!(tmp, "notes.txt", "one\n")
      commit_all!(tmp, "notes baseline")

      before = WorktreeStats.capture(tmp)
      {_, 0} = System.cmd("sh", ["-lc", ~S(printf 'two\n' >> notes.txt)], cd: tmp)
      current = WorktreeStats.capture(tmp)

      assert [entry] = WorktreeStats.changes(before, current).diff
      assert entry.path == "notes.txt"
      assert entry.status == "modified"
      assert entry.added == 1
      assert entry.removed == 0
      assert entry.patch =~ "+two"
    end

    test "clips an oversized single-file patch at the per-file cap" do
      tmp = new_repo!()

      before = WorktreeStats.capture(tmp)
      write!(tmp, "big.ex", Enum.map_join(1..300, "\n", &"line #{&1}") <> "\n")
      current = WorktreeStats.capture(tmp)

      assert [entry] = WorktreeStats.changes(before, current).diff
      assert entry.status == "added"
      assert entry.truncated == true
      # Counts stay honest even though the patch body was clipped.
      assert entry.added == 300
      assert entry.removed == 0
      assert length(String.split(entry.patch, "\n")) <= 200
    end

    test "enforces the aggregate total cap across files" do
      tmp = new_repo!()

      before = WorktreeStats.capture(tmp)

      for index <- 1..15 do
        write!(tmp, "file_#{index}.ex", Enum.map_join(1..200, "\n", &"line #{&1}") <> "\n")
      end

      current = WorktreeStats.capture(tmp)
      entries = WorktreeStats.changes(before, current).diff
      assert length(entries) == 15
      assert Enum.all?(entries, & &1.truncated)

      total_patch_lines =
        Enum.reduce(entries, 0, fn entry, total ->
          total + length(String.split(entry.patch, "\n", trim: true))
        end)

      assert total_patch_lines <= 2000
      # The budget can exhaust entirely, leaving later files with an empty
      # (but still truncated-flagged) patch body rather than any overflow.
      assert Enum.any?(entries, &(&1.patch == ""))
      # Honest counts across the whole clipped set.
      assert Enum.reduce(entries, 0, &(&1.added + &2)) == 15 * 200
    end

    test "reports binary files as binary without hunk content" do
      tmp = new_repo!()

      before = WorktreeStats.capture(tmp)
      write!(tmp, "assets/logo.bin", <<0, 1, 2, 3, 255, 254, 0>>)
      current = WorktreeStats.capture(tmp)

      assert [entry] = WorktreeStats.changes(before, current).diff
      assert entry.status == "binary"
      assert entry.path == "assets/logo.bin"
      assert entry.added == 0
      assert entry.removed == 0
      refute entry.patch =~ "@@"
    end

    test "reports a deleted file as deleted with the pre-image path" do
      tmp = new_repo!()
      write!(tmp, "lib/old.ex", "defmodule Old do\n  def gone, do: :x\nend\n")
      commit_all!(tmp, "old baseline")

      before = WorktreeStats.capture(tmp)
      File.rm!(Path.join(tmp, "lib/old.ex"))
      current = WorktreeStats.capture(tmp)

      assert [entry] = WorktreeStats.changes(before, current).diff
      assert entry.status == "deleted"
      assert entry.path == "lib/old.ex"
      assert entry.added == 0
      assert entry.removed == 3
      assert entry.patch =~ "+++ /dev/null"
      assert entry.patch =~ "-defmodule Old"
    end
  end

  describe "degradation" do
    test "a non-git root yields nil trees and an empty diff" do
      tmp = fresh_tmp!()

      assert WorktreeDiff.tree(tmp) == nil
      assert WorktreeDiff.between(tmp, nil, nil) == []
      assert WorktreeDiff.between(tmp, "abc123", nil) == []
      assert WorktreeDiff.between(tmp, "abc123", "abc123") == []
    end

    test "WorktreeStats.changes with nil trees keeps counts and porcelain +/-" do
      tmp = fresh_tmp!()
      before = %{root: tmp, files: %{"greeting.txt" => {1, 0}}, tree: nil}
      current = %{root: tmp, files: %{"greeting.txt" => {3, 1}}, tree: nil}

      changes = WorktreeStats.changes(before, current)
      assert changes.files_changed == 1
      assert changes.lines_changed == 3
      assert [entry] = changes.diff
      assert entry.path == "greeting.txt"
      assert entry.added == 2
      assert entry.removed == 1
      assert entry.patch == ""
    end
  end

  describe "store reload" do
    @tag :tmp_dir
    test "tool rows persisted before diff capture still reload without a diff", %{tmp_dir: tmp} do
      with_state_dir(tmp, fn ->
        :ok =
          ConversationStore.append_message(
            %{
              role: "tool",
              tool: "elixir_repl",
              call_id: "call-legacy",
              code: "File.write!(path, contents)",
              status: "success",
              output: "ok",
              files_changed: 2,
              lines_changed: 17
            },
            "legacy-agent"
          )

        {:ok, [%{role: "tool"} = tool]} = ConversationStore.load("legacy-agent")
        assert tool.code == "File.write!(path, contents)"
        assert tool.status == "success"
        assert tool.files_changed == 2
        assert tool.lines_changed == 17
        assert tool.diff == []
      end)
    end

    @tag :tmp_dir
    test "tool rows with a diff payload survive the store reload", %{tmp_dir: tmp} do
      with_state_dir(tmp, fn ->
        :ok =
          ConversationStore.append_message(
            %{
              role: "tool",
              tool: "elixir_repl",
              call_id: "call-diff",
              code: "File.write!(path, contents)",
              status: "success",
              output: "ok",
              files_changed: 1,
              lines_changed: 1,
              diff: [
                %{
                  path: "app.ex",
                  status: "modified",
                  added: 1,
                  removed: 0,
                  patch: "diff --git a/app.ex b/app.ex\n@@ -1 +1 @@\n+def hello\n",
                  truncated: false
                }
              ]
            },
            "diff-agent"
          )

        {:ok, [%{role: "tool"} = tool]} = ConversationStore.load("diff-agent")
        assert [entry] = tool.diff
        assert entry.path == "app.ex"
        assert entry.status == "modified"
        assert entry.added == 1
        assert entry.removed == 0
        assert entry.patch =~ "+def hello"
        assert entry.truncated == false
      end)
    end
  end

  describe "index safety" do
    test "the temporary index never touches the real .git/index" do
      tmp = new_repo!()
      write!(tmp, "app.ex", "defmodule App do\nend\n")
      commit_all!(tmp, "app baseline")

      index = Path.join(tmp, ".git/index")
      mtime_before = File.stat!(index).mtime
      content_before = File.read!(index)

      before = WorktreeStats.capture(tmp)
      write!(tmp, "app.ex", "defmodule App do\n  def hi, do: 1\nend\n")
      current = WorktreeStats.capture(tmp)

      assert [entry] = WorktreeStats.changes(before, current).diff
      assert entry.path == "app.ex"

      assert File.stat!(index).mtime == mtime_before
      assert File.read!(index) == content_before
    end

    test "interleaved capture cycles do not corrupt each other" do
      tmp = new_repo!()
      write!(tmp, "a.txt", "a1\n")
      write!(tmp, "b.txt", "b1\n")
      commit_all!(tmp, "ab baseline")

      index = Path.join(tmp, ".git/index")
      content_before = File.read!(index)
      leftovers_before = Path.wildcard(Path.join(System.tmp_dir!(), "brood-index-*"))

      cycle = fn path, contents ->
        before = WorktreeStats.capture(tmp)
        File.write!(Path.join(tmp, path), contents)
        # Widen the window so the two cycles genuinely interleave.
        Process.sleep(rand_uniform(60))
        current = WorktreeStats.capture(tmp)
        {path, WorktreeStats.changes(before, current).diff}
      end

      results =
        [
          Task.async(fn -> cycle.("a.txt", "a1\na2\na3\n") end),
          Task.async(fn -> cycle.("b.txt", "b1\nb2\n") end)
        ]
        |> Task.await_many(60_000)

      assert Enum.any?(results, fn
               {"a.txt", diff} -> Enum.any?(diff, &(&1.path == "a.txt" and &1.added == 2))
               _ -> false
             end)

      assert Enum.any?(results, fn
               {"b.txt", diff} -> Enum.any?(diff, &(&1.path == "b.txt" and &1.added == 1))
               _ -> false
             end)

      # Neither cycle may touch the real index or leak temp indices.
      assert File.read!(index) == content_before
      assert Path.wildcard(Path.join(System.tmp_dir!(), "brood-index-*")) == leftovers_before
    end
  end

  defp rand_uniform(n), do: :rand.uniform(n)

  defp with_state_dir(tmp, fun) do
    System.put_env("BROOD_STATE_DIR", tmp)

    on_exit(fn ->
      System.put_env("BROOD_STATE_DIR", Application.fetch_env!(:brood_server, :test_state_dir))
    end)

    fun.()
  end

  # A standalone git repository outside the project tree. `git init` inside
  # the project would resolve to the parent repo and capture its real index.
  defp new_repo! do
    tmp = fresh_tmp!()
    git!(tmp, ["init", "-q"])
    git!(tmp, ["config", "user.email", "test@brood.local"])
    git!(tmp, ["config", "user.name", "WorktreeDiff Test"])
    git!(tmp, ["config", "commit.gpgsign", "false"])
    write!(tmp, "README.txt", "baseline\n")
    commit_all!(tmp, "baseline")
    tmp
  end

  test "caps oversized single-line patches by byte budget while keeping counts and valid UTF-8" do
    huge_line = String.duplicate("é", 25_000)

    entries = [
      %{
        path: "Server/maps/Scene_World.map.json",
        status: "modified",
        added: 1,
        removed: 1,
        patch: "+{\"data\":\"" <> huge_line <> "\"}",
        truncated: false
      }
    ]

    [clipped] = WorktreeDiff.cap_diff(entries)
    assert clipped.truncated == true
    assert clipped.added == 1
    assert clipped.removed == 1
    assert byte_size(clipped.patch) <= 32_768
    assert String.valid?(clipped.patch)
  end

  test "Dispatch.window_conversation bounds already-persisted oversized diffs on read" do
    huge_patch = String.duplicate("x", 100_000)

    conversation = %{
      messages: [
        %{
          role: "tool",
          tool: "elixir_repl",
          diff: [
            %{
              path: "big.json",
              status: "modified",
              added: 2,
              removed: 2,
              patch: huge_patch,
              truncated: false
            }
          ]
        }
      ]
    }

    windowed = Brood.Server.Dispatch.window_conversation(conversation, %{"limit" => 50})
    [%{diff: [diff_entry]}] = windowed.messages
    assert diff_entry.truncated == true
    assert byte_size(diff_entry.patch) <= 32_768
  end

  defp fresh_tmp! do
    tmp = Path.join(System.tmp_dir!(), "brood-wtd-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    tmp
  end

  defp commit_all!(tmp, message) do
    {_, 0} = git!(tmp, ["add", "-A"])
    {_, 0} = git!(tmp, ["commit", "-q", "-m", message])
    tmp
  end

  defp git!(tmp, args) do
    System.cmd("git", args, cd: tmp, stderr_to_stdout: true)
  end

  defp write!(tmp, path, contents) do
    File.mkdir_p!(Path.dirname(Path.join(tmp, path)))
    File.write!(Path.join(tmp, path), contents)
  end
end
