defmodule Brood.Server.DangerClassifierTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentRepl, DangerClassifier}

  test "allows a read-only expression and denies unsafe or unparsable code" do
    assert %{decision: :allow} = DangerClassifier.classify_elixir("File.cwd!()")

    assert %{decision: :deny, reason: reason} =
             DangerClassifier.classify_elixir(~s{File.write!("/tmp/no", "no")})

    assert reason =~ "mutates the filesystem"

    assert %{decision: :deny, reason: "source could not be parsed safely"} =
             DangerClassifier.classify_elixir("(")
  end

  test "a restrictive REPL rejects classified source before evaluation" do
    {:ok, repl} = AgentRepl.start_link(permission_mode: "approve")
    path = Path.join(System.tmp_dir!(), "classifier-#{System.unique_integer([:positive])}")

    assert {:error, reason} = AgentRepl.eval(repl, ~s{File.write!("#{path}", "no")})
    assert reason =~ "evaluation denied"
    refute File.exists?(path)
    assert {:ok, "2"} = AgentRepl.eval(repl, "1 + 1")
  end

  test "review skips read-only inspection and requires a gate for effects" do
    assert {:skip, reason} = DangerClassifier.review("1 + 1")
    assert reason =~ "no review-worthy operation"

    assert {:skip, _} =
             DangerClassifier.review(~S|File.read!(Path.join(project_root, "mix.exs"))|)

    assert {:skip, _} = DangerClassifier.review(~S|Brood.grep("authorize", include: "*.ex")|)
    assert {:skip, _} = DangerClassifier.review(~S|Brood.read("mix.exs")|)

    assert {:skip, _} =
             DangerClassifier.review(
               ~S|Brood.gather(identity: :whoami, source: {:read, "mix.exs"}, matches: {:grep, "defmodule", [include: "*.ex"]})|
             )

    assert {:skip, _} = DangerClassifier.review("Brood.whoami()")
    assert {:skip, _} = DangerClassifier.review("Brood.mcp()")
    assert {:skip, _} = DangerClassifier.review(~S|Brood.prune(tool_calls: ["call_1"])|)
    assert {:skip, _} = DangerClassifier.review(~S|Brood.unprune(tool_calls: ["call_1"])|)
    assert {:skip, _} = DangerClassifier.review("&File.read!/1")
    assert {:skip, _} = DangerClassifier.review("Brood.skills() |> Enum.map(& &1.name)")
    assert {:skip, _} = DangerClassifier.review("Enum.map(agents, & &1.id)")

    assert :required = DangerClassifier.review(~S|File.write!("/tmp/no", "no")|)
    assert :required = DangerClassifier.review(~S|Brood.sh("mix test")|)
    assert :required = DangerClassifier.review(~S|Brood.edit("a.ex", "old", "new")|)
    assert :required = DangerClassifier.review(~S|Brood.mcp("exa", "web_search_exa", %{})|)
    assert :required = DangerClassifier.review("&Brood.sh/1")
    assert :required = DangerClassifier.review("&Brood.mcp/3")
    assert :required = DangerClassifier.review("(")
    assert :required = DangerClassifier.review("mod.fun()")
    assert :required = DangerClassifier.review("Enum.each(mods, & &1.halt())")
    assert :required = DangerClassifier.review("Enum.each(mods, & &1.stop())")
    assert :required = DangerClassifier.review("apply(File, :read!, [path])")
    assert :required = DangerClassifier.review(~S|File.read!("/home/x/.ssh/id_rsa")|)
    assert :required = DangerClassifier.review(~S|File.read!(Path.join(home, "auth.json"))|)
    assert :required = DangerClassifier.review(~S|File.read!(Path.join(home, "secrets.json"))|)
    assert {:deny, reason} = DangerClassifier.hard_ban(~S|File.read!("/tmp/state/secrets.json")|)
    assert reason =~ "secret vault"
    assert :required = DangerClassifier.review("import File; write!(path, :x)")
  end

  test "hard_ban catches rm recursive/force flag permutations and find -delete without false positives" do
    for cmd <- [
          ~S|Brood.sh("rm -rf build")|,
          ~S|Brood.sh("rm -fr build")|,
          ~S|Brood.sh("rm -rfv build")|,
          ~S|Brood.sh("rm -r -f build")|,
          ~S|Brood.sh("rm -f -r build")|,
          ~S|Brood.sh("rm --recursive --force build")|,
          ~S|Brood.sh("rm --force --recursive build")|,
          ~S|Brood.sh("rm -r --force build")|,
          ~S|Brood.sh("rm --recursive -f build")|,
          ~S|Brood.sh("find . -delete")|,
          ~S|Brood.sh("find /tmp/x -name '*.log' -delete")|
        ] do
      assert {:deny, _reason} = DangerClassifier.hard_ban(cmd),
             "expected hard_ban to deny: #{cmd}"
    end

    for safe_cmd <- [
          ~S|Brood.sh("rm foo-r-f.txt")|,
          ~S|Brood.sh("rm -f single.tmp")|,
          ~S|Brood.sh("find . -name '*.ex'")|
        ] do
      assert :ok = DangerClassifier.hard_ban(safe_cmd),
             "expected hard_ban to allow: #{safe_cmd}"
    end
  end
end
