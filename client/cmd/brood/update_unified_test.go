package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func resetRestartGlobals(t *testing.T) {
	t.Helper()
	takeTerminalRestartTarget()
	takeTerminalRestartAgent()
	takeTerminalRestartWarning()
	t.Cleanup(func() {
		takeTerminalRestartTarget()
		takeTerminalRestartAgent()
		takeTerminalRestartWarning()
	})
}

func isQuitCmd(cmd tea.Cmd) bool {
	if cmd == nil {
		return false
	}
	_, ok := cmd().(tea.QuitMsg)
	return ok
}

func TestTerminalRestartArgsPreservesFlagsAndFocusedAgent(t *testing.T) {
	cases := []struct {
		name      string
		origArgs  []string
		agentID   string
		want      []string
		wantInl   bool
		wantLocal bool
		wantAgent string
	}{
		{
			name:      "appends focused agent when none existed",
			origArgs:  []string{"--inline"},
			agentID:   "agent-alpha",
			want:      []string{"/bin/brood", "--inline", "--agent", "agent-alpha"},
			wantInl:   true,
			wantAgent: "agent-alpha",
		},
		{
			name:      "replaces space-separated --agent and preserves other flags",
			origArgs:  []string{"--local", "--agent", "old-agent", "--inline"},
			agentID:   "agent-beta",
			want:      []string{"/bin/brood", "--local", "--inline", "--agent", "agent-beta"},
			wantInl:   true,
			wantLocal: true,
			wantAgent: "agent-beta",
		},
		{
			name:      "replaces equals-style --agent= flag",
			origArgs:  []string{"--agent=old-agent", "--inline"},
			agentID:   "agent-gamma",
			want:      []string{"/bin/brood", "--inline", "--agent", "agent-gamma"},
			wantInl:   true,
			wantAgent: "agent-gamma",
		},
		{
			name:      "empty focused agent strips stale --agent without appending",
			origArgs:  []string{"--inline", "--agent", "stale-agent"},
			agentID:   "",
			want:      []string{"/bin/brood", "--inline"},
			wantInl:   true,
			wantAgent: "",
		},
		{
			name:      "handles dangling --agent safely",
			origArgs:  []string{"--inline", "--agent"},
			agentID:   "agent-delta",
			want:      []string{"/bin/brood", "--inline", "--agent", "agent-delta"},
			wantInl:   true,
			wantAgent: "agent-delta",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := terminalRestartArgs("/bin/brood", tc.origArgs, tc.agentID)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("terminalRestartArgs = %#v, want %#v", got, tc.want)
			}
			parsed, err := parseArgs(got[1:])
			if err != nil {
				t.Fatalf("parseArgs(%#v) failed: %v", got[1:], err)
			}
			if parsed.kind != commandTerminal || parsed.inline != tc.wantInl || parsed.local != tc.wantLocal || parsed.agentID != tc.wantAgent {
				t.Fatalf("parseArgs = %+v, want inline=%t local=%t agent=%q", parsed, tc.wantInl, tc.wantLocal, tc.wantAgent)
			}
		})
	}
}

