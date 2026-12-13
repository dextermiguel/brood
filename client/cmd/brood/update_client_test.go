package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func writePendingUpdate(t *testing.T, state, terminalPath string) string {
	t.Helper()
	pending := updatePending{TerminalVersion: "v9.9.9", TerminalPath: terminalPath, StagedAt: "2026-08-09T00:00:00Z"}
	contents, err := json.Marshal(pending)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(state, "update-pending.json")
	if err := os.WriteFile(path, contents, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func writeExecutable(t *testing.T, dir, name string) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	return path
}

// /update must send the raw top-level update request, not a request/response
// method envelope.
func TestUpdateCommandSendsRawUpdateRequest(t *testing.T) {
	forceRestartRebuild(t, false)
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	m := newModel(&backend{messages: make(chan protocolMessage), stdin: writer})
	m.loading = false
	m.composer.SetValue("/update")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || !got.updating || got.status != "Checking for updates…" {
		t.Fatalf("/update = updating=%t status=%q cmd=%v", got.updating, got.status, cmd != nil)
	}
	if msg := cmd(); msg != nil {
		t.Fatalf("update request errored: %#v", msg)
	}
	writer.Close()
	var request map[string]any
	if err := json.NewDecoder(reader).Decode(&request); err != nil {
		t.Fatal(err)
	}
	if request["type"] != "update" || request["channel"] != "latest" {
		t.Fatalf("wire request = %#v, want type=update channel=latest", request)
	}
	if request["restart_terminals"] != true {
		t.Fatalf("wire request restart_terminals = %#v, want true", request["restart_terminals"])
	}
	if _, hasID := request["id"]; hasID {
		t.Fatalf("update request leaked id field: %#v", request)
	}
	if _, hasMethod := request["method"]; hasMethod {
		t.Fatalf("update request leaked method field: %#v", request)
	}
	// This is a source build: it owns no installed binary, so it must never
	// name one for the daemon to overwrite.
	if path, _ := request["terminal_path"].(string); path != "" {
		t.Fatalf("source build advertised terminal_path %q", path)
	}

	// A second /update while one is in flight is refused locally.
	got.composer.SetValue("/update")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd != nil || got.status != "Update already in progress" {
		t.Fatalf("second /update = status=%q cmd=%v", got.status, cmd != nil)
	}
}

// The daemon only knows the executable that launched it, which may be an old
// location a long-lived daemon captured sessions ago. A packaged terminal must
// name its own binary — symlinks resolved — so /update replaces what the
// user's PATH actually resolves to. Source builds and remote gateway sessions
// must stay silent: neither owns a local installed binary worth replacing.
func TestUpdateRequestNamesTheInstalledTerminal(t *testing.T) {
	dir := t.TempDir()
	installed := writeExecutable(t, dir, "brood")
	link := filepath.Join(dir, "brood-link")
	if err := os.Symlink(installed, link); err != nil {
		t.Fatal(err)
	}
	plain := filepath.Join(dir, "not-executable")
	if err := os.WriteFile(plain, []byte("data"), 0o600); err != nil {
		t.Fatal(err)
	}
	at := func(path string) func() (string, error) {
		return func() (string, error) { return path, nil }
	}
	// macOS temp dirs live behind /var -> /private/var, so the expected answer
	// is the fully resolved path, not the one handed to os.Symlink.
	resolved, err := filepath.EvalSymlinks(installed)
	if err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		name             string
		self             func() (string, error)
		packaged, remote bool
		want             string
	}{
		{"packaged names its own binary", at(installed), true, false, resolved},
		{"symlink resolves to the real file", at(link), true, false, resolved},
		{"source build stays silent", at(installed), false, false, ""},
		{"remote gateway stays silent", at(installed), true, true, ""},
		{"unresolvable executable stays silent", func() (string, error) { return "", os.ErrNotExist }, true, false, ""},
		{"non-executable path stays silent", at(plain), true, false, ""},
		{"missing file stays silent", at(filepath.Join(dir, "gone")), true, false, ""},
	}
	for _, tc := range cases {
		request := updateRequestPayload("latest", tc.self, tc.packaged, tc.remote, true)
		if request["type"] != "update" || request["channel"] != "latest" || request["restart_terminals"] != true {
			t.Fatalf("%s: envelope = %#v", tc.name, request)
		}
		got, _ := request["terminal_path"].(string)
		if got != tc.want {
			t.Fatalf("%s: terminal_path = %q, want %q", tc.name, got, tc.want)
		}
	}
}

// Every extracted server copy but the current one is housekeeping debris; the
// state dir must not grow one binary per release forever.
func TestPruneStagedBinariesKeepsOnlyTheCurrentServer(t *testing.T) {
	dir := t.TempDir()
	keep := writeExecutable(t, dir, "server-newhash")
	stale := writeExecutable(t, dir, "server-oldhash")
	unrelated := writeExecutable(t, dir, "brood-dev")
	if err := os.Mkdir(filepath.Join(dir, "server-directory"), 0o700); err != nil {
		t.Fatal(err)
	}

	pruneStagedBinaries(dir, "server-", keep)

	for _, path := range []string{keep, unrelated, filepath.Join(dir, "server-directory")} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("prune removed %s: %v", path, err)
		}
	}
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Fatalf("stale staged server survived (err=%v)", err)
	}
	// A missing directory is not an error: nothing has been staged yet.
	pruneStagedBinaries(filepath.Join(dir, "gone"), "server-", "")
}

