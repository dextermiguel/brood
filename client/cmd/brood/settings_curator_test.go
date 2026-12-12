package main

import (
	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
	"strings"
	"testing"
	"time"
)

func TestSettingsCuratorLocalConsentAndDiagnostics(t *testing.T) {
	m := testModel()
	w := &recordingWriter{}
	m.backend.stdin = w
	m.width, m.height = 80, 24
	m.activeAgentID = "agent-a"
	m.showSettings = true
	m.settingsSelected = settingsCompactRatio
	m, _ = m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyDown})
	var cmd tea.Cmd
	m, cmd = m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil {
		t.Fatal("no status request")
	}
	cmd()
	if !strings.Contains(w.requested("curator.get"), `"agent_id":"agent-a"`) {
		t.Fatal("missing agent scope")
	}
	key := func(k string) tea.KeyMsg { return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(k)} }
	if _, cmd = m.handleSettingsKey(key("e")); cmd != nil {
		t.Fatal("enabled before loading")
	}
	m.applyProtocol(protocolMessage{Type: "response", ID: "1", Result: []byte(`{"curator":{"enabled":false,"last_error":"quota exhausted","last_success":"2026-10-21T00:00:00Z","next_run":"2026-10-22T00:00:00Z","running":true}}`)})
	v := xansi.Strip(m.settingsView())
	for _, want := range []string{"agent-a", "quota exhausted", "2026-10-21", "2026-10-22", "Running: on", "e enable"} {
		if !strings.Contains(v, want) {
			t.Fatalf("missing %q: %s", want, v)
		}
	}
	m.height = 10
	for range m.curatorRows() {
		m, _ = m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyDown})
	}
	if !strings.Contains(m.settingsView(), "quota exhausted") {
		t.Fatal("cannot scroll to last error")
	}
	m.height = 24
	m, cmd = m.handleSettingsKey(key("e"))

	if cmd == nil {
		t.Fatal("missing save")
	}
	cmd()
	if got := w.requested("curator.set"); !strings.Contains(got, `"enabled":true`) || !strings.Contains(got, `"agent_id":"agent-a"`) || strings.Contains(got, "onboarding") {
		t.Fatal(got)
	}
	if _, cmd = m.handleSettingsKey(key("r")); cmd != nil {
		t.Fatal("read raced save")
	}
	m.applyProtocol(protocolMessage{Type: "response", ID: "2", Result: []byte(`{"curator":{"enabled":true}}`)})
	if !strings.Contains(m.settingsView(), "d disable") {
		t.Fatal(m.settingsView())
	}
	m, cmd = m.handleSettingsKey(key("d"))
	if cmd == nil {
		t.Fatal("missing disable")
	}
	cmd()
	m.applyProtocol(protocolMessage{Type: "error", ID: "3", Error: "save denied"})
	if !strings.Contains(m.settingsView(), "save denied") {
		t.Fatal(m.settingsView())
	}
	m, _ = m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEsc})
	if !m.showSettings || m.curatorPanel.open {
		t.Fatal("expected back to settings")
	}
}

func TestSettingsCuratorRetryAndReconnect(t *testing.T) {
	m := testModel()
	m.backend.stdin = &recordingWriter{}
	m, cmd := m.requestCurator(nil)
	cmd()
	retry := tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("r")}
	m.curatorPanel.retryAt = m.curatorPanel.retryAt.Add(-10 * time.Second)
	m, cmd = m.handleSettingsKey(retry)
	if cmd == nil {
		t.Fatal("stuck on dropped request")
	}
	cmd()
	reply := func(id string) {
		m.applyProtocol(protocolMessage{Type: "response", ID: id, Result: []byte(`{"curator":{"enabled":true}}`)})
	}
	reply("1")
	if !m.curatorPanel.pending || m.curatorPanel.state != nil {
		t.Fatal("late reply replaced retry")
	}
	m.applyProtocol(protocolMessage{Type: "error", Event: "backend.restarting", Error: "restarting"})
	if m.curatorPanel.pending {
		t.Fatal("pending after daemon restart")
	}
	m.backend.connectionID++
	m, cmd = m.handleSettingsKey(retry)
	if cmd == nil {
		t.Fatal("cannot reload after restart")
	}
	cmd()
	reply("3")
	if m.curatorPanel.pending || m.curatorPanel.state == nil {
		t.Fatal("reload failed")
	}
}