func TestPackagedUpdateAutoRestartsInitiatorAndPeerKeepingDistinctAgents(t *testing.T) {
	forceRestartRebuild(t, false)
	resetRestartGlobals(t)
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()

	initiator := newModel(&backend{messages: make(chan protocolMessage), stdin: writer})
	initiator.loading = false
	initiator.activeAgentID = "agent-alpha"
	initiator.composer.SetValue("/update")
	updated, cmd := initiator.Update(tea.KeyMsg{Type: tea.KeyEnter})
	initiator = updated.(model)
	if cmd == nil || !initiator.updating {
		t.Fatalf("/update did not start packaged update: updating=%t cmd=%v status=%q", initiator.updating, cmd != nil, initiator.status)
	}
	if msg := cmd(); msg != nil {
		t.Fatalf("/update send failed: %#v", msg)
	}
	writer.Close()

	var request map[string]any
	if err := json.NewDecoder(reader).Decode(&request); err != nil {
		t.Fatal(err)
	}
	if request["type"] != "update" || request["channel"] != "latest" || request["restart_terminals"] != true {
		t.Fatalf("packaged /update payload = %#v, want restart_terminals=true", request)
	}

	record := &terminalInstalled{
		TerminalVersion: "v2.0.0",
		TerminalPaths:   []string{self},
		AutoRestart:     true,
	}
	installedEvent := protocolEnvelopeMsg{protocolMessage{
		Type:              "event",
		Event:             "terminal_installed",
		TerminalInstalled: record,
	}}

	// Live terminal_installed(auto_restart=true) arrives before daemon drain/restart:
	// neither initiator nor peer may auto-restart yet; both record updateReady and keep pumping.
	initAfter, initCmd := initiator.handleProtocolEnvelope(installedEvent)
	if !initAfter.updateReady || initAfter.updateRestartPath != self {
		t.Fatalf("initiator updateReady=%t path=%q, want true and %q", initAfter.updateReady, initAfter.updateRestartPath, self)
	}
	if target := takeTerminalRestartTarget(); target != "" {
		t.Fatalf("initiator restarted prematurely on live terminal_installed: target=%q", target)
	}
	if initCmd == nil {
		t.Fatal("initiator did not re-arm waitForProtocol on live terminal_installed")
	}

	peer := newModel(&backend{messages: make(chan protocolMessage)})
	peer.loading = false
	peer.activeAgentID = "agent-beta"
	peerAfter, peerCmd := peer.handleProtocolEnvelope(installedEvent)
	if !peerAfter.updateReady || peerAfter.updateRestartPath != self {
		t.Fatalf("peer updateReady=%t path=%q, want true and %q", peerAfter.updateReady, peerAfter.updateRestartPath, self)
	}
	if target := takeTerminalRestartTarget(); target != "" {
		t.Fatalf("peer restarted prematurely on live terminal_installed: target=%q", target)
	}
	if peerCmd == nil {
		t.Fatal("peer did not re-arm waitForProtocol on live terminal_installed")
	}

	// Once the new daemon comes up and reconnects with ready(terminal_installed.auto_restart=true),
	// both initiator and peer auto-restart keeping their distinct focused agents.
	initReconn, initReconnCmd := initAfter.handleDaemonLifecycle(daemonLifecycleMsg{
		action:  "reconnect",
		backend: &backend{messages: make(chan protocolMessage), terminalInstalled: record},
	})
	if !isQuitCmd(initReconnCmd) {
		t.Fatalf("initiator did not auto-restart on reconnect ready: status=%q", initReconn.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("initiator target = %q, want %q", target, self)
	}
	if agent := takeTerminalRestartAgent(); agent != "agent-alpha" {
		t.Fatalf("initiator agent = %q, want agent-alpha", agent)
	}

	peerReconn, peerReconnCmd := peerAfter.handleDaemonLifecycle(daemonLifecycleMsg{
		action:  "reconnect",
		backend: &backend{messages: make(chan protocolMessage), terminalInstalled: record},
	})
	if !isQuitCmd(peerReconnCmd) {
		t.Fatalf("peer did not auto-restart on reconnect ready: status=%q", peerReconn.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("peer target = %q, want %q", target, self)
	}
	if agent := takeTerminalRestartAgent(); agent != "agent-beta" {
		t.Fatalf("peer agent = %q, want agent-beta", agent)
	}
}

func TestPackagedDaemonUpdateSetsUpdateReadyWithoutAutoRestart(t *testing.T) {
	forceRestartRebuild(t, false)
	resetRestartGlobals(t)
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()

	m := newModel(&backend{messages: make(chan protocolMessage), stdin: writer})
	m.loading = false
	m.activeAgentID = "agent-daemon-only"
	m.composer.SetValue("/daemon update")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(model)
	if cmd == nil || !m.updating {
		t.Fatalf("/daemon update did not start packaged update: updating=%t cmd=%v status=%q", m.updating, cmd != nil, m.status)
	}
	if msg := cmd(); msg != nil {
		t.Fatalf("/daemon update send failed: %#v", msg)
	}
	writer.Close()

	var request map[string]any
	if err := json.NewDecoder(reader).Decode(&request); err != nil {
		t.Fatal(err)
	}
	if request["type"] != "update" || request["channel"] != "latest" || request["restart_terminals"] != false {
		t.Fatalf("packaged /daemon update payload = %#v, want restart_terminals=false", request)
	}

	// terminal_installed with auto_restart=false sets updateReady without restarting.
	installedEvent := protocolEnvelopeMsg{protocolMessage{
		Type:  "event",
		Event: "terminal_installed",
		TerminalInstalled: &terminalInstalled{
			TerminalVersion: "v2.0.0",
			TerminalPaths:   []string{self},
			AutoRestart:     false,
		},
	}}
	after, afterCmd := m.handleProtocolEnvelope(installedEvent)
	if !after.updateReady || after.updateRestartPath != self {
		t.Fatalf("updateReady=%t path=%q, want true and %q", after.updateReady, after.updateRestartPath, self)
	}
	if target := takeTerminalRestartTarget(); target != "" {
		t.Fatalf("auto_restart=false unexpectedly staged restart target %q", target)
	}
	if afterCmd == nil {
		t.Fatal("expected waitForProtocol cmd after non-auto-restart terminal_installed")
	}

	// Manual /restart-terminal still preserves focused agent.
	restarted, restartCmd := after.restartTerminal()
	if !isQuitCmd(restartCmd) {
		t.Fatalf("manual restartTerminal did not quit: status=%q", restarted.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("manual restart target = %q, want %q", target, self)
	}
	if agent := takeTerminalRestartAgent(); agent != "agent-daemon-only" {
		t.Fatalf("manual restart agent = %q, want agent-daemon-only", agent)
	}
}

func TestReconnectWithAutoRestartExecsWhenVersionDiffersAndDoesNotLoopWhenCurrent(t *testing.T) {
	forceRestartRebuild(t, false)
	resetRestartGlobals(t)
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)

	record := &terminalInstalled{
		TerminalVersion: "v2.0.0",
		TerminalPaths:   []string{self},
		AutoRestart:     true,
	}

	// Older running terminal reconnects -> auto-restarts keeping focused agent.
	withRunningVersion(t, "v1.0.0")
	oldTerm := testModel()
	oldTerm.activeAgentID = "agent-reconnect"
	freshOld := &backend{messages: make(chan protocolMessage), terminalInstalled: record}
	afterOld, cmdOld := oldTerm.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: freshOld})
	if !isQuitCmd(cmdOld) {
		t.Fatalf("older terminal did not auto-restart on reconnect: status=%q", afterOld.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("reconnect target = %q, want %q", target, self)
	}
	if agent := takeTerminalRestartAgent(); agent != "agent-reconnect" {
		t.Fatalf("reconnect agent = %q, want agent-reconnect", agent)
	}

	// Once running v2.0.0, reconnecting with the exact same record must NOT loop.
	withRunningVersion(t, "v2.0.0")
	newTerm := testModel()
	newTerm.activeAgentID = "agent-reconnect"
	freshNew := &backend{messages: make(chan protocolMessage), terminalInstalled: record}
	afterNew, _ := newTerm.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: freshNew})
	if afterNew.updateReady {
		t.Fatal("current version armed updateReady on reconnect")
	}
	if target := takeTerminalRestartTarget(); target != "" {
		t.Fatalf("current version looped into restart target %q", target)
	}

	// auto_restart=false on reconnect arms notice without forcing restart.
	withRunningVersion(t, "v1.0.0")
	manualRecord := &terminalInstalled{
		TerminalVersion: "v2.0.0",
		TerminalPaths:   []string{self},
		AutoRestart:     false,
	}
	manualTerm := testModel()
	freshManual := &backend{messages: make(chan protocolMessage), terminalInstalled: manualRecord}
	afterManual, _ := manualTerm.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: freshManual})
	if !afterManual.updateReady || afterManual.updateRestartPath != self {
		t.Fatalf("manual reconnect updateReady=%t path=%q", afterManual.updateReady, afterManual.updateRestartPath)
	}
	if target := takeTerminalRestartTarget(); target != "" {
		t.Fatalf("manual reconnect unexpectedly auto-restarted into %q", target)
	}
}

func TestRemoteBackendIgnoresAutoRestartTerminalRestartAndUpdateCommands(t *testing.T) {
	resetRestartGlobals(t)
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	built := writeExecutable(t, dir, "terminal-dev")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	// Remote /update and /daemon update are both rejected cleanly.
	for _, command := range []string{"/update", "/daemon update"} {
		m := testModel()
		m.loading = false
		m.backend.remote = true
		m.composer.SetValue(command)
		updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
		got := updated.(model)
		if cmd != nil || !strings.Contains(got.status, "Remote gateway updates are managed by its host") {
			t.Fatalf("%s on remote = status=%q cmd=%v", command, got.status, cmd != nil)
		}
	}

	// Remote ignores terminal_installed(auto_restart=true) both live and on reconnect.
	remote := testModel()
	remote.backend.remote = true
	record := &terminalInstalled{TerminalVersion: "v2.0.0", TerminalPaths: []string{self}, AutoRestart: true}
	afterLive, _ := remote.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:              "event",
		Event:             "terminal_installed",
		TerminalInstalled: record,
	}})
	if afterLive.updateReady || takeTerminalRestartTarget() != "" {
		t.Fatal("remote session acted on live terminal_installed(auto_restart=true)")
	}

	reconnected, _ := remote.handleDaemonLifecycle(daemonLifecycleMsg{
		action:  "reconnect",
		backend: &backend{messages: make(chan protocolMessage), remote: true, terminalInstalled: record},
	})
	if reconnected.updateReady || takeTerminalRestartTarget() != "" {
		t.Fatal("remote session acted on reconnect terminal_installed(auto_restart=true)")
	}

	// Remote ignores dev terminal_restart even when target is inside stateDir().
	forceRestartRebuild(t, true)
	afterRestart, _ := remote.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:   "event",
		Event:  "terminal_restart",
		Target: built,
	}})
	if afterRestart.autoRestartTerminal || takeTerminalRestartTarget() != "" {
		t.Fatal("remote session acted on terminal_restart")
	}
}