func TestUpdateProtocolEventsDriveStatus(t *testing.T) {
	m := testModel()

	m.applyProtocol(protocolMessage{Type: "event", Event: "update_progress", Stage: "download", Detail: "brood-darwin-arm64.zip"})
	if !m.updating || m.status != "Updating · downloading terminal · brood-darwin-arm64.zip" {
		t.Fatalf("progress status = %q updating=%t", m.status, m.updating)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "update_failed", Reason: "checksum mismatch"})
	if m.updating || m.updateRestarting || m.status != "Update failed: checksum mismatch" {
		t.Fatalf("failed status = %q updating=%t restarting=%t", m.status, m.updating, m.updateRestarting)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "update_current", Version: "v0.1.0"})
	if m.status != "Already up to date (v0.1.0)" {
		t.Fatalf("current status = %q", m.status)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "update_staged", ServerVersion: "v0.2.0", TerminalVersion: "v0.2.0"})
	if !m.updateRestarting || m.updating {
		t.Fatalf("staged left updating=%t restarting=%t", m.updating, m.updateRestarting)
	}
	if m.status != "Update staged (server v0.2.0, terminal v0.2.0) — daemon restarting…" {
		t.Fatalf("staged status = %q", m.status)
	}
}

// After update_staged the daemon exits 75 and the supervisor relaunches it.
// The resulting backend.exited error must render as an expected restart and
// still arm the automatic reconnect loop.
func TestBackendExitAfterUpdateStagedShowsRestartingState(t *testing.T) {
	m := testModel()
	m.applyProtocol(protocolMessage{Type: "event", Event: "update_staged", ServerVersion: "v0.2.0", TerminalVersion: "v0.2.0"})

	updated, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{Type: "error", Event: "backend.exited", Error: "BEAM exited (exit 75)"}})
	if !updated.backendStopped {
		t.Fatal("backend exit did not latch backendStopped")
	}
	if updated.status != updateRestartingStatus {
		t.Fatalf("status = %q, want %q", updated.status, updateRestartingStatus)
	}
	if cmd == nil {
		t.Fatal("no reconnect command scheduled after update restart")
	}
	if details, kind := updated.systemSlot(time.Now()); details != updateRestartingStatus || kind != noticeConnection {
		t.Fatalf("system slot = %q (kind %d)", details, kind)
	}
}

// Reconnecting after the update restart clears the restart latch and surfaces
// the pending-update notice from update-pending.json in the footer.
func TestReconnectSurfacesUpdatePendingNotice(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	writePendingUpdate(t, state, filepath.Join(state, "missing-terminal"))

	m := testModel()
	m.width = 100
	m.updateRestarting = true
	m.backendStopped = true
	fresh := &backend{messages: make(chan protocolMessage)}
	updated, _ := m.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: fresh})
	if updated.updateRestarting {
		t.Fatal("reconnect kept updateRestarting latched")
	}
	if !updated.updateReady {
		t.Fatal("reconnect did not surface the pending update")
	}
	d := updated.footerData(time.Now())
	if d.system != updateReadyNotice || d.systemKind != noticeUpdate {
		t.Fatalf("footer slot = %q (kind %d), want %q", d.system, d.systemKind, updateReadyNotice)
	}
	if d.rows() != footerHeight {
		t.Fatalf("footer rows = %d, want constant %d", d.rows(), footerHeight)
	}

	// A stopped backend suppresses the notice in favor of the disconnect row.
	updated.backendStopped = true
	if d := updated.footerData(time.Now()); d.systemKind == noticeUpdate {
		t.Fatalf("stopped footer kept update notice %q", d.system)
	}
}

// Startup must also surface a pending update staged while the terminal was
// not running.
func TestNewModelLoadsPendingUpdateNotice(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	writePendingUpdate(t, state, "/nonexistent")
	m := newModel(&backend{messages: make(chan protocolMessage)})
	if !m.updateReady {
		t.Fatal("newModel missed update-pending.json")
	}

	// Corrupt pending file reads as no update (fail closed).
	if err := os.WriteFile(filepath.Join(state, "update-pending.json"), []byte("{nope"), 0o600); err != nil {
		t.Fatal(err)
	}
	m = newModel(&backend{messages: make(chan protocolMessage)})
	if m.updateReady {
		t.Fatal("corrupt update-pending.json reported an update")
	}
}

