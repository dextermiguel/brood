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
end
