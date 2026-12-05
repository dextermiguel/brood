defmodule Brood.ReadGatherTest do
  use ExUnit.Case, async: false

  alias Brood.Server.AgentMetadata

  setup do
    root = fresh_tmp!("project")
    {_, 0} = System.cmd("git", ["init", "-q"], cd: root, stderr_to_stdout: true)
    File.write!(Path.join(root, "README.txt"), "safe evidence\n")

    id = "read-gather-" <> Integer.to_string(System.unique_integer([:positive]))
    :ok = AgentMetadata.create(id, %{project_root: root})
    previous_id = Process.get(:brood_agent_id)
    Process.put(:brood_agent_id, id)

    on_exit(fn ->
      if previous_id,
        do: Process.put(:brood_agent_id, previous_id),
        else: Process.delete(:brood_agent_id)

      File.rm_rf(Path.dirname(AgentMetadata.path(id)))
      File.rm_rf(root)
    end)

    %{root: root}
  end

  test "read returns tagged project content and refuses an outside path", %{root: root} do
    assert {:ok, %{path: "README.txt", content: "safe evidence\n", bytes: 14}} =
             Brood.read("README.txt")

    outside = Path.join(Path.dirname(root), "outside.txt")
    File.write!(outside, "private\n")
    on_exit(fn -> File.rm(outside) end)

    assert {:error, :path_outside_project} = Brood.read(outside)
  end

  test "read rejects symlinks", %{root: root} do
    File.ln_s!(Path.join(root, "README.txt"), Path.join(root, "linked.txt"))
    assert {:error, :symlink_not_allowed} = Brood.read("linked.txt")
  end

  test "gather preserves successful siblings when another read fails" do
    results =
      Brood.gather(
        identity: :whoami,
        broken_search: {:grep, "("},
        file: {:read, "README.txt"},
        unsupported: {:edit, "README.txt"}
      )

    assert {:ok, id} = results.identity
    assert is_binary(id)
    assert {:error, {:invalid_pattern, _reason}} = results.broken_search
    assert {:ok, %{content: "safe evidence\n"}} = results.file
    assert {:error, {:unsupported_operation, {:edit, "README.txt"}}} = results.unsupported
  end

  defp fresh_tmp!(label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "brood-#{label}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    path
  end
end