// Ctrl+U and /restart-terminal must be the same command path: identical
// status, identical quit behavior, identical pending-file handling.
func TestCtrlURoutesThroughRestartTerminalCommand(t *testing.T) {
	run := func(t *testing.T, invoke func(model) (model, tea.Cmd)) {
		t.Helper()
		forceRestartRebuild(t, false)
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		target := writeExecutable(t, state, "brood-next")
		pendingPath := writePendingUpdate(t, state, target)
		defer takeTerminalRestartTarget()

		m := testModel()
		m.loading = false
		m.updateReady = true
		m.composer.SetValue("draft in progress")
		got, cmd := invoke(m)
		if got.status != "Restarting terminal…" {
			t.Fatalf("status = %q", got.status)
		}
		if got.updateReady {
			t.Fatal("updateReady still set after restart command")
		}
		if got.composer.Value() != "" {
			t.Fatalf("composer not cleared: %q", got.composer.Value())
		}
		if cmd == nil {
			t.Fatal("no command returned")
		}
		if _, ok := cmd().(tea.QuitMsg); !ok {
			t.Fatal("restart did not quit the program")
		}
		if _, err := os.Stat(pendingPath); !os.IsNotExist(err) {
			t.Fatalf("update-pending.json not deleted (err=%v)", err)
		}
		if takeTerminalRestartTarget() != target {
			t.Fatal("restart target not staged for exec")
		}
	}

	t.Run("shortcut", func(t *testing.T) {
		run(t, func(m model) (model, tea.Cmd) {
			next, cmd, ok := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlU})
			if !ok {
				t.Fatal("ctrl+u not consumed while update pending")
			}
			return next, cmd
		})
	})
	t.Run("command", func(t *testing.T) {
		run(t, func(m model) (model, tea.Cmd) {
			m.composer.SetValue("/restart-terminal")
			updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
			return updated.(model), cmd
		})
	})
}

// Without a valid exec target the pending file must survive so the update
// stays applicable, and the failure is reported instead of quitting.
func TestRestartTerminalKeepsPendingFileWhenNoTargetExists(t *testing.T) {
	forceRestartRebuild(t, false)
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	pendingPath := writePendingUpdate(t, state, filepath.Join(state, "gone"))

	previous := currentExecutable
	previousLookPath := execLookPath
	currentExecutable = func() (string, error) { return "", os.ErrNotExist }
	execLookPath = func(string) (string, error) { return "", os.ErrNotExist }
	defer func() {
		currentExecutable = previous
		execLookPath = previousLookPath
	}()

	m := testModel()
	got, cmd := m.restartTerminal()
	if cmd != nil {
		t.Fatal("restart quit despite having no exec target")
	}
	if got.status != "Restart failed: no executable terminal binary found — update kept pending" {
		t.Fatalf("status = %q", got.status)
	}
	if _, err := os.Stat(pendingPath); err != nil {
		t.Fatalf("update-pending.json was removed on failure: %v", err)
	}
	if takeTerminalRestartTarget() != "" {
		t.Fatal("restart target staged despite failure")
	}
}

// A stale pending path falls back to the running executable; the pending file
// is deleted because a valid target was found.
func TestRestartTerminalFallsBackToOwnExecutable(t *testing.T) {
	forceRestartRebuild(t, false)
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	pendingPath := writePendingUpdate(t, state, filepath.Join(state, "gone"))
	self := writeExecutable(t, state, "brood-self")

	previous := currentExecutable
	currentExecutable = func() (string, error) { return self, nil }
	defer func() { takeTerminalRestartTarget(); currentExecutable = previous }()

	m := testModel()
	got, cmd := m.restartTerminal()
	if cmd == nil || got.status != "Restarting terminal…" {
		t.Fatalf("fallback restart = status=%q cmd=%v", got.status, cmd != nil)
	}
	if _, err := os.Stat(pendingPath); !os.IsNotExist(err) {
		t.Fatalf("pending file kept after successful fallback (err=%v)", err)
	}
	if takeTerminalRestartTarget() != self {
		t.Fatal("fallback target not staged")
	}
}

func TestVersionFlagParses(t *testing.T) {
	parsed, err := parseArgs([]string{"--version"})
	if err != nil || parsed.kind != commandVersion {
		t.Fatalf("--version = %#v err=%v", parsed, err)
	}
	if version == "" {
		t.Fatal("version must never be empty; dev builds report \"dev\"")
	}
}

