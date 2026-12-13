defmodule Brood.Server.UpdateTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Brood.Server.Update

  @platform "darwin-arm64"
  @remote_version "v9.9.9-test"

  defp tmp_dir!(context_tag) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "brood-update-#{context_tag}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp zip!(entry_name, contents) do
    {:ok, {_name, zip}} =
      :zip.create(~c"archive.zip", [{String.to_charlist(entry_name), contents}], [:memory])

    zip
  end

  defp sha256(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

  # Builds an in-memory remote for the "latest" channel and returns
  # {fetch_fun, artifacts}. Corruptions let tests break specific pieces.
  defp remote(overrides \\ %{}) do
    terminal_bin = Map.get(overrides, :terminal_bin, "new terminal binary bytes")
    terminal_zip = zip!("brood-#{@platform}", terminal_bin)

    sums =
      Map.get(overrides, :sums, """
      #{sha256(terminal_zip)}  brood-#{@platform}.zip
      """)

    files = %{
      "latest/VERSION" => @remote_version <> "\n",
      "latest/SHA256SUMS" => sums,
      "latest/brood-#{@platform}.zip" => terminal_zip,
      "releases/#{@remote_version}/SHA256SUMS" => sums,
      "releases/#{@remote_version}/brood-#{@platform}.zip" => terminal_zip
    }

    test_pid = self()

    fetch = fn url ->
      send(test_pid, {:fetched, url})
      key = String.trim_leading(url, "https://updates.test/")

      case Map.fetch(files, key) do
        {:ok, body} -> {:ok, body}
        :error -> {:error, "HTTP 404 fetching #{url}"}
      end
    end

    {fetch, %{terminal_bin: terminal_bin}}
  end

  defp opts(state_dir, terminal_path, fetch, extra \\ []) do
    test_pid = self()

    Keyword.merge(
      [
        fetch: fetch,
        state_dir: state_dir,
        client_executable: terminal_path,
        current_version: "v0.0.1",
        platform: @platform,
        base_url: "https://updates.test",
        drain: fn -> send(test_pid, :drained) end,
        restart: fn -> send(test_pid, :restart_requested) end,
        broadcast: fn event -> send(test_pid, {:broadcast, event}) end
      ],
      extra
    )
  end

  defp collect_events do
    test_pid = self()
    collector = fn event -> send(test_pid, {:update_event, event}) end
    collector
  end

  defp received_events do
    receive_all([])
  end

  defp receive_all(acc) do
    receive do
      {:update_event, event} -> receive_all([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp write_terminal!(dir) do
    path = Path.join(dir, "brood")
    File.write!(path, "old terminal bytes")
    File.chmod!(path, 0o755)
    path
  end

  test "successful update replaces the terminal and writes the pending marker, then drains and restarts" do
    state_dir = tmp_dir!("ok")
    terminal = write_terminal!(tmp_dir!("term"))
    {fetch, artifacts} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{"type" => "update", "channel" => "latest"},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    events = received_events()

    assert Enum.map(events, &{&1[:event], &1[:stage]}) == [
             {"update_progress", "check"},
             {"update_progress", "download"},
             {"update_progress", "verify"},
             {"update_progress", "stage"},
             {"update_staged", nil},
             {"update_progress", "drain"},
             {"update_progress", "restart"}
           ]

    staged = Enum.find(events, &(&1[:event] == "update_staged"))
    assert staged.server_version == @remote_version
    assert staged.terminal_version == @remote_version

    # No server binary or pointer is staged: the terminal is the only artifact.
    refute File.exists?(Path.join(state_dir, "bin"))

    # Terminal executable replaced in place and still executable.
    assert File.read!(terminal) == artifacts.terminal_bin
    assert (File.stat!(terminal).mode &&& 0o100) == 0o100

    # Pending marker describes the staged terminal.
    pending = Jason.decode!(File.read!(Path.join(state_dir, "update-pending.json")))
    assert pending["terminal_version"] == @remote_version
    assert pending["terminal_path"] == Path.expand(terminal)
    assert {:ok, _, _} = DateTime.from_iso8601(pending["staged_at"])

    # No temp files leak from the atomic terminal replacement.
    refute Path.dirname(terminal) |> File.ls!() |> Enum.any?(&(&1 =~ ".tmp-"))

    # Drain runs before the injected restart callback; the runtime never stops.
    assert_received :drained
    assert_received :restart_requested
  end

  # A daemon outlives many terminal sessions, so BROOD_CLIENT_EXECUTABLE can
  # name a binary the user no longer invokes. The asking terminal sends the
  # path it is running from — the one on PATH — and both copies must move to
  # the new version, with the pending marker naming the installed one.
  test "the requesting terminal's own binary is replaced alongside the daemon launcher" do
    state_dir = tmp_dir!("installed")
    launcher = write_terminal!(tmp_dir!("launcher"))
    installed = write_terminal!(tmp_dir!("install"))
    {fetch, artifacts} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{"type" => "update", "channel" => "latest", "terminal_path" => installed},
               collect_events(),
               opts(state_dir, launcher, fetch)
             )

    assert File.read!(installed) == artifacts.terminal_bin
    assert File.read!(launcher) == artifacts.terminal_bin
    assert (File.stat!(installed).mode &&& 0o100) == 0o100

    pending = Jason.decode!(File.read!(Path.join(state_dir, "update-pending.json")))
    assert pending["terminal_path"] == Path.expand(installed)

    refute Path.dirname(installed) |> File.ls!() |> Enum.any?(&(&1 =~ ".tmp-"))
    assert_received :restart_requested
  end

  # A PATH entry is often a symlink to the real binary. Both names resolve to
  # one file, and replacing it twice would leave the second rename undoing the
  # first's inode; deduplication keeps a single atomic swap.
  test "a symlinked terminal path is replaced exactly once" do
    state_dir = tmp_dir!("symlink")
    installed = write_terminal!(tmp_dir!("install"))
    link_dir = tmp_dir!("link")
    link = Path.join(link_dir, "brood")
    :ok = File.ln_s(installed, link)
    {fetch, artifacts} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{"channel" => "latest", "terminal_path" => installed},
               collect_events(),
               opts(state_dir, link, fetch)
             )

    assert File.read!(installed) == artifacts.terminal_bin
    # The link is untouched: it still points at the replaced file.
    assert {:ok, _} = File.read_link(link)
    assert File.ls!(link_dir) == ["brood"]
  end

  # An update that cannot write the binary the user actually runs is a failed
  # update, not a quiet success — no pending marker, and update_failed names
  # the path that refused the write.
  test "an unwritable installed terminal fails the update instead of reporting success" do
    state_dir = tmp_dir!("readonly")
    launcher = write_terminal!(tmp_dir!("launcher"))
    install_dir = tmp_dir!("locked")
    installed = write_terminal!(install_dir)
    File.chmod!(install_dir, 0o500)
    on_exit(fn -> File.chmod(install_dir, 0o700) end)
    {fetch, _} = remote()

    assert {:error, reason} =
             Update.run(
               %{"channel" => "latest", "terminal_path" => installed},
               collect_events(),
               opts(state_dir, launcher, fetch)
             )

    assert reason =~ "could not replace terminal at #{installed}"

    events = received_events()
    assert List.last(events)[:event] == "update_failed"
    refute Enum.any?(events, &(&1[:event] == "update_staged"))

    assert File.read!(installed) == "old terminal bytes"
    refute File.exists?(Path.join(state_dir, "update-pending.json"))
    refute_received :restart_requested
  end

  test "a terminal path that is not an absolute existing file fails closed" do
    state_dir = tmp_dir!("badpath")
    launcher = write_terminal!(tmp_dir!("launcher"))
    {fetch, _} = remote()

    for {path, expected} <- [
          {"brood", "is not absolute"},
          {Path.join(state_dir, "gone"), "terminal executable not found"}
        ] do
      assert {:error, reason} =
               Update.run(
                 %{"channel" => "latest", "terminal_path" => path},
                 collect_events(),
                 opts(state_dir, launcher, fetch)
               )

      assert reason =~ expected
      assert File.read!(launcher) == "old terminal bytes"
      refute File.exists?(Path.join(state_dir, "update-pending.json"))
      refute_received :restart_requested
    end
  end

  test "checksum mismatch fails closed: terminal untouched, no pending marker" do
    state_dir = tmp_dir!("badsum")
    terminal = write_terminal!(tmp_dir!("term"))

    bad_sums = """
    #{String.duplicate("0", 64)}  brood-#{@platform}.zip
    """

    {fetch, _artifacts} = remote(%{sums: bad_sums})

    assert {:error, reason} =
             Update.run(
               %{"type" => "update", "channel" => "latest"},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    assert reason =~ "checksum mismatch"

    events = received_events()
    assert List.last(events)[:event] == "update_failed"
    refute Enum.any?(events, &(&1[:event] == "update_staged"))
    refute Enum.any?(events, &(&1[:stage] == "stage"))

    # Nothing was swapped: terminal untouched, no marker.
    assert File.read!(terminal) == "old terminal bytes"
    refute File.exists?(Path.join(state_dir, "update-pending.json"))
    refute_received :restart_requested
  end

  test "missing manifest entry fails closed before any staging" do
    state_dir = tmp_dir!("nosum")
    terminal = write_terminal!(tmp_dir!("term"))
    {fetch, _} = remote(%{sums: "\n"})

    assert {:error, reason} =
             Update.run(
               %{"channel" => "latest"},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    assert reason =~ "no checksum entry"
    refute File.exists?(Path.join(state_dir, "update-pending.json"))
    assert File.read!(terminal) == "old terminal bytes"
    refute_received :restart_requested
  end

  test "matching remote version reports update_current without staging or restart" do
    state_dir = tmp_dir!("current")
    terminal = write_terminal!(tmp_dir!("term"))
    {fetch, _} = remote()

    assert {:ok, :current} =
             Update.run(
               %{"channel" => "latest"},
               collect_events(),
               opts(state_dir, terminal, fetch, current_version: @remote_version)
             )

    events = received_events()
    assert [%{event: "update_progress", stage: "check"}, current] = events
    assert current.event == "update_current"
    assert current.version == @remote_version
    refute File.exists?(Path.join(state_dir, "update-pending.json"))
    refute_received :restart_requested
  end

  test "a pinned version downloads from its releases/ prefix without a VERSION check" do
    state_dir = tmp_dir!("pinned")
    terminal = write_terminal!(tmp_dir!("term"))
    {fetch, _} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{"channel" => "latest", "version" => @remote_version},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    urls = collect_fetched()
    assert Enum.all?(urls, &String.contains?(&1, "/releases/#{@remote_version}/"))
    refute Enum.any?(urls, &String.ends_with?(&1, "/VERSION"))
  end

  test "download failure aborts with update_failed and touches nothing" do
    state_dir = tmp_dir!("dlfail")
    terminal = write_terminal!(tmp_dir!("term"))

    fetch = fn url ->
      if String.ends_with?(url, "VERSION"),
        do: {:ok, @remote_version},
        else: {:error, "HTTP 500 fetching #{url}"}
    end

    assert {:error, reason} =
             Update.run(
               %{"channel" => "latest"},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    assert reason =~ "HTTP 500"
    assert List.last(received_events())[:event] == "update_failed"
    refute File.exists?(Path.join(state_dir, "update-pending.json"))
    refute_received :restart_requested
  end

  test "missing terminal executable path fails closed before downloads stage anything" do
    state_dir = tmp_dir!("noterm")
    {fetch, _} = remote()

    assert {:error, reason} =
             Update.run(
               %{"channel" => "latest"},
               collect_events(),
               opts(state_dir, Path.join(state_dir, "missing-brood"), fetch)
             )

    assert reason =~ "terminal executable not found"
    refute File.exists?(Path.join(state_dir, "update-pending.json"))
    refute_received :restart_requested
  end

  # The whole point of the record is that a session reconnecting after the
  # daemon's own update restart can still learn which binaries moved: it is
  # read back from disk by a caller holding no state but the directory.
  test "a successful install records the version and every replaced path, readable after a restart" do
    state_dir = tmp_dir!("record")
    launcher = write_terminal!(tmp_dir!("launcher"))
    installed = write_terminal!(tmp_dir!("install"))
    {fetch, _} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{"channel" => "latest", "terminal_path" => installed},
               collect_events(),
               opts(state_dir, launcher, fetch)
             )

    record = Update.installed_record(state_dir: state_dir)
    assert record.terminal_version == @remote_version

    assert Enum.sort(record.terminal_paths) ==
             Enum.sort([Path.expand(installed), Path.expand(launcher)])

    # Written by this daemon only; a terminal reads it, nothing else may.
    assert (File.stat!(Update.installed_record_path(state_dir)).mode &&& 0o777) == 0o600

    # Live sessions are told without waiting for a reconnect.
    assert_received {:broadcast, %{event: "terminal_installed", terminal_installed: announced}}
    assert announced.terminal_version == record.terminal_version
    assert Enum.sort(announced.terminal_paths) == Enum.sort(record.terminal_paths)
  end

  test "a failed install records nothing and announces nothing" do
    state_dir = tmp_dir!("norecord")
    terminal = write_terminal!(tmp_dir!("term"))

    bad_sums = """
    #{String.duplicate("0", 64)}  brood-#{@platform}.zip
    """

    {fetch, _} = remote(%{sums: bad_sums})

    assert {:error, _} =
             Update.run(
               %{"channel" => "latest"},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    assert Update.installed_record(state_dir: state_dir) == nil
    refute_received {:broadcast, _}
  end

  # This sits on the handshake path: a truncated or hand-edited file must read
  # as "nothing installed", never crash a connecting session.
  test "an absent or malformed record reads as nothing installed" do
    state_dir = tmp_dir!("badrecord")
    assert Update.installed_record(state_dir: state_dir) == nil

    for contents <- [
          "{",
          "{}",
          ~s({"terminal_version": "v1.0.0"}),
          ~s({"terminal_version": "", "terminal_paths": ["/usr/local/bin/brood"]}),
          ~s({"terminal_version": "v1.0.0", "terminal_paths": []}),
          ~s({"terminal_version": "v1.0.0", "terminal_paths": "/usr/local/bin/brood"})
        ] do
      File.write!(Update.installed_record_path(state_dir), contents)
      assert Update.installed_record(state_dir: state_dir) == nil
    end

    File.write!(
      Update.installed_record_path(state_dir),
      ~s({"terminal_version": "v1.0.0", "terminal_paths": ["/usr/local/bin/brood", 7]})
    )

    assert Update.installed_record(state_dir: state_dir) == %{
             terminal_version: "v1.0.0",
             terminal_paths: ["/usr/local/bin/brood"]
           }
  end

  test "restart_terminals true persists and broadcasts auto_restart true" do
    state_dir = tmp_dir!("auto_restart_true")
    terminal = write_terminal!(tmp_dir!("term_true"))
    {fetch, _} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{"channel" => "latest", "terminal_path" => terminal, "restart_terminals" => true},
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    record = Update.installed_record(state_dir: state_dir)
    assert record.terminal_version == @remote_version
    assert record.auto_restart == true
    assert is_binary(record.installed_at)

    assert_received {:broadcast, %{event: "terminal_installed", terminal_installed: announced}}
    assert announced.auto_restart == true
  end

  test "stale or missing installed_at downgrades auto_restart to false" do
    state_dir = tmp_dir!("auto_restart_stale")
    now = ~U[2026-12-13 12:00:00Z]
    recent_ts = DateTime.add(now, -300, :second) |> DateTime.to_iso8601()
    stale_ts = DateTime.add(now, -601, :second) |> DateTime.to_iso8601()

    File.write!(
      Update.installed_record_path(state_dir),
      Jason.encode!(%{
        terminal_version: "v2.0.0",
        terminal_paths: ["/usr/local/bin/brood"],
        auto_restart: true,
        installed_at: recent_ts
      })
    )

    assert %{
             terminal_version: "v2.0.0",
             terminal_paths: ["/usr/local/bin/brood"],
             auto_restart: true,
             installed_at: ^recent_ts
           } = Update.installed_record(state_dir: state_dir, now: now)

    File.write!(
      Update.installed_record_path(state_dir),
      Jason.encode!(%{
        terminal_version: "v2.0.0",
        terminal_paths: ["/usr/local/bin/brood"],
        auto_restart: true,
        installed_at: stale_ts
      })
    )

    assert %{
             terminal_version: "v2.0.0",
             terminal_paths: ["/usr/local/bin/brood"],
             auto_restart: false,
             installed_at: ^stale_ts
           } = Update.installed_record(state_dir: state_dir, now: now)

    File.write!(
      Update.installed_record_path(state_dir),
      Jason.encode!(%{
        terminal_version: "v2.0.0",
        terminal_paths: ["/usr/local/bin/brood"],
        auto_restart: true
      })
    )

    assert %{
             terminal_version: "v2.0.0",
             terminal_paths: ["/usr/local/bin/brood"],
             auto_restart: false
           } = Update.installed_record(state_dir: state_dir, now: now)
  end

  test "restart_terminals false or omitted persists and broadcasts auto_restart false" do
    state_dir = tmp_dir!("auto_restart_false")
    terminal = write_terminal!(tmp_dir!("term_false"))
    {fetch, _} = remote()

    assert {:ok, :staged} =
             Update.run(
               %{
                 "channel" => "latest",
                 "terminal_path" => terminal,
                 "restart_terminals" => false
               },
               collect_events(),
               opts(state_dir, terminal, fetch)
             )

    record = Update.installed_record(state_dir: state_dir)
    assert record.auto_restart == false

    assert_received {:broadcast, %{event: "terminal_installed", terminal_installed: announced}}
    assert announced.auto_restart == false
  end

  defp collect_fetched, do: collect_fetched([])

  defp collect_fetched(acc) do
    receive do
      {:fetched, url} -> collect_fetched([url | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