func TestDevUpdateRebuildsOnceBroadcastsPeerRestartAndRestartsDaemon(t *testing.T) {
	forceRestartRebuild(t, true)
	resetRestartGlobals(t)
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)

	// Fake client checkout containing cmd/brood/main.go.
	checkout := t.TempDir()
	clientDir := filepath.Join(checkout, "client")
	if err := os.MkdirAll(filepath.Join(clientDir, "cmd", "brood"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(clientDir, "cmd", "brood", "main.go"), []byte("package main\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("BROOD_CLIENT_DIR", clientDir)

	builds := 0
	prevBuild := buildTerminal
	buildTerminal = func(dir, target string) error {
		builds++
		return os.WriteFile(target, []byte("#!/bin/sh\n"), 0o755)
	}
	t.Cleanup(func() { buildTerminal = prevBuild })

	daemonRestarts := 0
	prevRestartDaemon := restartDaemonBackend
	restartDaemonBackend = func() (*backend, error) {
		daemonRestarts++
		return &backend{messages: make(chan protocolMessage)}, nil
	}
	t.Cleanup(func() { restartDaemonBackend = prevRestartDaemon })

	// 1. /daemon update in dev mode restarts daemon without rebuilding terminals.
	daemonOnly := testModel()
	daemonOnly.loading = false
	daemonOnly.composer.SetValue("/daemon update")
	updated, cmd := daemonOnly.Update(tea.KeyMsg{Type: tea.KeyEnter})
	daemonOnly = updated.(model)
	if cmd == nil || daemonOnly.status != "Restarting daemon…" || builds != 0 {
		t.Fatalf("dev /daemon update = status=%q cmd=%v builds=%d", daemonOnly.status, cmd != nil, builds)
	}

	// 2. /update in dev mode rebuilds once, broadcasts terminal_restart, restarts daemon, and re-execs.
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()

	initiator := newModel(&backend{
		messages: make(chan protocolMessage),
		stdin:    writer,
		pending:  map[string]requestContext{},
	})
	initiator.loading = false
	initiator.activeAgentID = "dev-agent-1"
	initiator.composer.SetValue("/update")
	updated, rebuildCmd := initiator.Update(tea.KeyMsg{Type: tea.KeyEnter})
	initiator = updated.(model)
	if rebuildCmd == nil || !initiator.updating || !initiator.devUpdating {
		t.Fatalf("dev /update did not start rebuild: updating=%t devUpdating=%t status=%q", initiator.updating, initiator.devUpdating, initiator.status)
	}

	rebuiltMsg, ok := rebuildCmd().(terminalRebuiltMsg)
	if !ok || rebuiltMsg.err != nil || !rebuiltMsg.devUpdate {
		t.Fatalf("rebuild msg = %#v (ok=%t)", rebuiltMsg, ok)
	}
	if builds != 1 {
		t.Fatalf("build count = %d, want 1", builds)
	}

	prevTimeout := devUpdateBroadcastTimeout
	devUpdateBroadcastTimeout = 10 * time.Millisecond
	t.Cleanup(func() { devUpdateBroadcastTimeout = prevTimeout })

	updated, broadcastCmd := initiator.Update(rebuiltMsg)
	initiator = updated.(model)
	if broadcastCmd == nil {
		t.Fatal("expected daemon.restart_terminals broadcast command after dev rebuild")
	}
	if batch, ok := broadcastCmd().(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub == nil {
				continue
			}
			// Run the synchronous broadcast request; skip firing the timeout msg in the happy path.
			if msg := sub(); msg != nil {
				if _, isTimeout := msg.(devUpdateBroadcastTimeoutMsg); !isTimeout {
					t.Fatalf("broadcast sub-cmd returned unexpected msg: %#v", msg)
				}
			}
		}
	}
	writer.Close()

	var rpc struct {
		ID     string         `json:"id"`
		Method string         `json:"method"`
		Params map[string]any `json:"params"`
	}
	if err := json.NewDecoder(reader).Decode(&rpc); err != nil {
		t.Fatal(err)
	}
	if rpc.Method != "daemon.restart_terminals" || rpc.Params["target"] != rebuiltMsg.target {
		t.Fatalf("rpc = %+v, want daemon.restart_terminals targeting %q", rpc, rebuiltMsg.target)
	}

	// Initiator ignores terminal_restart while its own dev /update is finishing.
	initiator, _ = initiator.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:   "event",
		Event:  "terminal_restart",
		Target: rebuiltMsg.target,
	}})
	if takeTerminalRestartTarget() != "" {
		t.Fatal("initiator quit early on terminal_restart before restarting daemon")
	}

	// Peer terminal receives terminal_restart and re-execs directly WITHOUT running go build.
	peer := newModel(&backend{messages: make(chan protocolMessage)})
	peer.loading = false
	peer.activeAgentID = "dev-agent-2"
	peerAfter, peerCmd := peer.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:   "event",
		Event:  "terminal_restart",
		Target: rebuiltMsg.target,
	}})
	if !isQuitCmd(peerCmd) {
		t.Fatalf("peer did not auto-restart on terminal_restart: status=%q", peerAfter.status)
	}
	if builds != 1 {
		t.Fatalf("peer redundantly ran buildTerminal: builds=%d, want 1", builds)
	}
	resolvedTarget, err := filepath.EvalSymlinks(rebuiltMsg.target)
	if err != nil {
		t.Fatal(err)
	}
	if target := takeTerminalRestartTarget(); target != resolvedTarget {
		t.Fatalf("peer restart target = %q, want %q", target, resolvedTarget)
	}
	if agent := takeTerminalRestartAgent(); agent != "dev-agent-2" {
		t.Fatalf("peer restart agent = %q, want dev-agent-2", agent)
	}

	// Initiator receives RPC response -> restarts local daemon -> re-execs keeping dev-agent-1.
	initiator, restartDaemonCmd := initiator.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:   "response",
		ID:     rpc.ID,
		Result: json.RawMessage(`{"broadcasted":true}`),
	}})
	if restartDaemonCmd == nil {
		t.Fatal("initiator did not schedule local daemon restart after broadcast response")
	}

	// Execute the batch to find devUpdateDaemonRestartedMsg.
	var daemonMsg devUpdateDaemonRestartedMsg
	foundDaemonMsg := false
	var collect func(tea.Cmd)
	collect = func(c tea.Cmd) {
		if c == nil {
			return
		}
		switch res := c().(type) {
		case tea.BatchMsg:
			for _, sub := range res {
				collect(sub)
			}
		case devUpdateDaemonRestartedMsg:
			daemonMsg = res
			foundDaemonMsg = true
		}
	}
	// Close messages channel so waitForProtocol returns cleanly instead of blocking.
	close(initiator.backend.messages)
	collect(restartDaemonCmd)
	if !foundDaemonMsg || daemonMsg.err != nil {
		t.Fatalf("daemon restart msg = %+v (found=%t)", daemonMsg, foundDaemonMsg)
	}
	if daemonRestarts != 1 {
		t.Fatalf("daemonRestarts = %d, want 1", daemonRestarts)
	}

	finalModel, quitCmd := initiator.Update(daemonMsg)
	if !isQuitCmd(quitCmd) {
		t.Fatalf("initiator did not quit into exec after daemon restart: status=%q", finalModel.(model).status)
	}
	if target := takeTerminalRestartTarget(); target != rebuiltMsg.target {
		t.Fatalf("initiator restart target = %q, want %q", target, rebuiltMsg.target)
	}
	if agent := takeTerminalRestartAgent(); agent != "dev-agent-1" {
		t.Fatalf("initiator restart agent = %q, want dev-agent-1", agent)
	}
}