// supervisorExecutable feeds launchDaemon's spawn path. After the update
// atomically replaces the terminal binary, os.Executable() can resolve to
// the deleted old inode (Linux /proc/self/exe), so a valid pending
// terminal_path must win; every invalid pending shape falls back to self.
func TestSupervisorExecutablePathSelection(t *testing.T) {
	dir := t.TempDir()
	staged := filepath.Join(dir, "brood")
	if err := os.WriteFile(staged, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	nonExecutable := filepath.Join(dir, "plain")
	if err := os.WriteFile(nonExecutable, []byte("data"), 0o600); err != nil {
		t.Fatal(err)
	}
	self := func() (string, error) { return "/fallback/brood", nil }

	cases := []struct {
		name       string
		pending    updatePending
		hasPending bool
		want       string
	}{
		{"valid pending path wins", updatePending{TerminalPath: staged}, true, staged},
		{"no pending falls back", updatePending{}, false, "/fallback/brood"},
		{"empty path falls back", updatePending{TerminalPath: ""}, true, "/fallback/brood"},
		{"relative path falls back", updatePending{TerminalPath: "brood"}, true, "/fallback/brood"},
		{"missing file falls back", updatePending{TerminalPath: filepath.Join(dir, "gone")}, true, "/fallback/brood"},
		{"non-executable falls back", updatePending{TerminalPath: nonExecutable}, true, "/fallback/brood"},
		{"directory falls back", updatePending{TerminalPath: dir}, true, "/fallback/brood"},
	}
	for _, tc := range cases {
		got, err := supervisorExecutableWithPreference(tc.pending, tc.hasPending, self, true)
		if err != nil || got != tc.want {
			t.Fatalf("%s: supervisorExecutable = (%q, %v), want (%q, nil)", tc.name, got, err, tc.want)
		}
	}

	// A failing os.Executable with no valid pending propagates the error.
	failing := func() (string, error) { return "", os.ErrNotExist }
	if _, err := supervisorExecutableWithPreference(updatePending{}, false, failing, true); err == nil {
		t.Fatal("expected error when self lookup fails and no pending path is valid")
	}
	// But a valid pending path masks a failing self lookup.
	if got, err := supervisorExecutableWithPreference(updatePending{TerminalPath: staged}, true, failing, true); err != nil || got != staged {
		t.Fatalf("valid pending with failing self = (%q, %v)", got, err)
	}

	// Source-checkout builds must never hand their daemon supervisor to a
	// staged packaged release. They keep using the current go-run executable,
	// whose backendCommand launches the development Mix server.
	if got, err := supervisorExecutableWithPreference(updatePending{TerminalPath: staged}, true, self, false); err != nil || got != "/fallback/brood" {
		t.Fatalf("development supervisor selection = (%q, %v), want dev executable", got, err)
	}
}

// /version opens a stable build-information card and refreshes the server
// version through the request/response path. Routine status changes must not
// make the command's result disappear.
func TestVersionCommandShowsPersistentOverlay(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	b := &backend{messages: make(chan protocolMessage), stdin: writer, pending: make(map[string]requestContext), serverVersion: "v1.0.0"}
	m := newModel(b)
	m.loading = false
	m.width, m.height = 80, 24
	m.composer.SetValue("/version")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || !got.showVersion || !got.versionRefreshing {
		t.Fatalf("/version = show=%v refreshing=%v cmd=%v", got.showVersion, got.versionRefreshing, cmd != nil)
	}
	if view := got.View(); !strings.Contains(view, "Terminal") || !strings.Contains(view, version) || !strings.Contains(view, "v1.0.0") {
		t.Fatalf("version overlay missing build information:\n%s", view)
	}
	if msg := cmd(); msg != nil {
		t.Fatalf("version request errored: %#v", msg)
	}
	writer.Close()
	var request map[string]any
	if err := json.NewDecoder(reader).Decode(&request); err != nil {
		t.Fatal(err)
	}
	if request["type"] != "request" || request["method"] != "server.version" {
		t.Fatalf("wire request = %#v, want type=request method=server.version", request)
	}

	id, _ := request["id"].(string)
	got.applyProtocol(protocolMessage{Type: "response", ID: id, sourceID: b.connectionID, Result: json.RawMessage(`{"version":"v9.9.9"}`)})
	got.status = "Connected" // ordinary status traffic must not hide the result
	if view := got.View(); !strings.Contains(view, "v9.9.9") || strings.Contains(view, "refreshing") {
		t.Fatalf("version overlay after response:\n%s", view)
	}
	closed, _ := got.Update(tea.KeyMsg{Type: tea.KeyEsc})
	if closed.(model).showVersion {
		t.Fatal("version overlay remained open after dismissal")
	}
}

// A broadcast update_available event surfaces the banner row beneath the
// status bar and clears once the update is current or staged.
func TestUpdateAvailableBanner(t *testing.T) {
	m := newModel(&backend{messages: make(chan protocolMessage)})
	m.loading = false
	m.width = 80

	m.applyProtocol(protocolMessage{Type: "event", Event: "update_available", Version: "v9.9.9"})
	d := m.footerData(time.Now())
	if !strings.Contains(d.system, "v9.9.9") || !strings.Contains(d.system, "/update") || d.systemKind != noticeUpdate {
		t.Fatalf("update slot = %q (kind %d), want version and /update hint", d.system, d.systemKind)
	}

	// A staged update replaces the availability hint with the restart notice.
	m.updateReady = true
	if d := m.footerData(time.Now()); d.system != updateReadyNotice || d.systemKind != noticeUpdate {
		t.Fatalf("staged notice = %q", d.system)
	}
	m.updateReady = false

	m.applyProtocol(protocolMessage{Type: "event", Event: "update_current", Version: "v9.9.9"})
	if d := m.footerData(time.Now()); d.systemKind == noticeUpdate {
		t.Fatalf("banner after update_current = %q, want cleared", d.system)
	}
}

// A direct-child BEAM exiting with the restart code (75) must read as a
// restart in progress — backendStopped latches so the envelope pump schedules
// an automatic reconnect, which relaunches through the detached supervisor.
func TestBackendRestartingEventTriggersReconnect(t *testing.T) {
	m := newModel(&backend{messages: make(chan protocolMessage)})
	m.loading = false

	m.applyProtocol(protocolMessage{Type: "error", Event: "backend.restarting", Error: "Daemon restarting…"})
	if !m.backendStopped {
		t.Fatal("backend.restarting must latch backendStopped so reconnect kicks in")
	}
}

func TestReconnectPreservesUpdateAvailable(t *testing.T) {
	m := testModel()
	m.loading = false
	m.updateAvailable = ""
	fresh := &backend{messages: make(chan protocolMessage), updateAvailable: "v9.9.9"}
	updated, _ := m.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: fresh})
	if updated.updateAvailable != "v9.9.9" {
		t.Fatalf("reconnect dropped updateAvailable: %q", updated.updateAvailable)
	}
	if updated.backend != fresh {
		t.Fatal("reconnect did not adopt the new backend")
	}
}