func TestSettingsCuratorGlobalPreferenceAcrossAgents(t *testing.T) {
	m := testModel()
	m.width, m.height = 90, 24
	m.backend.auth = emptyReport()
	m.backend.stdin = &recordingWriter{}
	m.activeAgentID = "old"
	m, cmd := m.requestCurator(nil)
	cmd()
	m.activeAgentID = "new"
	m.applyProtocol(protocolMessage{Type: "response", ID: "1", Result: []byte(`{"curator":{"enabled":false,"last_error":"old failure"}}`)})
	if v := m.settingsView(); strings.Contains(v, "old failure") || !strings.Contains(v, "codex login") {
		t.Fatal(v)
	}
	m.backend.auth = configuredReport()
	if strings.Contains(m.settingsView(), "codex login") {
		t.Fatal("warned despite login")
	}
	enable := tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("e")}
	m, cmd = m.handleSettingsKey(enable)
	if cmd == nil {
		t.Fatal("agent switch blocked global toggle")
	}
	cmd()
	m.applyProtocol(protocolMessage{Type: "error", Error: "unrelated"})
	if !m.curatorPanel.pending || strings.Contains(m.settingsView(), "unrelated") {
		t.Fatal("uncorrelated error consumed save")
	}
	m.applyProtocol(protocolMessage{Type: "error", ID: "2", Error: "denied"})
	if v := m.settingsView(); !strings.Contains(v, "denied") || !strings.Contains(v, "e enable") {
		t.Fatal(v)
	}
	m, cmd = m.handleSettingsKey(enable)
	if cmd == nil {
		t.Fatal("failed save lost preference")
	}
	cmd()
	m.applyProtocol(protocolMessage{Type: "response", ID: "3", Result: []byte(`{"curator":{"enabled":true,"last_error":"new failure"}}`)})
	if v := m.settingsView(); !strings.Contains(v, "new failure") || strings.Contains(v, "denied") {
		t.Fatal(v)
	}
}

func TestSettingsCuratorRemoteIsUnavailable(t *testing.T) {
	m := testModel()
	m.backend.remote = true
	for _, row := range m.settingsRows() {
		if row == settingsCurator {
			t.Fatal("offered local toggle on gateway")
		}
	}
	m.settingsSelected = settingsCurator
	if next, cmd := m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEnter}); cmd != nil || !next.gatewayEditing || next.settingsSelected != settingsGateway {
		t.Fatal("sent request to gateway")
	}
}

func TestMemoryNoteLiveThenSnapshotAndHistory(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	c := staleTailSnapshot("done", 20)
	m.setConversation(c)
	note := apiMessage{Role: "system", Kind: "memory", Text: "memory updated · saved preference"}
	m.applyProtocol(protocolMessage{Type: "event", AgentID: c.AgentID, Event: "message.created", Message: &note})
	check := func() {
		t.Helper()
		if v := xansi.Strip(m.conversation.View()); strings.Count(v, "✎ memory updated") != 1 {
			t.Fatalf("expected one visible note: %q", v)
		}
	}
	check()
	c.Messages = append(c.Messages, note)
	m.setConversation(c)
	check()
	if countPersistent(m.messages) != 3 {
		t.Fatalf("history offset: %d", countPersistent(m.messages))
	}
	fresh := testModel()
	fresh.setConversation(c)
	if last := fresh.messages[len(fresh.messages)-1]; last.role != "Memory" || !isPersistent(last) || last.body != note.Text {
		t.Fatalf("bad replay: %+v", last)
	}
	m.onMemoryUpdated(protocolMessage{Text: "legacy only"})
	if countPersistent(m.messages) != 3 {
		t.Fatal("legacy note counted in durable history")
	}
}