func TestDevTerminalRestartRejectsUntrustedTargets(t *testing.T) {
	forceRestartRebuild(t, true)
	resetRestartGlobals(t)
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)

	checkout := t.TempDir()
	clientDir := filepath.Join(checkout, "client")
	if err := os.MkdirAll(filepath.Join(clientDir, "cmd", "brood"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(clientDir, "cmd", "brood", "main.go"), []byte("package main\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("BROOD_CLIENT_DIR", clientDir)

	own := writeExecutable(t, t.TempDir(), "own-brood")
	withExecutable(t, own)

	inState := writeExecutable(t, state, "terminal-dev")
	inCheckout := writeExecutable(t, clientDir, "brood")
	untrusted := writeExecutable(t, t.TempDir(), "evil-bin")
	tmpEvilDir := filepath.Join(state, "tmp")
	if err := os.MkdirAll(tmpEvilDir, 0o700); err != nil {
		t.Fatal(err)
	}
	tmpEvil := writeExecutable(t, tmpEvilDir, "evil.sh")
	extDir := filepath.Join(state, "extensions")
	if err := os.MkdirAll(extDir, 0o700); err != nil {
		t.Fatal(err)
	}
	extEvil := writeExecutable(t, extDir, "x")
	nonExec := filepath.Join(state, "not-exec")
	if err := os.WriteFile(nonExec, []byte("plain"), 0o600); err != nil {
		t.Fatal(err)
	}
	escapeLink := filepath.Join(state, "escape-link")
	if err := os.Symlink(untrusted, escapeLink); err != nil {
		t.Fatal(err)
	}
	linkToTerminalDev := filepath.Join(state, "terminal-dev-link")
	if err := os.Symlink(inState, linkToTerminalDev); err != nil {
		t.Fatal(err)
	}

	rejected := []struct {
		name   string
		target string
	}{
		{"empty target", ""},
		{"relative path", "./terminal-dev"},
		{"arbitrary external binary", untrusted},
		{"executable inside stateDir/tmp", tmpEvil},
		{"executable inside stateDir/extensions", extEvil},
		{"executable inside checkout clientDir", inCheckout},
		{"symlink escape out of stateDir", escapeLink},
		{"symlink pointing to stateDir/terminal-dev", linkToTerminalDev},
		{"non-executable file in stateDir", nonExec},
		{"directory path", state},
	}
	for _, tc := range rejected {
		t.Run("reject/"+tc.name, func(t *testing.T) {
			peer := newModel(&backend{messages: make(chan protocolMessage)})
			peer.activeAgentID = "agent-safe"
			after, _ := peer.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
				Type:   "event",
				Event:  "terminal_restart",
				Target: tc.target,
			}})
			if after.autoRestartTerminal || takeTerminalRestartTarget() != "" {
				t.Fatalf("peer accepted untrusted target %q", tc.target)
			}
		})
	}

	accepted := []struct {
		name   string
		target string
	}{
		{"exact stateDir/terminal-dev", inState},
		{"same file as own executable", own},
	}
	for _, tc := range accepted {
		t.Run("accept/"+tc.name, func(t *testing.T) {
			peer := newModel(&backend{messages: make(chan protocolMessage)})
			peer.activeAgentID = "agent-keep"
			after, cmd := peer.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
				Type:   "event",
				Event:  "terminal_restart",
				Target: tc.target,
			}})
			if !isQuitCmd(cmd) {
				t.Fatalf("peer rejected valid target %q (status=%q)", tc.target, after.status)
			}
			if target := takeTerminalRestartTarget(); target == "" {
				t.Fatalf("peer did not stage restart target for %q", tc.target)
			}
			if agent := takeTerminalRestartAgent(); agent != "agent-keep" {
				t.Fatalf("peer agent = %q, want agent-keep", agent)
			}
		})
	}
}

func runCmdBatchForMessages(cmd tea.Cmd) []tea.Msg {
	if cmd == nil {
		return nil
	}
	var out []tea.Msg
	var walk func(tea.Cmd)
	walk = func(c tea.Cmd) {
		if c == nil {
			return
		}
		msg := c()
		if batch, ok := msg.(tea.BatchMsg); ok {
			for _, sub := range batch {
				walk(sub)
			}
			return
		}
		if msg != nil {
			out = append(out, msg)
		}
	}
	walk(cmd)
	return out
}