func TestReconnectClearsUpdateAvailableOnRemote(t *testing.T) {
	m := testModel()
	m.updateAvailable = "v9.9.9"
	fresh := &backend{messages: make(chan protocolMessage), updateAvailable: "v9.9.9", remote: true}
	updated, _ := m.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: fresh})
	if updated.updateAvailable != "" {
		t.Fatalf("remote reconnect kept updateAvailable %q", updated.updateAvailable)
	}
}

func TestParseArgsUpdate(t *testing.T) {
	parsed, err := parseArgs([]string{"update"})
	if err != nil || parsed.kind != commandUpdate {
		t.Fatalf("parse update: kind=%v err=%v", parsed.kind, err)
	}
	if _, err := parseArgs([]string{"update", "extra"}); err == nil {
		t.Fatal("update should reject extra args")
	}
}

func TestUpdateAvailableEmptyVersionClearsBanner(t *testing.T) {
	m := testModel()
	m.loading = false
	m.updateAvailable = "v9.9.9"
	m.applyProtocol(protocolMessage{Type: "event", Event: "update_available", Version: ""})
	if m.updateAvailable != "" {
		t.Fatalf("empty version should clear notice, got %q", m.updateAvailable)
	}
}

// forceRestartRebuild pins the restart flavor for a test: true exercises the
// source-build recompile path, false the packaged exec-target path.
func forceRestartRebuild(t *testing.T, enabled bool) {
	t.Helper()
	previous := rebuildOnRestart
	rebuildOnRestart = enabled
	t.Cleanup(func() { rebuildOnRestart = previous })
}

