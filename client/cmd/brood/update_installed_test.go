package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// withExecutable pins what os.Executable reports for this process.
func withExecutable(t *testing.T, path string) {
	t.Helper()
	previous := currentExecutable
	currentExecutable = func() (string, error) { return path, nil }
	t.Cleanup(func() { currentExecutable = previous })
}

func installedRecord(version string, paths ...string) *terminalInstalled {
	return &terminalInstalled{TerminalVersion: version, TerminalPaths: paths}
}

// The restart is offered exactly when it would change the running bytes: the
// daemon installed another version AND one of the binaries it replaced is the
// file this process runs from. The named path comes back as the exec target.
func TestRestartOfferedWhenTheDaemonReplacedThisBinary(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	elsewhere := writeExecutable(t, t.TempDir(), "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	b := &backend{terminalInstalled: installedRecord("v2.0.0", elsewhere, self)}
	offered, target := b.restartOffer()
	if !offered || target != self {
		t.Fatalf("offer = (%v, %q), want (true, %q)", offered, target, self)
	}
}

// Identity is device+inode, not spelling: a PATH symlink and the real binary
// are one file, while a different install sharing the basename is not.
func TestRestartOfferMatchesFilesNotPathStrings(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	real := writeExecutable(t, dir, "brood")
	link := filepath.Join(t.TempDir(), "brood")
	if err := os.Symlink(real, link); err != nil {
		t.Fatal(err)
	}
	decoy := writeExecutable(t, t.TempDir(), "brood")
	withExecutable(t, link)
	withRunningVersion(t, "v1.0.0")

	b := &backend{terminalInstalled: installedRecord("v2.0.0", real)}
	if offered, target := b.restartOffer(); !offered || target != real {
		t.Fatalf("symlinked self: offer = (%v, %q), want (true, %q)", offered, target, real)
	}

	// Same basename, different file: restarting would re-exec the same old
	// bytes and the notice would never clear.
	b.terminalInstalled = installedRecord("v2.0.0", decoy)
	if offered, target := b.restartOffer(); offered {
		t.Fatalf("offered a restart into an unrelated binary (%q)", target)
	}
}

// The version this process already runs is not worth restarting into, even
// when its own path is in the record — that is the loop the record prevents.
func TestRestartNotOfferedWhenInstalledVersionIsAlreadyRunning(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v2.0.0")

	b := &backend{terminalInstalled: installedRecord(" 2.0.0 ", self)}
	if offered, _ := b.restartOffer(); offered {
		t.Fatal("offered a restart into the version already running")
	}
}

// A daemon that reports an install is authoritative, including when it says
// the replacement missed this process; the marker only answers for a daemon
// that reports nothing.
func TestPendingMarkerOnlyAnswersWhenTheDaemonReportsNothing(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	elsewhere := writeExecutable(t, t.TempDir(), "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")
	writePendingUpdate(t, dir, self)

	reporting := &backend{terminalInstalled: installedRecord("v2.0.0", elsewhere)}
	if offered, _ := reporting.restartOffer(); offered {
		t.Fatal("marker overrode a daemon report that this binary was untouched")
	}

	silent := &backend{}
	if offered, target := silent.restartOffer(); !offered || target != "" {
		t.Fatalf("fallback offer = (%v, %q), want (true, \"\")", offered, target)
	}
}

// Remote gateway backends roll their own images; no local binary changes, so
// the restart is never offered however the daemon answers.
func TestRemoteBackendIsNeverOfferedARestart(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")
	writePendingUpdate(t, dir, self)

	b := &backend{remote: true, terminalInstalled: installedRecord("v2.0.0", self)}
	if offered, _ := b.restartOffer(); offered {
		t.Fatal("offered a restart to a remote gateway session")
	}
}

// An open session must learn about an install without reconnecting: the
// broadcast event arms the notice in place.
func TestTerminalInstalledEventArmsTheNoticeInPlace(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	m := testModel()
	m.width = 100
	if m.updateReady {
		t.Fatal("model started with the restart already offered")
	}
	m.applyEvent(protocolMessage{Type: "event", Event: "terminal_installed", TerminalInstalled: installedRecord("v2.0.0", self)})
	if !m.updateReady || m.updateRestartPath != self {
		t.Fatalf("event left ready=%v path=%q", m.updateReady, m.updateRestartPath)
	}
	if d := m.footerData(time.Now()); d.system != updateReadyNotice || d.systemKind != noticeUpdate {
		t.Fatalf("footer slot = %q (kind %d)", d.system, d.systemKind)
	}

	// The record also reaches a session that reconnects instead.
	fresh := &backend{messages: make(chan protocolMessage), terminalInstalled: installedRecord("v2.0.0", self)}
	reconnected, _ := testModel().handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: fresh})
	if !reconnected.updateReady || reconnected.updateRestartPath != self {
		t.Fatalf("reconnect left ready=%v path=%q", reconnected.updateReady, reconnected.updateRestartPath)
	}
}

