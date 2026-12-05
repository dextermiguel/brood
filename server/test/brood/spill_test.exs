defmodule Brood.Server.SpillTest do
  use ExUnit.Case, async: true

  alias Brood.Server.{BackgroundJobs, Spill}

  test "text within budget is returned untouched and writes no file" do
    assert Spill.bound("small", "spill-agent", "sh", 100) == "small"
  end

  test "oversized text is capped with a marker and preserved whole on disk" do
    text = String.duplicate("x", 150) <> "TAIL"
    bounded = Spill.bound(text, "spill-agent", "sh", 100)

    assert bounded =~ "output truncated at 100 chars"
    [_, path] = Regex.run(~r/full output: (.+)\]/, bounded)
    assert File.read!(path) == text
    assert String.starts_with?(bounded, String.duplicate("x", 100))
  end

  test "Brood.sh caps huge command output and spills the full text" do
    {output, 0} = Brood.sh("seq 1 20000")

    assert output =~ "output truncated at 16384 chars"
    [_, path] = Regex.run(~r/full output: (.+)\]/, output)
    full = File.read!(path)
    assert full =~ "\n20000\n"
    assert String.length(full) > 16_384
  end

  test "Brood.sh returns small output unchanged" do
    assert {"ok\n", 0} = Brood.sh("echo ok")
  end

  test "oversized background job results spill instead of being lost" do
    agent_id = "spill-job-#{System.unique_integer([:positive])}"
    big = String.duplicate("line of output\n", 1_000) <> "FINAL-MARKER"

    {:ok, job} = BackgroundJobs.start(agent_id, "big result", fn -> big end)
    job = await_terminal_job(agent_id, job.id)

    assert job.status == "completed"
    assert job.result =~ "output truncated at 4000 chars"
    [_, path] = Regex.run(~r/full output: (.+)\]/, job.result)
    assert File.read!(path) =~ "FINAL-MARKER"
  end

  test "oversized background job failure reasons spill too" do
    agent_id = "spill-job-#{System.unique_integer([:positive])}"
    big = String.duplicate("failure detail\n", 1_000) <> "FAIL-MARKER"

    {:ok, job} = BackgroundJobs.start(agent_id, "big failure", fn -> raise big end)
    job = await_terminal_job(agent_id, job.id)

    assert job.status == "failed"
    assert job.error =~ "output truncated at 4000 chars"
    [_, path] = Regex.run(~r/full output: (.+)\]/, job.error)
    assert File.read!(path) =~ "FAIL-MARKER"
  end

  defp await_terminal_job(agent_id, job_id, attempts \\ 50) do
    [job] = BackgroundJobs.list(agent_id) |> Enum.filter(&(&1.id == job_id))

    if job.status != "running" or attempts == 0 do
      job
    else
      Process.sleep(100)
      await_terminal_job(agent_id, job_id, attempts - 1)
    end
  end
end
