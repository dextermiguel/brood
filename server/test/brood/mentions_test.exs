defmodule Brood.Server.MentionsTest do
  use ExUnit.Case, async: false

  alias Brood.Server.{AgentMetadata, Conversation, ConversationStore, Dispatch, Mentions}

  setup do
    previous = System.get_env("BROOD_STATE_DIR")

    state_dir =
      Path.join(System.tmp_dir!(), "brood-mentions-#{System.unique_integer([:positive])}")

    System.put_env("BROOD_STATE_DIR", state_dir)

    root =
      Path.join(System.tmp_dir!(), "brood-mention-tree-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "README.md"), "# hello\n")
    File.write!(Path.join(root, "lib/prompt.ex"), "defmodule Prompt do\nend\n")
    File.write!(Path.join(root, "lib/notes.txt"), "keep this\n")
    File.mkdir_p!(Path.join(root, "lib/nested"))
    File.write!(Path.join(root, "lib/nested/deep.ex"), "nested\n")

    on_exit(fn ->
      if previous,
        do: System.put_env("BROOD_STATE_DIR", previous),
        else:
          System.put_env(
            "BROOD_STATE_DIR",
            Application.fetch_env!(:brood_server, :test_state_dir)
          )

      File.rm_rf(state_dir)
      File.rm_rf(root)
    end)

    %{root: root, state: state_dir}
  end

  test "tokens pick @paths after whitespace and strip trailing punctuation" do
    assert Mentions.tokens("look at @lib/prompt.ex.") == ["lib/prompt.ex"]
    assert Mentions.tokens("@README.md and @lib/notes.txt") == ["README.md", "lib/notes.txt"]
    assert Mentions.tokens("email alice@x.ai please") == []
    assert Mentions.tokens("ping @x.ai") == ["x.ai"]
  end

  test "resolve inlines small text and leaves missing tokens alone", %{root: root} do
    text = "please review @lib/prompt.ex and @missing.ex"

    assert {^text, context, []} = Mentions.resolve(text, root)
    assert context =~ "```lib/prompt.ex"
    assert context =~ "defmodule Prompt do"
    refute context =~ "missing.ex"

    assert Mentions.provider_text(%{text: text, mention_context: context}) =~
             "defmodule Prompt do"
  end

  test "resolve rejects traversal and lists directories", %{root: root} do
    text = "see @../secret and @lib"

    assert {^text, context, []} = Mentions.resolve(text, root)
    refute context =~ "secret"
    assert context =~ "Mentioned directory `lib`"
    assert context =~ "- lib/prompt.ex"
    assert context =~ "- lib/nested/deep.ex"
  end

  test "resolve notes large files instead of inlining", %{root: root} do
    big = Path.join(root, "huge.txt")
    File.write!(big, String.duplicate("a", 65 * 1024))

    text = "read @huge.txt"
    assert {^text, context, []} = Mentions.resolve(text, root)
    assert context =~ "too large to inline"
    refute context =~ String.duplicate("a", 100)
  end

  test "list includes files and ancestor directories", %{root: root} do
    paths = Mentions.list(root) |> Enum.map(& &1.path)
    assert "README.md" in paths
    assert "lib/prompt.ex" in paths
    assert "lib" in paths
    assert "lib/nested" in paths

    kinds = Map.new(Mentions.list(root), &{&1.path, &1.kind})
    assert kinds["lib"] == "dir"
    assert kinds["lib/prompt.ex"] == "file"
  end

  test "mention_context survives conversation store replay", %{root: root} do
    agent_id = "mention-store"
    text = "look at @lib/prompt.ex"
    {_text, context, []} = Mentions.resolve(text, root)

    :ok =
      ConversationStore.append_message(
        %{role: "user", text: text, mention_context: context},
        agent_id
      )

    assert {:ok, [%{role: "user", text: ^text, mention_context: ^context}]} =
             ConversationStore.load(agent_id)
  end

  test "conversation.submit attaches mention_context and provider input includes the file",
       %{root: root} do
    agent_id = "mention-submit"
    :ok = AgentMetadata.update(agent_id, %{project_root: root})
    parent = self()

    inference = fn messages ->
      send(parent, {:inference_started, self(), messages})
      receive do: ({:finish, text} -> {:ok, text})
    end

    {:ok, conv} =
      Conversation.start_link(name: nil, inference: inference, store: true, agent_id: agent_id)

    on_exit(fn ->
      if Process.alive?(conv), do: GenServer.stop(conv)
    end)

    text = "please review @lib/prompt.ex"
    assert {:ok, _} = Conversation.submit(text, conv)
    assert_receive {:inference_started, task, messages}, 1_000

    user = Enum.find(messages, &(&1.role == "user" and &1.text == text))
    assert user.mention_context =~ "defmodule Prompt do"

    snapshot = Conversation.snapshot(conv)
    stored = Enum.find(snapshot.messages, &(&1.role == "user" and &1.text == text))
    assert stored.mention_context =~ "Prompt"

    send(task, {:finish, "ok"})
  end

  test "project.files lists the scoped tree", %{root: root} do
    assert %{files: files, project_root: ^root} =
             Dispatch.handle(%{"id" => "files-1", "method" => "project.files"}, root)

    paths = Enum.map(files, & &1.path)
    assert "lib/prompt.ex" in paths
    assert "lib" in paths
  end

  test "project.files defaults a missing scope to the daemon project root" do
    daemon_root = Brood.Server.Paths.project_root()

    assert %{files: files, project_root: ^daemon_root} =
             Dispatch.handle(%{"id" => "files-2", "method" => "project.files"})

    assert is_list(files)
  end

  test "list enforces combined file + dir max_entries without orphan ancestors", %{root: root} do
    File.mkdir_p!(Path.join(root, "z/deep/branch"))
    File.write!(Path.join(root, "z/deep/branch/leaf.ex"), "leaf
")

    # Sorted files from fixture: README.md (1), lib/nested/deep.ex (3: lib, lib/nested, file),
    # lib/notes.txt (1), lib/prompt.ex (1), z/deep/branch/leaf.ex (4: z, z/deep, z/deep/branch, file).
    # With max_entries: 6, all 4 earlier files fit (total 6) and z/deep/branch/leaf.ex
    # must NOT emit partial/orphan ancestors z, z/deep, or z/deep/branch.
    entries = Mentions.list(root, max_entries: 6)
    paths = Enum.map(entries, & &1.path)

    assert length(entries) == 6
    assert paths == Enum.sort(Enum.uniq(paths))
    assert "README.md" in paths
    assert "lib/prompt.ex" in paths
    refute "z" in paths
    refute "z/deep" in paths
    refute "z/deep/branch" in paths
    refute "z/deep/branch/leaf.ex" in paths

    # Exact boundary: 6 fits all 4 earlier files; 10 also fits z/deep/branch/leaf.ex (6 + 4).
    assert length(Mentions.list(root, max_entries: 9)) == 6
    assert length(Mentions.list(root, max_entries: 10)) == 10
    assert "z/deep/branch/leaf.ex" in Enum.map(Mentions.list(root, max_entries: 10), & &1.path)

    # Non-positive or nil max_entries falls back to the default cap instead of disabling it.
    assert length(Mentions.list(root, max_entries: nil)) == 10
    assert length(Mentions.list(root, max_entries: 0)) == 10
  end

  test "scoped @lib and @lib/ mentions reject symlinked and junk dirs and respect gitignore",
       %{root: root} do
    outside = root <> "-outside"
    File.mkdir_p!(outside)
    File.mkdir_p!(Path.join(root, "node_modules/pkg"))
    File.write!(Path.join(outside, "ext.ex"), "secret
")
    File.write!(Path.join(root, "node_modules/pkg/index.js"), "junk
")
    File.ln_s!(outside, Path.join(root, "symdir"))
    on_exit(fn -> File.rm_rf!(outside) end)

    {_text, ctx_plain, []} = Mentions.resolve("check @lib", root)
    assert ctx_plain =~ "- lib/prompt.ex"
    assert ctx_plain =~ "- lib/nested/deep.ex"
    refute ctx_plain =~ "README.md"

    {_text, ctx_slash, []} = Mentions.resolve("check @lib/", root)
    assert ctx_slash =~ "- lib/prompt.ex"
    assert ctx_slash =~ "- lib/nested/deep.ex"
    refute ctx_slash =~ "README.md"

    {_text, ctx_sym, []} = Mentions.resolve("check @symdir", root)
    assert ctx_sym == nil

    {_text, ctx_junk, []} = Mentions.resolve("check @node_modules", root)
    assert ctx_junk == nil

    # Git fixture preserves .gitignore inside scoped directory listings.
    git_root =
      Path.join(System.tmp_dir!(), "brood-mention-git-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(git_root, "lib"))
    File.write!(Path.join(git_root, ".gitignore"), "lib/ignored.ex
")
    File.write!(Path.join(git_root, "lib/kept.ex"), "ok
")
    File.write!(Path.join(git_root, "lib/ignored.ex"), "nope
")
    {_, 0} = System.cmd("git", ["init", "-q", git_root])
    on_exit(fn -> File.rm_rf!(git_root) end)

    {_text, git_ctx, []} = Mentions.resolve("see @lib/", git_root)
    assert git_ctx =~ "- lib/kept.ex"
    refute git_ctx =~ "lib/ignored.ex"
  end

  test "resolve rejects symlinked ancestor directories (@symdir/secret.txt) in git and non-git",
       %{root: root} do
    outside = root <> "-sym-outside"
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "top-secret\n")
    File.ln_s!(outside, Path.join(root, "symdir"))
    on_exit(fn -> File.rm_rf!(outside) end)

    # Non-git root
    {_text, ctx_nongit, []} = Mentions.resolve("read @symdir/secret.txt", root)
    assert ctx_nongit == nil

    # Git root
    git_root =
      Path.join(System.tmp_dir!(), "brood-mention-symgit-#{System.unique_integer([:positive])}")

    File.mkdir_p!(git_root)
    File.write!(Path.join(git_root, "ok.ex"), "ok\n")
    File.ln_s!(outside, Path.join(git_root, "symdir"))
    {_, 0} = System.cmd("git", ["init", "-q", git_root])
    on_exit(fn -> File.rm_rf!(git_root) end)

    {_text, ctx_git, []} = Mentions.resolve("read @symdir/secret.txt", git_root)
    assert ctx_git == nil
  end

  test "resolve allows real filenames starting with double dots (..foo)", %{root: root} do
    File.write!(Path.join(root, "..foo"), "double-dot-content\n")

    {_text, context, []} = Mentions.resolve("check @..foo", root)
    assert context =~ "double-dot-content"
  end
end