// A remote session must ignore the event outright.
func TestTerminalInstalledEventIgnoredOnRemoteSessions(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	m := testModel()
	m.backend.remote = true
	m.applyEvent(protocolMessage{Type: "event", Event: "terminal_installed", TerminalInstalled: installedRecord("v2.0.0", self)})
	if m.updateReady {
		t.Fatal("remote session armed the restart notice")
	}
}

// When the daemon named the path it replaced, Ctrl+U execs into that name
// rather than a stale marker path or os.Executable.
func TestRestartExecsIntoTheDaemonNamedPath(t *testing.T) {
	forceRestartRebuild(t, false)
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	stale := writeExecutable(t, t.TempDir(), "brood")
	withExecutable(t, self)
	pendingPath := writePendingUpdate(t, dir, stale)
	t.Cleanup(func() { takeTerminalRestartTarget() })

	m := testModel()
	m.updateReady = true
	m.updateRestartPath = self
	got, cmd := m.restartTerminal()
	if cmd == nil {
		t.Fatalf("restart did not quit into exec (status %q)", got.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("exec target = %q, want %q", target, self)
	}
	if got.updateReady || got.updateRestartPath != "" {
		t.Fatal("restart left the offer armed")
	}
	if _, err := os.Stat(pendingPath); !os.IsNotExist(err) {
		t.Fatalf("pending marker survived a committed restart (err=%v)", err)
	}
}

// legacyReady is an older client's view of the ready handshake: it knows
// nothing of the installed record. Decoding a new daemon's payload through it
// must still yield everything it did before — the fields are additive.
type legacyReady struct {
	Type            string `json:"type"`
	Event           string `json:"event"`
	ServerVersion   string `json:"server_version"`
	UpdateAvailable string `json:"update_available"`
	ProtocolVersion int    `json:"protocol_version"`
}

func TestInstalledRecordFieldsAreAdditiveForOlderClients(t *testing.T) {
	payload, err := json.Marshal(protocolMessage{
		Type:              "event",
		Event:             "ready",
		ServerVersion:     "v3.0.0",
		UpdateAvailable:   "v3.1.0",
		ProtocolVersion:   protocolVersion,
		TerminalInstalled: installedRecord("v3.0.0", "/usr/local/bin/brood"),
	})
	if err != nil {
		t.Fatal(err)
	}

	var legacy legacyReady
	if err := json.Unmarshal(payload, &legacy); err != nil {
		t.Fatalf("older client could not decode the payload: %v", err)
	}
	if legacy.Event != "ready" || legacy.ServerVersion != "v3.0.0" || legacy.UpdateAvailable != "v3.1.0" || legacy.ProtocolVersion != protocolVersion {
		t.Fatalf("older client lost handshake fields: %+v", legacy)
	}

	// And a payload from a daemon too old to report anything leaves the
	// record nil, which is what routes the decision back to the marker.
	var current protocolMessage
	if err := json.Unmarshal([]byte("{\"type\":\"event\",\"event\":\"ready\",\"server_version\":\"v2.0.0\"}"), &current); err != nil {
		t.Fatal(err)
	}
	if current.TerminalInstalled != nil || current.ServerVersion != "v2.0.0" {
		t.Fatalf("old daemon payload decoded as %+v", current.TerminalInstalled)
	}
}
