package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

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

	// Initiating terminal auto-restarts keeping its own focused agent.
	initAfter, initCmd := initiator.handleProtocolEnvelope(installedEvent)
	if !isQuitCmd(initCmd) {
		t.Fatalf("initiator did not auto-restart on terminal_installed(auto_restart=true): status=%q", initAfter.status)
	}
	if target := takeTerminalRestartTarget(); target != self {
		t.Fatalf("initiator target = %q, want %q", target, self)
	}
	if agent := takeTerminalRestartAgent(); agent != "agent-alpha" {
		t.Fatalf("initiator agent = %q, want agent-alpha", agent)
	}

	// Peer terminal in the same project auto-restarts keeping ITS OWN focused agent.
	peer := newModel(&backend{messages: make(chan protocolMessage)})
	peer.loading = false
	peer.activeAgentID = "agent-beta"
	peerAfter, peerCmd := peer.handleProtocolEnvelope(installedEvent)
	if !isQuitCmd(peerCmd) {
		t.Fatalf("peer did not auto-restart on terminal_installed(auto_restart=true): status=%q", peerAfter.status)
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

	updated, broadcastCmd := initiator.Update(rebuiltMsg)
	initiator = updated.(model)
	if broadcastCmd == nil {
		t.Fatal("expected daemon.restart_terminals broadcast command after dev rebuild")
	}
	if msg := broadcastCmd(); msg != nil {
		t.Fatalf("broadcast cmd returned unexpected msg: %#v", msg)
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
	nonExec := filepath.Join(state, "not-exec")
	if err := os.WriteFile(nonExec, []byte("plain"), 0o600); err != nil {
		t.Fatal(err)
	}
	escapeLink := filepath.Join(state, "escape-link")
	if err := os.Symlink(untrusted, escapeLink); err != nil {
		t.Fatal(err)
	}

	rejected := []struct {
		name   string
		target string
	}{
		{"empty target", ""},
		{"relative path", "./terminal-dev"},
		{"arbitrary external binary", untrusted},
		{"symlink escape out of stateDir", escapeLink},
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
		{"inside stateDir", inState},
		{"inside checkout clientDir", inCheckout},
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
