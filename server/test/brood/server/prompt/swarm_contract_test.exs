defmodule Brood.Server.Prompt.SwarmContractTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Prompt

  setup do
    dir = Path.join(System.tmp_dir!(), "swarm_contract_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  test "the swarm section is present for both the default and worker roles", %{dir: dir} do
    for role <- ["agent", "subagent"] do
      prompt = Prompt.compose(project_root: dir, role: role)
      assert prompt =~ "## Multi-agent collaboration"
      assert prompt =~ "### Worktrees"
    end
  end

  test "the swarm section renders identically regardless of which role requested it",
       %{dir: dir} do
    primary_section = swarm_section(Prompt.compose(project_root: dir, role: "agent"))
    subagent_section = swarm_section(Prompt.compose(project_root: dir, role: "subagent"))

    refute primary_section == ""
    # The inter-agent + checkout contract is shared infrastructure, not a
    # per-role delta: every agent must see the same swarm section.
    assert primary_section == subagent_section
  end

  test "the swarm section is omitted from a channel-owned prompt", %{dir: dir} do
    repo_section = swarm_section(Prompt.compose(project_root: dir))
    telegram_section = swarm_section(Prompt.compose(project_root: dir, channel: "telegram"))

    refute repo_section == ""
    assert telegram_section == ""
  end

  test "the worktree subsection substantially extends the swarm section", %{dir: dir} do
    full_section = swarm_section(Prompt.compose(project_root: dir))
    [before_worktrees, after_worktrees] = String.split(full_section, "### Worktrees", parts: 2)

    refute before_worktrees == ""
    # Operating rules (do the work here, check the roster, no user-as-bus,
    # spawn only for parallelism) are real guidance, not a heading.
    assert String.length(before_worktrees) > 800
    # The checkout contract (spawn-a-worktree, list, attach, remove, and the
    # rule that a worktree child never touches :root or the shared checkout)
    # is documented in real depth, not a one-line pointer.
    assert String.length(after_worktrees) > 600
  end

  defp swarm_section(prompt) do
    case String.split(prompt, "## Multi-agent collaboration", parts: 2) do
      [_] ->
        ""

      [_, rest] ->
        rest
        |> String.split(~r/\n## [A-Z]/, parts: 2)
        |> hd()
    end
  end
end
