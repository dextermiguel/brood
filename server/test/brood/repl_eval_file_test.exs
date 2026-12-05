defmodule Brood.ReplEvalFileTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{AgentRepl, Paths, ReplFailure}

  defp start_repl(context), do: start_repl(context, "allow_all")

  defp start_repl(context, mode) do
    id = "eval-file-test-#{System.unique_integer([:positive])}"
    {:ok, repl} = AgentRepl.start_link(agent_id: id, permission_mode: mode)
    on_exit(fn -> File.rm_rf(Path.join([Paths.state_dir(), "agents", id])) end)
    Map.merge(context, %{repl: repl, agent_id: id})
  end

  setup :start_repl

  # The heredoc-slip source agents actually lose: a large eval whose closing
  # delimiter shares a line with text. Written via join so this test file
  # itself stays parseable.
  defp broken_source do
    "important = Enum.sum([1, 2, 3])\n" <>
      "brief = \"\"\"\n" <>
      "Do the thing.\n" <>
      "Report which.\"\"\"\n"
  end

  test "full loop: slip fails, the file is edited on disk, eval_file re-runs it",
       %{repl: repl} do
    assert {:error, reason} = AgentRepl.eval(repl, broken_source())
    assert reason =~ "missing terminator"
    assert reason =~ "Failed REPL script saved to:"
    [path] = failure_paths(reason)

    # The fix is ordinary file editing - no bespoke API is involved.
    assert {:ok, _} = Brood.edit(path, "Report which.\"\"\"", "Report which.\n\"\"\"")

    assert {:ok, rendered} = AgentRepl.eval(repl, eval_file(path))
    assert rendered =~ "Do the thing"

    # Bindings created by the evaluated file are visible to later evals.
    assert {:ok, "6"} = AgentRepl.eval(repl, "important")
    assert {:ok, brief} = AgentRepl.eval(repl, "brief")
    assert brief =~ "Report which"
  end

  test "a successful eval_file consumes the failure record it ran", %{repl: repl} do
    assert {:error, reason} = AgentRepl.eval(repl, "value = 1 +")
    [path] = failure_paths(reason)
    assert {:ok, _} = Brood.edit(path, "1 +", "1 + 1")

    assert {:ok, "2"} = AgentRepl.eval(repl, eval_file(path))
    refute File.exists?(path)
    assert [] = poll_failures(repl, 5)
  end

  test "eval_file runs with the session's existing bindings", %{repl: repl} do
    assert {:ok, "10"} = AgentRepl.eval(repl, "base = 10")
    assert {:error, reason} = AgentRepl.eval(repl, "total = base +")
    [path] = failure_paths(reason)
    assert {:ok, _} = Brood.edit(path, "base +", "base + 5")

    assert {:ok, "15"} = AgentRepl.eval(repl, eval_file(path))
    assert {:ok, "15"} = AgentRepl.eval(repl, "total")
  end

  test "an ordinary file is evaluated but never consumed", %{repl: repl} do
    path = Path.join(System.tmp_dir!(), "eval-file-#{System.unique_integer([:positive])}.exs")
    File.write!(path, "kept = 7\n")
    on_exit(fn -> File.rm(path) end)

    assert {:ok, "7"} = AgentRepl.eval(repl, eval_file(path))
    assert File.exists?(path)
    assert {:ok, "7"} = AgentRepl.eval(repl, "kept")
  end

  test "a failed eval_file names the path, keeps the file, and adds no new record",
       %{repl: repl} do
    assert {:error, first} = AgentRepl.eval(repl, "chained = 1 +")
    [path] = failure_paths(first)
    assert {:ok, _} = Brood.edit(path, "1 +", "2 +")

    assert {:error, second} = AgentRepl.eval(repl, eval_file(path))
    assert second =~ "eval_file of #{path} failed:"

    # The broken script stays exactly where it was, still the only candidate:
    # the outer one-line call does not bury it with a record of its own.
    assert File.read!(path) == "chained = 2 +"
    assert [%{path: ^path}] = poll_failures(repl, 5)

    # So fixes chain by editing the same file again.
    assert {:ok, _} = Brood.edit(path, "2 +", "2 + 40")
    assert {:ok, "42"} = AgentRepl.eval(repl, eval_file(path))
    assert {:ok, "42"} = AgentRepl.eval(repl, "chained")
  end

  test "an unreadable path fails closed without evaluating", %{repl: repl} do
    missing = Path.join(System.tmp_dir!(), "absent-#{System.unique_integer([:positive])}.exs")
    assert {:ok, rendered} = AgentRepl.eval(repl, eval_file(missing))
    assert rendered == inspect({:error, :enoent})
  end

  test "another agent's failure script is never consumed", %{repl: repl} do
    other = "eval-file-other-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf(Path.join([Paths.state_dir(), "agents", other])) end)
    assert {:ok, path} = ReplFailure.persist(other, "borrowed = 1 + 1\n")

    assert {:ok, "2"} = AgentRepl.eval(repl, eval_file(path))
    assert File.exists?(path)
    assert [%{path: ^path}] = ReplFailure.list(other, 5)
  end

  test "repl_failures lists this agent's failures newest first", %{repl: repl} do
    assert {:error, _} = AgentRepl.eval(repl, "older = 1 +")
    assert {:error, _} = AgentRepl.eval(repl, "newer = 2 +")

    assert {:ok, rendered} = AgentRepl.eval(repl, "Brood.repl_failures(2)")
    assert rendered =~ "newer = 2 +"
    assert rendered =~ "older = 1 +"

    [newest, _oldest] = poll_failures(repl, 2)
    assert newest.preview == "newer = 2 +"
  end

  # The outer `Brood.eval_file("/path")` call reveals nothing about what the
  # file does, so approving it cannot stand in for approving its contents.
  # The gate inside eval_file is what actually sees the source.
  describe "permission gate" do
    setup context do
      previous_key = System.get_env("TYPESAFE_API_KEY")
      System.put_env("TYPESAFE_API_KEY", "ts-test-key")

      on_exit(fn ->
        if previous_key,
          do: System.put_env("TYPESAFE_API_KEY", previous_key),
          else: System.delete_env("TYPESAFE_API_KEY")
      end)

      request = fn request ->
        source = request[:json][:state].elixir

        choice = if String.contains?(source, "forbidden_call"), do: "deny", else: "approve"

        {:ok,
         %{
           status: 200,
           body: %{
             "answers" => %{
               "decision" => %{
                 "type" => "choice",
                 "choice" => choice,
                 "confidence" => 0.9,
                 "probabilities" => %{choice => 0.9}
               },
               "reason" => %{
                 "type" => "choice",
                 "choice" => "unrelated",
                 "confidence" => 0.9,
                 "probabilities" => %{"unrelated" => 0.9}
               }
             }
           }
         }}
      end

      id = "eval-file-approve-#{System.unique_integer([:positive])}"

      {:ok, repl} =
        AgentRepl.start_link(agent_id: id, permission_mode: "approve", request: request)

      on_exit(fn -> File.rm_rf(Path.join([Paths.state_dir(), "agents", id])) end)
      Map.merge(context, %{repl: repl, agent_id: id})
    end

    test "the file's contents are authorized, not just the calling line", %{repl: repl} do
      path = Path.join(System.tmp_dir!(), "denied-#{System.unique_integer([:positive])}.exs")
      contents = "# forbidden_call\nstowaway = File.write!(#{inspect(path <> ".out")}, \"ran\")\n"
      File.write!(path, contents)
      on_exit(fn -> File.rm(path) end)

      assert {:ok, rendered} = AgentRepl.eval(repl, eval_file(path))
      assert rendered =~ "eval_file denied (rejected)"

      # Nothing ran: the binding was never created, and the file is untouched.
      assert {:ok, "false"} = AgentRepl.eval(repl, "Keyword.has_key?(binding(), :stowaway)")
      assert File.read!(path) == contents
      refute File.exists?(path <> ".out")
    end

    test "approved contents evaluate normally", %{repl: repl} do
      path = Path.join(System.tmp_dir!(), "allowed-#{System.unique_integer([:positive])}.exs")
      File.write!(path, "allowed_value = 4 + 4\n")
      on_exit(fn -> File.rm(path) end)

      assert {:ok, "8"} = AgentRepl.eval(repl, eval_file(path))
      assert {:ok, "8"} = AgentRepl.eval(repl, "allowed_value")
    end
  end

  defp eval_file(path), do: ~s|Brood.eval_file("#{path}")|

  defp failure_paths(reason) do
    Regex.run(~r/Failed REPL script saved to: (\S+)/, reason, capture: :all_but_first)
  end

  defp poll_failures(repl, limit) do
    {:ok, rendered} = AgentRepl.eval(repl, "Brood.repl_failures(#{limit})")
    {failures, _} = Code.eval_string(rendered)
    failures
  end
end