// writeFakeCheckout creates a directory shaped like the client module so
// findClientDir accepts it.
func writeFakeCheckout(t *testing.T) string {
	t.Helper()
	checkout := t.TempDir()
	if err := os.MkdirAll(filepath.Join(checkout, "cmd", "brood"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(checkout, "cmd", "brood", "main.go"), []byte("package main\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	return checkout
}

// A source build's /restart-terminal must deliver new code: it recompiles the
// checkout and stages the fresh binary for exec instead of re-running the
// stale binary that launched this process.
func TestRestartTerminalRebuildsSourceBuilds(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	checkout := writeFakeCheckout(t)
	t.Setenv("BROOD_CLIENT_DIR", checkout)
	forceRestartRebuild(t, true)

	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		if clientDir != checkout {
			t.Fatalf("clientDir = %q, want %q", clientDir, checkout)
		}
		return os.WriteFile(target, []byte("#!/bin/sh\n"), 0o755)
	}
	t.Cleanup(func() {
		buildTerminal = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	got, cmd := m.restartTerminal()
	if got.status != "Rebuilding terminal…" || cmd == nil {
		t.Fatalf("restart = status=%q cmd=%v", got.status, cmd != nil)
	}
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err != nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}
	updated, quit := got.Update(msg)
	got = updated.(model)
	if got.status != "Restarting terminal…" || quit == nil {
		t.Fatalf("finish = status=%q quit=%v", got.status, quit != nil)
	}
	if _, ok := quit().(tea.QuitMsg); !ok {
		t.Fatal("successful rebuild did not quit into exec")
	}
	if takeTerminalRestartTarget() != msg.target {
		t.Fatal("fresh binary not staged for exec")
	}
}

// A failed rebuild must keep the session alive and surface the compile error;
// the stale running binary must never be silently re-exec'd in its place.
func TestRestartTerminalRebuildFailureKeepsSession(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	t.Setenv("BROOD_CLIENT_DIR", writeFakeCheckout(t))
	forceRestartRebuild(t, true)

	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		return fmt.Errorf("go build: syntax error")
	}
	t.Cleanup(func() { buildTerminal = previous })

	m := testModel()
	got, cmd := m.restartTerminal()
	if cmd == nil {
		t.Fatal("no rebuild command returned")
	}
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err == nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}
	got, quit := got.handleTerminalRebuilt(msg)
	if quit != nil {
		t.Fatal("failed rebuild still quit the program")
	}
	if got.status != "Rebuild failed: go build: syntax error" {
		t.Fatalf("status = %q", got.status)
	}
	if takeTerminalRestartTarget() != "" {
		t.Fatal("restart target staged despite build failure")
	}
}

// A dev binary running outside any checkout cannot rebuild; it falls back to
// the packaged exec-target path so restart still works.
func TestRestartTerminalRebuildFallsBackWithoutCheckout(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	t.Setenv("BROOD_CLIENT_DIR", "")
	forceRestartRebuild(t, true)
	self := writeExecutable(t, state, "brood-self")

	previous := currentExecutable
	currentExecutable = func() (string, error) { return self, nil }
	t.Cleanup(func() {
		currentExecutable = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	got, cmd := m.restartTerminal()
	if cmd == nil || got.status != "Restarting terminal…" {
		t.Fatalf("fallback restart = status=%q cmd=%v", got.status, cmd != nil)
	}
	if takeTerminalRestartTarget() != self {
		t.Fatal("fallback target not staged")
	}
}

func TestFindClientDirResolvesViaDefaultServerDirFromSiblingCwd(t *testing.T) {
	root := t.TempDir()
	repo := filepath.Join(root, "repo")
	repoClient := filepath.Join(repo, "client")
	repoServer := filepath.Join(repo, "server")
	if err := os.MkdirAll(filepath.Join(repoClient, "cmd", "brood"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(repoClient, "cmd", "brood", "main.go"), []byte("package main\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(repoServer, 0o755); err != nil {
		t.Fatal(err)
	}

	siblingCwd := filepath.Join(root, "other-repo")
	if err := os.MkdirAll(siblingCwd, 0o755); err != nil {
		t.Fatal(err)
	}
	origWd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(siblingCwd); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(origWd) })

	t.Setenv("BROOD_CLIENT_DIR", "")
	origDefault := defaultServerDir
	defaultServerDir = repoServer
	t.Cleanup(func() { defaultServerDir = origDefault })

	got, err := findClientDir()
	if err != nil {
		t.Fatalf("findClientDir() error = %v", err)
	}
	if got != repoClient {
		t.Fatalf("findClientDir() = %q, want %q", got, repoClient)
	}
}

func TestBuildTerminalArgsStampsDefaultServerDirAndVersion(t *testing.T) {
	root := t.TempDir()
	clientDir := filepath.Join(root, "client")
	serverDir := filepath.Join(root, "server")
	if err := os.MkdirAll(clientDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(serverDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(serverDir, "mix.exs"), []byte("defmodule Mixfile do end\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	origVersion := version
	version = "v0.5.1-dev"
	t.Cleanup(func() { version = origVersion })

	args := buildTerminalArgs(clientDir, "/tmp/terminal-dev")
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "-X main.defaultServerDir="+serverDir) {
		t.Fatalf("buildTerminalArgs missing defaultServerDir ldflag: %v", args)
	}
	if !strings.Contains(joined, "-X main.version=v0.5.1-dev") {
		t.Fatalf("buildTerminalArgs missing version ldflag: %v", args)
	}
	if args[len(args)-3] != "-o" || args[len(args)-2] != "/tmp/terminal-dev" || args[len(args)-1] != "./cmd/brood" {
		t.Fatalf("buildTerminalArgs tail = %v", args)
	}
}

func TestRestartTerminalStripsDeletedSuffixFromCurrentExecutable(t *testing.T) {
	forceRestartRebuild(t, false)
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	self := writeExecutable(t, state, "brood")

	previous := currentExecutable
	currentExecutable = func() (string, error) { return self + " (deleted)", nil }
	t.Cleanup(func() {
		currentExecutable = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	got, cmd := m.restartTerminal()
	if cmd == nil || got.status != "Restarting terminal…" {
		t.Fatalf("restart = status=%q cmd=%v", got.status, cmd != nil)
	}
	if takeTerminalRestartTarget() != self {
		t.Fatalf("restart target = %q, want %q", takeTerminalRestartTarget(), self)
	}
}

func runUpdateTestGit(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(),
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_AUTHOR_NAME=Test",
		"GIT_AUTHOR_EMAIL=test@example.com",
		"GIT_COMMITTER_NAME=Test",
		"GIT_COMMITTER_EMAIL=test@example.com",
	)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
}

func TestBuildTerminalArgsPrefersGitDescribeOverStaleRunningVersion(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git not available")
	}
	root := t.TempDir()
	repo := filepath.Join(root, "repo")
	clientDir := filepath.Join(repo, "client")
	serverDir := filepath.Join(repo, "server")
	if err := os.MkdirAll(clientDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(serverDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(serverDir, "mix.exs"), []byte("version: \"0.8.0\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	runUpdateTestGit(t, repo, "init")
	runUpdateTestGit(t, repo, "add", ".")
	runUpdateTestGit(t, repo, "commit", "-m", "initial")
	runUpdateTestGit(t, repo, "tag", "v0.9.1")

	origVersion := version
	version = "v0.6.14-dev"
	t.Cleanup(func() { version = origVersion })

	args := buildTerminalArgs(clientDir, "/tmp/terminal-dev")
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "-X main.version=v0.9.1-dev") {
		t.Fatalf("buildTerminalArgs did not pick git tag over stale version: %v", args)
	}
	if strings.Contains(joined, "v0.6.14-dev") {
		t.Fatalf("buildTerminalArgs kept stale running version: %v", args)
	}

	// Also verify worktrees (where .git is a file rather than a directory).
	wt := filepath.Join(root, "wt")
	runUpdateTestGit(t, repo, "worktree", "add", "-b", "wt-branch", wt)
	wtArgs := buildTerminalArgs(filepath.Join(wt, "client"), "/tmp/terminal-dev")
	if !strings.Contains(strings.Join(wtArgs, " "), "-X main.version=v0.9.1-dev") {
		t.Fatalf("worktree buildTerminalArgs did not pick git tag: %v", wtArgs)
	}
}

func TestBuildTerminalArgsFallsBackToMixExsVersionOverStaleRunningVersion(t *testing.T) {
	root := t.TempDir()
	clientDir := filepath.Join(root, "client")
	serverDir := filepath.Join(root, "server")
	if err := os.MkdirAll(clientDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(serverDir, 0o755); err != nil {
		t.Fatal(err)
	}
	mixExs := "defmodule Brood.Server.MixProject do\n  def project do\n    [\n      version: \"0.8.3\",\n    ]\n  end\nend\n"
	if err := os.WriteFile(filepath.Join(serverDir, "mix.exs"), []byte(mixExs), 0o644); err != nil {
		t.Fatal(err)
	}

	origVersion := version
	version = "v0.6.14-dev"
	t.Cleanup(func() { version = origVersion })

	args := buildTerminalArgs(clientDir, "/tmp/terminal-dev")
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "-X main.version=v0.8.3-dev") {
		t.Fatalf("buildTerminalArgs did not fall back to mix.exs version: %v", args)
	}
}

func TestRestartTerminalSyncsInstalledDevBinaries(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	checkout := writeFakeCheckout(t)
	t.Setenv("BROOD_CLIENT_DIR", checkout)
	forceRestartRebuild(t, true)

	// Simulate an existing `make install-dev` client/brood and symlink pointing to it.
	installed := filepath.Join(checkout, "brood")
	if err := os.WriteFile(installed, []byte("#!/bin/sh\necho old\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	binLink := filepath.Join(t.TempDir(), "brood")
	if err := os.Symlink(installed, binLink); err != nil {
		t.Fatal(err)
	}

	freshPayload := "#!/bin/sh\necho fresh\n"
	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		return os.WriteFile(target, []byte(freshPayload), 0o755)
	}
	t.Cleanup(func() {
		buildTerminal = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	_, cmd := m.restartTerminal()
	if cmd == nil {
		t.Fatal("no rebuild command returned")
	}
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err != nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}

	checkPaths := []string{
		msg.target,
		installed,
		binLink,
	}
	if !packagedBuild {
		checkPaths = append(checkPaths, filepath.Join(state, "bin", "brood-dev"))
	}
	for _, checkPath := range checkPaths {
		data, err := os.ReadFile(checkPath)
		if err != nil {
			t.Fatalf("read %s: %v", checkPath, err)
		}
		if string(data) != freshPayload {
			t.Fatalf("%s content = %q, want %q", checkPath, string(data), freshPayload)
		}
	}

	// Ensure temp staging dirs/files were cleaned up.
	for _, dir := range []string{state, checkout} {
		entries, err := os.ReadDir(dir)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), ".terminal-dev-") || strings.HasPrefix(entry.Name(), ".brood-") {
				t.Fatalf("leftover staging entry in %s: %s", dir, entry.Name())
			}
		}
	}
}

func TestRestartTerminalDoesNotCreateMissingClientBrood(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	checkout := writeFakeCheckout(t)
	t.Setenv("BROOD_CLIENT_DIR", checkout)
	forceRestartRebuild(t, true)

	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		return os.WriteFile(target, []byte("#!/bin/sh\necho fresh\n"), 0o755)
	}
	t.Cleanup(func() {
		buildTerminal = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	_, cmd := m.restartTerminal()
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err != nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}

	if _, err := os.Lstat(filepath.Join(checkout, "brood")); !os.IsNotExist(err) {
		t.Fatalf("unexpected client/brood created (err=%v)", err)
	}
}

func TestBuildTerminalArgsHandlesTrailingSlashDotAndInheritedGitEnv(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git not available")
	}
	root := t.TempDir()
	repo := filepath.Join(root, "repo")
	clientDir := filepath.Join(repo, "client")
	serverDir := filepath.Join(repo, "server")
	if err := os.MkdirAll(filepath.Join(clientDir, "cmd", "brood"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(clientDir, "cmd", "brood", "main.go"), []byte("package main\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(serverDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(serverDir, "mix.exs"), []byte("version: \"0.8.0\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	runUpdateTestGit(t, repo, "init")
	runUpdateTestGit(t, repo, "add", ".")
	runUpdateTestGit(t, repo, "commit", "-m", "initial")
	runUpdateTestGit(t, repo, "tag", "v0.9.5")

	origVersion := version
	version = "v0.6.14-dev"
	t.Cleanup(func() { version = origVersion })

	// Inherited GIT_DIR / GIT_WORK_TREE must not poison checkout version lookup.
	t.Setenv("GIT_DIR", filepath.Join(root, "bogus.git"))
	t.Setenv("GIT_WORK_TREE", filepath.Join(root, "bogus-wt"))

	// Trailing slash in clientDir / BROOD_CLIENT_DIR.
	t.Setenv("BROOD_CLIENT_DIR", clientDir+string(filepath.Separator))
	found, err := findClientDir()
	if err != nil {
		t.Fatalf("findClientDir() error = %v", err)
	}
	if found != clientDir {
		t.Fatalf("findClientDir() = %q, want %q", found, clientDir)
	}
	slashArgs := buildTerminalArgs(clientDir+string(filepath.Separator), "/tmp/terminal-dev")
	if !strings.Contains(strings.Join(slashArgs, " "), "-X main.version=v0.9.5-dev") {
		t.Fatalf("trailing-slash buildTerminalArgs = %v", slashArgs)
	}

	// Relative "." with cwd inside clientDir.
	origWd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(clientDir); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(origWd) })

	dotArgs := buildTerminalArgs(".", "/tmp/terminal-dev")
	if !strings.Contains(strings.Join(dotArgs, " "), "-X main.version=v0.9.5-dev") {
		t.Fatalf("dot buildTerminalArgs = %v", dotArgs)
	}
}

func TestRestartTerminalSurfacesSyncWarningWhenClientDirNotWritable(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root ignores directory write permissions")
	}
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	checkout := writeFakeCheckout(t)
	t.Setenv("BROOD_CLIENT_DIR", checkout)
	forceRestartRebuild(t, true)

	installed := filepath.Join(checkout, "brood")
	if err := os.WriteFile(installed, []byte("#!/bin/sh\necho old\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(checkout, 0o555); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(checkout, 0o755) })

	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		return os.WriteFile(target, []byte("#!/bin/sh\necho fresh\n"), 0o755)
	}
	t.Cleanup(func() {
		buildTerminal = previous
		takeTerminalRestartTarget()
		takeTerminalRestartWarning()
	})

	m := testModel()
	got, cmd := m.restartTerminal()
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err != nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}
	if msg.warning == "" || !strings.Contains(msg.warning, installed) {
		t.Fatalf("expected sync warning naming %s, got %q", installed, msg.warning)
	}
	got, quit := got.handleTerminalRebuilt(msg)
	if quit == nil {
		t.Fatal("expected restart to proceed despite sync warning")
	}
	if !strings.Contains(got.status, "could not refresh") {
		t.Fatalf("status = %q, want refresh warning", got.status)
	}
	if takeTerminalRestartWarning() != msg.warning {
		t.Fatal("restart warning not staged for main stderr output")
	}
}

func TestRestartTerminalPrunesStaleStagingDirsOnly(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	checkout := writeFakeCheckout(t)
	t.Setenv("BROOD_CLIENT_DIR", checkout)
	forceRestartRebuild(t, true)

	staleDir := filepath.Join(state, ".terminal-dev-stale")
	freshDir := filepath.Join(state, ".terminal-dev-fresh")
	for _, dir := range []string{staleDir, freshDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	oldTime := time.Now().Add(-10 * time.Minute)
	if err := os.Chtimes(staleDir, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}

	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		return os.WriteFile(target, []byte("#!/bin/sh\necho fresh\n"), 0o755)
	}
	t.Cleanup(func() {
		buildTerminal = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	_, cmd := m.restartTerminal()
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err != nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}
	if _, err := os.Stat(staleDir); !os.IsNotExist(err) {
		t.Fatalf("stale staging dir was not pruned (err=%v)", err)
	}
	if _, err := os.Stat(freshDir); err != nil {
		t.Fatalf("fresh staging dir should not be pruned: %v", err)
	}
}

func TestRestartTerminalWorktreeDoesNotOverwriteSharedDevHelper(t *testing.T) {
	if packagedBuild {
		t.Skip("durableClientExecutable is a no-op in packaged builds")
	}
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	worktreeClient := writeFakeCheckout(t)
	t.Setenv("BROOD_CLIENT_DIR", worktreeClient)
	forceRestartRebuild(t, true)

	primaryServer := filepath.Join(t.TempDir(), "primary", "server")
	origDefault := defaultServerDir
	defaultServerDir = primaryServer
	t.Cleanup(func() { defaultServerDir = origDefault })

	helperDir := filepath.Join(state, "bin")
	if err := os.MkdirAll(helperDir, 0o700); err != nil {
		t.Fatal(err)
	}
	helperPath := filepath.Join(helperDir, "brood-dev")
	origHelper := "#!/bin/sh\necho primary-helper\n"
	if err := os.WriteFile(helperPath, []byte(origHelper), 0o700); err != nil {
		t.Fatal(err)
	}

	previous := buildTerminal
	buildTerminal = func(clientDir, target string) error {
		return os.WriteFile(target, []byte("#!/bin/sh\necho worktree-build\n"), 0o755)
	}
	t.Cleanup(func() {
		buildTerminal = previous
		takeTerminalRestartTarget()
	})

	m := testModel()
	_, cmd := m.restartTerminal()
	msg, ok := cmd().(terminalRebuiltMsg)
	if !ok || msg.err != nil {
		t.Fatalf("rebuild msg = %#v", msg)
	}

	gotHelper, err := os.ReadFile(helperPath)
	if err != nil {
		t.Fatal(err)
	}
	if string(gotHelper) != origHelper {
		t.Fatalf("worktree rebuild overwrote shared brood-dev helper: got %q, want %q", string(gotHelper), origHelper)
	}
}