func TestFailedAutoRestartPreservesProtocolPumpAndReconnect(t *testing.T) {
	forceRestartRebuild(t, false)
	resetRestartGlobals(t)

	// 1. Live handleProtocolEnvelope where restartTerminalTo fails must still re-arm waitForProtocol.
	msgs := make(chan protocolMessage, 1)
	msgs <- protocolMessage{Type: "event", Event: "ping"}
	m := newModel(&backend{messages: msgs})
	m.loading = false
	m.autoRestartTerminal = true
	m.autoRestartTarget = filepath.Join(t.TempDir(), "does-not-exist")

	after, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{Type: "event", Event: "ping"}})
	if !strings.Contains(after.status, "Restart failed") {
		t.Fatalf("expected restart failure status, got %q", after.status)
	}
	if takeTerminalRestartTarget() != "" {
		t.Fatal("failed restartTerminalTo should not stage restart target")
	}
	if cmd == nil {
		t.Fatal("failed restartTerminalTo returned nil cmd and killed protocol pump")
	}
	gotMsgs := runCmdBatchForMessages(cmd)
	foundPump := false
	for _, msg := range gotMsgs {
		if env, ok := msg.(protocolEnvelopeMsg); ok && env.message.Event == "ping" {
			foundPump = true
		}
	}
	if !foundPump {
		t.Fatalf("expected waitForProtocol to pump next message after failed restartTerminalTo, got %#v", gotMsgs)
	}

	// 2. Reconnect handleDaemonLifecycle where restartTerminal fails must fall through to full reconnect batch + waitForProtocol.
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")
	if err := os.WriteFile(updatePendingPath(), []byte(`{"terminal_version":"v2.0.0","terminal_path":"`+self+`"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	prevRemove := removeUpdatePending
	removeUpdatePending = func(string) error { return errors.New("permission denied") }
	t.Cleanup(func() { removeUpdatePending = prevRemove })

	reconnReader, reconnWriter, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reconnReader.Close()

	reconnMsgs := make(chan protocolMessage, 1)
	reconnMsgs <- protocolMessage{Type: "event", Event: "ping"}
	fresh := &backend{
		messages: reconnMsgs,
		stdin:    reconnWriter,
		pending:  map[string]requestContext{},
		terminalInstalled: &terminalInstalled{
			TerminalVersion: "v2.0.0",
			TerminalPaths:   []string{self},
			AutoRestart:     true,
		},
	}

	oldTerm := testModel()
	oldTerm.activeAgentID = "agent-keep-alive"
	reconnected, reconnCmd := oldTerm.handleDaemonLifecycle(daemonLifecycleMsg{
		action:  "reconnect",
		backend: fresh,
	})
	if !strings.Contains(reconnected.status, "Restart failed") {
		t.Fatalf("expected restart failure status on reconnect, got %q", reconnected.status)
	}
	if takeTerminalRestartTarget() != "" {
		t.Fatal("failed reconnect restartTerminal should not stage restart target")
	}
	if reconnCmd == nil {
		t.Fatal("failed reconnect restartTerminal returned nil cmd and left terminal deaf")
	}

	// Drain batch commands and confirm both RPC requests (agents.list, conversation.get) and waitForProtocol ran.
	reconnResults := runCmdBatchForMessages(reconnCmd)
	reconnWriter.Close()
	foundReconnPump := false
	for _, msg := range reconnResults {
		if env, ok := msg.(protocolEnvelopeMsg); ok && env.message.Event == "ping" {
			foundReconnPump = true
		}
	}
	if !foundReconnPump {
		t.Fatalf("expected waitForProtocol on failed reconnect auto-restart, got %#v", reconnResults)
	}
	dec := json.NewDecoder(reconnReader)
	methods := map[string]bool{}
	for dec.More() {
		var rpc struct {
			Method string `json:"method"`
		}
		if err := dec.Decode(&rpc); err != nil {
			t.Fatal(err)
		}
		methods[rpc.Method] = true
	}
	if !methods["agents.list"] || !methods["conversation.get"] {
		t.Fatalf("expected reconnect RPCs after failed auto-restart, got methods=%v", methods)
	}
}

func TestValidTerminalRestartTargetRejectsSymlinkedTerminalDev(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	own := writeExecutable(t, t.TempDir(), "own-brood")
	evil := writeExecutable(t, t.TempDir(), "evil-bin")
	symlinkedTarget := filepath.Join(state, "terminal-dev")
	if err := os.Symlink(evil, symlinkedTarget); err != nil {
		t.Fatal(err)
	}
	if got, ok := validTerminalRestartTarget(symlinkedTarget, func() (string, error) { return own, nil }); ok || got != "" {
		t.Fatalf("validTerminalRestartTarget accepted symlinked stateDir/terminal-dev: got=%q ok=%t", got, ok)
	}
}

func TestDevUpdateBroadcastErrorTimeoutAndDaemonRestartFailureRecovery(t *testing.T) {
	forceRestartRebuild(t, true)
	resetRestartGlobals(t)
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	target := writeExecutable(t, state, "terminal-dev")
	own := writeExecutable(t, t.TempDir(), "own-brood")
	withExecutable(t, own)

	// 1. daemon.restart_terminals returning an error payload still restarts daemon with a warning.
	t.Run("rpc_error_response_proceeds_with_warning", func(t *testing.T) {
		resetRestartGlobals(t)
		restarts := 0
		prev := restartDaemonBackend
		restartDaemonBackend = func() (*backend, error) {
			restarts++
			return &backend{messages: make(chan protocolMessage)}, nil
		}
		t.Cleanup(func() { restartDaemonBackend = prev })

		msgs := make(chan protocolMessage)
		close(msgs)
		m := newModel(&backend{
			messages: msgs,
			pending:  map[string]requestContext{"req-1": {method: "daemon.restart_terminals"}},
		})
		m.devUpdating = true
		m.devUpdateTarget = target
		m.devUpdateBroadcastID = 1

		after, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
			Type:   "response",
			ID:     "req-1",
			Result: json.RawMessage(`{"error":"unknown method: daemon.restart_terminals"}`),
		}})
		if !after.devUpdateDaemonRestarting || !strings.Contains(after.devUpdateWarning, "could not notify peer terminals") {
			t.Fatalf("expected daemon restart + warning, got restarting=%t warning=%q status=%q", after.devUpdateDaemonRestarting, after.devUpdateWarning, after.status)
		}
		var daemonMsg devUpdateDaemonRestartedMsg
		found := false
		for _, msg := range runCmdBatchForMessages(cmd) {
			if dm, ok := msg.(devUpdateDaemonRestartedMsg); ok {
				daemonMsg = dm
				found = true
			}
		}
		if !found || daemonMsg.err != nil || restarts != 1 {
			t.Fatalf("daemon restart msg=%+v found=%t restarts=%d", daemonMsg, found, restarts)
		}
		if !strings.Contains(daemonMsg.warning, "unknown method") {
			t.Fatalf("expected warning propagated into daemon restart msg, got %q", daemonMsg.warning)
		}
	})

	// 2. Broadcast timeout proceeds with daemon restart + warning.
	t.Run("broadcast_timeout_proceeds_with_warning", func(t *testing.T) {
		resetRestartGlobals(t)
		restarts := 0
		prev := restartDaemonBackend
		restartDaemonBackend = func() (*backend, error) {
			restarts++
			return &backend{messages: make(chan protocolMessage)}, nil
		}
		t.Cleanup(func() { restartDaemonBackend = prev })

		m := newModel(&backend{messages: make(chan protocolMessage)})
		m.devUpdating = true
		m.devUpdateTarget = target
		m.devUpdateBroadcastID = 7

		updated, cmd := m.Update(devUpdateBroadcastTimeoutMsg{id: 7})
		after := updated.(model)
		if !after.devUpdateDaemonRestarting || !strings.Contains(after.devUpdateWarning, "timed out notifying peer terminals") {
			t.Fatalf("timeout did not trigger daemon restart with warning: restarting=%t warning=%q", after.devUpdateDaemonRestarting, after.devUpdateWarning)
		}
		msg, ok := cmd().(devUpdateDaemonRestartedMsg)
		if !ok || msg.err != nil || restarts != 1 {
			t.Fatalf("timeout daemon restart msg=%#v restarts=%d", msg, restarts)
		}
	})

	// 3. Unrelated error envelopes during dev /update build or broadcast must NOT abort it;
	// and handleTerminalRebuilt with devUpdating=false falls back to single-terminal rebuild.
	t.Run("unrelated_error_during_build_and_broadcast_does_not_abort_dev_update", func(t *testing.T) {
		resetRestartGlobals(t)
		prevTimeout := devUpdateBroadcastTimeout
		devUpdateBroadcastTimeout = 10 * time.Millisecond
		t.Cleanup(func() { devUpdateBroadcastTimeout = prevTimeout })

		restarts := 0
		prevRestart := restartDaemonBackend
		restartDaemonBackend = func() (*backend, error) {
			restarts++
			return &backend{messages: make(chan protocolMessage)}, nil
		}
		t.Cleanup(func() { restartDaemonBackend = prevRestart })

		reader, writer, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		defer reader.Close()

		msgs := make(chan protocolMessage)
		close(msgs)
		b := &backend{
			messages: msgs,
			stdin:    writer,
			pending: map[string]requestContext{
				"models-err": {method: "models.list"},
				"steer-err":  {method: "conversation.steer"},
			},
		}
		m := newModel(b)
		m.updating = true
		m.devUpdating = true
		m.activeAgentID = "dev-agent-err-resilient"

		// Unrelated RPC error during the build phase must not abort devUpdating.
		m.applyProtocol(protocolMessage{Type: "error", ID: "models-err", Error: "models unavailable"})
		if !m.devUpdating || !m.updating {
			t.Fatalf("unrelated error during build cleared devUpdating: devUpdating=%t updating=%t", m.devUpdating, m.updating)
		}

		// Build completes -> broadcasts daemon.restart_terminals.
		updated, broadcastCmd := m.Update(terminalRebuiltMsg{target: target, devUpdate: true})
		m = updated.(model)
		if !m.devUpdating || m.devUpdateTarget != target || m.devUpdateBroadcastID == 0 {
			t.Fatalf("expected active broadcast after build, got devUpdating=%t target=%q id=%d", m.devUpdating, m.devUpdateTarget, m.devUpdateBroadcastID)
		}
		if batch, ok := broadcastCmd().(tea.BatchMsg); ok {
			for _, sub := range batch {
				if sub != nil {
					_ = sub()
				}
			}
		}
		writer.Close()
		var rpc struct {
			ID     string `json:"id"`
			Method string `json:"method"`
		}
		if err := json.NewDecoder(reader).Decode(&rpc); err != nil {
			t.Fatal(err)
		}
		if rpc.Method != "daemon.restart_terminals" {
			t.Fatalf("expected daemon.restart_terminals broadcast, got %+v", rpc)
		}

		// Unrelated RPC error during broadcast window must not clear devUpdating or broadcastID.
		savedID := m.devUpdateBroadcastID
		m.applyProtocol(protocolMessage{Type: "error", ID: "steer-err", Error: "steer failed"})
		if !m.devUpdating || m.devUpdateTarget != target || m.devUpdateBroadcastID != savedID {
			t.Fatalf("unrelated error during broadcast corrupted dev update: updating=%t target=%q id=%d (want %d)", m.devUpdating, m.devUpdateTarget, m.devUpdateBroadcastID, savedID)
		}

		// Broadcast response still advances to daemon restart cleanly.
		afterResp, restartCmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
			Type:   "response",
			ID:     rpc.ID,
			Result: json.RawMessage(`{"broadcasted":true}`),
		}})
		if !afterResp.devUpdateDaemonRestarting {
			t.Fatal("expected daemon restart after broadcast response despite earlier unrelated error")
		}
		for _, msg := range runCmdBatchForMessages(restartCmd) {
			if dm, ok := msg.(devUpdateDaemonRestartedMsg); ok && dm.err != nil {
				t.Fatalf("unexpected daemon restart err: %v", dm.err)
			}
		}
		if restarts != 1 {
			t.Fatalf("daemon restarts = %d, want 1", restarts)
		}

		// If devUpdating is false when terminalRebuiltMsg{devUpdate: true} arrives,
		// handleTerminalRebuilt must NOT broadcast and must treat it as a normal rebuild.
		resetRestartGlobals(t)
		normal := newModel(&backend{messages: make(chan protocolMessage)})
		normal.devUpdating = false
		normal.activeAgentID = "single-term-agent"
		normalAfter, normalCmd := normal.handleTerminalRebuilt(terminalRebuiltMsg{target: target, devUpdate: true})
		if !isQuitCmd(normalCmd) {
			t.Fatalf("expected single-terminal quit when devUpdating=false, status=%q", normalAfter.status)
		}
		if got := takeTerminalRestartTarget(); got != target {
			t.Fatalf("restart target = %q, want %q", got, target)
		}
		if got := takeTerminalRestartAgent(); got != "single-term-agent" {
			t.Fatalf("restart agent = %q, want single-term-agent", got)
		}
	})

	// 3b. Monotonic devUpdateBroadcastSeq prevents a delayed timeout from attempt #1 from matching attempt #2.
	t.Run("delayed_timeout_from_attempt_1_ignored_during_attempt_2", func(t *testing.T) {
		resetRestartGlobals(t)
		restarts := 0
		prevRestart := restartDaemonBackend
		restartDaemonBackend = func() (*backend, error) {
			restarts++
			return &backend{messages: make(chan protocolMessage)}, nil
		}
		t.Cleanup(func() { restartDaemonBackend = prevRestart })

		// Attempt #1 gets broadcast ID 1, then ends via failed daemon restart (resetting active ID to 0).
		m := newModel(&backend{messages: make(chan protocolMessage)})
		m.devUpdating = true
		m, _ = m.handleTerminalRebuilt(terminalRebuiltMsg{target: target, devUpdate: true})
		if m.devUpdateBroadcastID != 1 || m.devUpdateBroadcastSeq != 1 {
			t.Fatalf("attempt 1 ids = (active=%d, seq=%d), want (1, 1)", m.devUpdateBroadcastID, m.devUpdateBroadcastSeq)
		}
		m, _ = m.handleDevUpdateDaemonRestarted(devUpdateDaemonRestartedMsg{target: target, err: errors.New("boom")})
		if m.devUpdateBroadcastID != 0 || m.devUpdateBroadcastSeq != 1 {
			t.Fatalf("after attempt 1 failure ids = (active=%d, seq=%d), want (0, 1)", m.devUpdateBroadcastID, m.devUpdateBroadcastSeq)
		}

		// Attempt #2 gets broadcast ID 2 (monotonic sequence).
		m.devUpdating = true
		m, _ = m.handleTerminalRebuilt(terminalRebuiltMsg{target: target, devUpdate: true})
		if m.devUpdateBroadcastID != 2 || m.devUpdateBroadcastSeq != 2 {
			t.Fatalf("attempt 2 ids = (active=%d, seq=%d), want (2, 2)", m.devUpdateBroadcastID, m.devUpdateBroadcastSeq)
		}

		// Delayed timeout from attempt #1 MUST be ignored.
		updated1, cmd1 := m.Update(devUpdateBroadcastTimeoutMsg{id: 1})
		after1 := updated1.(model)
		if after1.devUpdateDaemonRestarting || cmd1 != nil || after1.devUpdateBroadcastID != 2 {
			t.Fatalf("delayed timeout from attempt #1 interfered with attempt #2: restarting=%t cmd=%v id=%d", after1.devUpdateDaemonRestarting, cmd1 != nil, after1.devUpdateBroadcastID)
		}

		// Matching timeout for attempt #2 DOES trigger daemon restart.
		updated2, cmd2 := after1.Update(devUpdateBroadcastTimeoutMsg{id: 2})
		after2 := updated2.(model)
		if !after2.devUpdateDaemonRestarting || cmd2 == nil {
			t.Fatalf("attempt #2 timeout did not trigger daemon restart: restarting=%t cmd=%v", after2.devUpdateDaemonRestarting, cmd2 != nil)
		}
		if dm, ok := cmd2().(devUpdateDaemonRestartedMsg); !ok || dm.err != nil || restarts != 1 {
			t.Fatalf("attempt #2 daemon restart = %#v restarts=%d", dm, restarts)
		}
	})

	// 4. Failed daemon restart after backend.exited was suppressed clears devUpdating and schedules reconnect.
	t.Run("daemon_restart_failure_recovers_reconnect", func(t *testing.T) {
		resetRestartGlobals(t)
		m := newModel(&backend{messages: make(chan protocolMessage)})
		m.devUpdating = true
		m.devUpdateTarget = target
		m.devUpdateDaemonRestarting = true
		m.updateRestarting = true

		// Simulate backend.exited arriving while daemon restart is in flight: reconnect is suppressed.
		afterExit, exitCmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
			Type:  "error",
			Event: "backend.exited",
			Error: "Elixir backend stopped",
		}})
		if !afterExit.backendStopped || exitCmd != nil {
			t.Fatalf("expected backendStopped=true and suppressed reconnect while devUpdateDaemonRestarting, got stopped=%t cmd=%v", afterExit.backendStopped, exitCmd != nil)
		}

		// Now daemon restart fails -> must clear devUpdating and return a reconnect command.
		recovered, reconnCmd := afterExit.handleDevUpdateDaemonRestarted(devUpdateDaemonRestartedMsg{
			target: target,
			err:    errors.New("daemon failed to start"),
		})
		if recovered.devUpdating || recovered.devUpdateDaemonRestarting || recovered.devUpdateTarget != "" || recovered.devUpdateBroadcastID != 0 {
			t.Fatalf("failed daemon restart left devUpdating dirty: %+v", recovered)
		}
		if !strings.Contains(recovered.status, "Daemon restart failed: daemon failed to start") {
			t.Fatalf("unexpected failure status: %q", recovered.status)
		}
		if reconnCmd == nil {
			t.Fatal("expected reconnect command when daemon restart fails after backendStopped")
		}
	})
}

func TestCrossProjectFocusedAgentSurvivesStartupRosterLoad(t *testing.T) {
	for _, tc := range []struct {
		name         string
		scopedAgents string
	}{
		{
			name:         "non_empty_scoped_roster",
			scopedAgents: `[{"id":"agent-a","name":"alpha","project_root":"/work/project-a","status":"idle"}]`,
		},
		{
			name:         "empty_scoped_roster",
			scopedAgents: `[]`,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reader, writer, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			defer reader.Close()

			msgs := make(chan protocolMessage)
			close(msgs)
			b := &backend{
				messages: msgs,
				stdin:    writer,
				pending: map[string]requestContext{
					"list-1": {method: "agents.list", sequence: 1},
				},
				scope: workspaceScope{Root: "/work/project-a", Cwd: "/work/project-a"},
			}
			m := newModel(b)
			m.setRequestedAgent("agent-b")

			// 1. Initial project-scoped agents.list omits agent-b -> must preserve activeAgentID and request show_all=true.
			afterScoped, cmd1 := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
				Type:   "response",
				ID:     "list-1",
				Result: json.RawMessage(`{"agents":` + tc.scopedAgents + `,"show_all":false,"project_root":"/work/project-a"}`),
			}})
			if afterScoped.activeAgentID != "agent-b" {
				t.Fatalf("scoped agents.list cleared requested cross-project activeAgentID: got %q, want agent-b", afterScoped.activeAgentID)
			}
			if !afterScoped.showAllAgents {
				t.Fatal("expected showAllAgents to be enabled to resolve requested cross-project agent")
			}
			runCmdBatchForMessages(cmd1)

			var listReq struct {
				ID     string         `json:"id"`
				Method string         `json:"method"`
				Params map[string]any `json:"params"`
			}
			dec := json.NewDecoder(reader)
			if err := dec.Decode(&listReq); err != nil {
				t.Fatal(err)
			}
			if listReq.Method != "agents.list" || listReq.Params["show_all"] != true {
				t.Fatalf("expected follow-up agents.list(show_all=true), got %+v", listReq)
			}

			// 2. Follow-up show_all=true agents.list includes agent-b -> keeps activeAgentID and loads its conversation.
			afterAll, cmd2 := afterScoped.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
				Type: "response",
				ID:   listReq.ID,
				Result: json.RawMessage(`{"agents":[` +
					`{"id":"agent-a","name":"alpha","project_root":"/work/project-a","status":"idle"},` +
					`{"id":"agent-b","name":"beta","project_root":"/work/project-b","status":"idle"}` +
					`],"show_all":true,"project_root":"/work/project-a"}`),
			}})
			if afterAll.activeAgentID != "agent-b" {
				t.Fatalf("activeAgentID = %q, want agent-b", afterAll.activeAgentID)
			}
			if afterAll.selectedAgentID() != "agent-b" {
				t.Fatalf("selectedAgentID = %q, want agent-b", afterAll.selectedAgentID())
			}
			runCmdBatchForMessages(cmd2)
			writer.Close()

			var convReq struct {
				Method string         `json:"method"`
				Params map[string]any `json:"params"`
			}
			if err := dec.Decode(&convReq); err != nil {
				t.Fatal(err)
			}
			if convReq.Method != "conversation.get" || convReq.Params["agent_id"] != "agent-b" {
				t.Fatalf("expected conversation.get for agent-b, got %+v", convReq)
			}
		})
	}

	// Nonexistent --agent falls back cleanly to blank after one show_all=true check (no loop).
	t.Run("missing_requested_agent_falls_back_cleanly", func(t *testing.T) {
		reader, writer, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		defer reader.Close()
		defer writer.Close()

		msgs := make(chan protocolMessage)
		close(msgs)
		b := &backend{
			messages: msgs,
			stdin:    writer,
			pending: map[string]requestContext{
				"list-1": {method: "agents.list", sequence: 1},
			},
			scope: workspaceScope{Root: "/work/project-a", Cwd: "/work/project-a"},
		}
		m := newModel(b)
		m.setRequestedAgent("agent-gone")

		afterScoped, cmd1 := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
			Type:   "response",
			ID:     "list-1",
			Result: json.RawMessage(`{"agents":[],"show_all":false,"project_root":"/work/project-a"}`),
		}})
		runCmdBatchForMessages(cmd1)
		var listReq struct {
			ID string `json:"id"`
		}
		if err := json.NewDecoder(reader).Decode(&listReq); err != nil {
			t.Fatal(err)
		}

		afterAll, _ := afterScoped.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
			Type:   "response",
			ID:     listReq.ID,
			Result: json.RawMessage(`{"agents":[{"id":"agent-a","name":"alpha","project_root":"/work/project-a","status":"idle"}],"show_all":true,"project_root":"/work/project-a"}`),
		}})
		if afterAll.activeAgentID != "" || afterAll.refreshAgentsForRequested {
			t.Fatalf("missing requested agent did not fall back cleanly: active=%q refresh=%t", afterAll.activeAgentID, afterAll.refreshAgentsForRequested)
		}
	})
}

func TestCrossProjectRequestedAgentSurvivesInterveningScopedAgentsUpdated(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()

	msgs := make(chan protocolMessage)
	close(msgs)
	b := &backend{
		messages: msgs,
		stdin:    writer,
		pending: map[string]requestContext{
			"list-1": {method: "agents.list", sequence: 1},
		},
		scope: workspaceScope{Root: "/work/project-a", Cwd: "/work/project-a"},
	}
	m := newModel(b)
	m.setRequestedAgent("agent-b")

	// 1. Initial scoped agents.list triggers show_all=true lookup and keeps lookup pending.
	afterScoped, cmd1 := m.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:   "response",
		ID:     "list-1",
		Result: json.RawMessage(`{"agents":[{"id":"agent-a","name":"alpha","project_root":"/work/project-a","status":"idle"}],"show_all":false,"project_root":"/work/project-a"}`),
	}})
	if afterScoped.activeAgentID != "agent-b" || !afterScoped.requestedAgentLookupPending {
		t.Fatalf("expected activeAgentID=agent-b and pending lookup, got active=%q pending=%t", afterScoped.activeAgentID, afterScoped.requestedAgentLookupPending)
	}
	runCmdBatchForMessages(cmd1)

	var listReq struct {
		ID     string         `json:"id"`
		Method string         `json:"method"`
		Params map[string]any `json:"params"`
	}
	dec := json.NewDecoder(reader)
	if err := dec.Decode(&listReq); err != nil {
		t.Fatal(err)
	}
	if listReq.Method != "agents.list" || listReq.Params["show_all"] != true {
		t.Fatalf("expected agents.list(show_all=true), got %+v", listReq)
	}

	// 2. Intervening scoped agents.updated arrives BEFORE show_all=true responds -> must NOT clear agent-b.
	afterIntervening, _ := afterScoped.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type:  "event",
		Event: "agents.updated",
		Agents: []agentSummary{
			{ID: "agent-a", Name: "alpha", ProjectRoot: "/work/project-a", Status: "running"},
		},
	}})
	if afterIntervening.activeAgentID != "agent-b" || !afterIntervening.requestedAgentLookupPending {
		t.Fatalf("intervening scoped agents.updated cleared requested cross-project agent: active=%q pending=%t", afterIntervening.activeAgentID, afterIntervening.requestedAgentLookupPending)
	}

	// 3. Authoritative show_all=true agents.list arrives with agent-b -> resolves, selects, and loads conversation.
	afterAll, cmd2 := afterIntervening.handleProtocolEnvelope(protocolEnvelopeMsg{protocolMessage{
		Type: "response",
		ID:   listReq.ID,
		Result: json.RawMessage(`{"agents":[` +
			`{"id":"agent-a","name":"alpha","project_root":"/work/project-a","status":"running"},` +
			`{"id":"agent-b","name":"beta","project_root":"/work/project-b","status":"idle"}` +
			`],"show_all":true,"project_root":"/work/project-a"}`),
	}})
	if afterAll.activeAgentID != "agent-b" || afterAll.selectedAgentID() != "agent-b" || afterAll.requestedAgentLookupPending {
		t.Fatalf("show_all=true resolution failed: active=%q selected=%q pending=%t", afterAll.activeAgentID, afterAll.selectedAgentID(), afterAll.requestedAgentLookupPending)
	}
	runCmdBatchForMessages(cmd2)
	writer.Close()

	var convReq struct {
		Method string         `json:"method"`
		Params map[string]any `json:"params"`
	}
	if err := dec.Decode(&convReq); err != nil {
		t.Fatal(err)
	}
	if convReq.Method != "conversation.get" || convReq.Params["agent_id"] != "agent-b" {
		t.Fatalf("expected conversation.get for agent-b, got %+v", convReq)
	}
}

func TestReconnectAutoRestartRequiresMatchingNewDaemonVersion(t *testing.T) {
	forceRestartRebuild(t, false)
	resetRestartGlobals(t)
	dir := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", dir)
	self := writeExecutable(t, dir, "brood")
	withExecutable(t, self)
	withRunningVersion(t, "v1.0.0")

	record := &terminalInstalled{
		TerminalVersion: "v2.0.0",
		TerminalPaths:   []string{self},
		AutoRestart:     true,
	}

	// Reconnect ready still reporting the old pre-update daemon version must NOT auto-restart yet.
	oldTerm := testModel()
	oldTerm.activeAgentID = "agent-ver-gate"
	oldDaemon := &backend{
		messages:          make(chan protocolMessage),
		serverVersion:     "v1.0.0",
		terminalInstalled: record,
	}
	afterOld, cmdOld := oldTerm.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: oldDaemon})
	if !afterOld.updateReady || afterOld.updateRestartPath != self {
		t.Fatalf("expected updateReady=true on old-daemon reconnect, got ready=%t path=%q", afterOld.updateReady, afterOld.updateRestartPath)
	}
	if target := takeTerminalRestartTarget(); target != "" {
		t.Fatalf("reconnected to old daemon v1.0.0 but prematurely auto-restarted into %q", target)
	}
	if cmdOld == nil {
		t.Fatal("expected normal reconnect batch cmd when waiting for new daemon version")
	}

	// Reconnect ready reporting the new daemon version (normalized) DOES auto-restart.
	newDaemon := &backend{
		messages:          make(chan protocolMessage),
		serverVersion:     "2.0.0",
		terminalInstalled: record,
	}
	afterNew, cmdNew := afterOld.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", backend: newDaemon})
	if !isQuitCmd(cmdNew) {
		t.Fatalf("did not auto-restart once daemon restarted to matching version 2.0.0: status=%q", afterNew.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("restart target = %q, want %q", target, self)
	}
	if agent := takeTerminalRestartAgent(); agent != "agent-ver-gate" {
		t.Fatalf("restart agent = %q, want agent-ver-gate", agent)
	}
}
