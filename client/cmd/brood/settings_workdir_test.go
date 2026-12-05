package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestOutsideWorkdirToggleUpdatesOnlyCurrentAgent(t *testing.T) {
	for _, enabled := range []bool{false, true} {
		m, writer := recordingModel()
		m.activeAgentID = "agent-1"
		m.showSettings = true
		m.settingsSelected = settingsAllowOutsideWorkdir
		m.permissionMode = "manual"
		m.defaultPermissionMode = "approve"
		m.allowOutsideWorkdir = enabled
		got, cmd := m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEnter})
		if cmd == nil {
			t.Fatal("toggle did not send update")
		}
		cmd()
		var request struct {
			Params map[string]any `json:"params"`
		}
		if err := json.Unmarshal([]byte(writer.requested("agents.update")), &request); err != nil {
			t.Fatal(err)
		}
		if len(request.Params) != 2 || request.Params["agent_id"] != "agent-1" || request.Params["allow_outside_workdir"] != !enabled {
			t.Fatalf("update params = %#v", request.Params)
		}
		if writer.requested("defaults.update") != "" || got.permissionMode != "manual" || got.defaultPermissionMode != "approve" {
			t.Fatal("toggle changed permission modes or defaults")
		}
		if got.allowOutsideWorkdir != enabled {
			t.Fatal("changed before server confirmed success")
		}
	}
}

func TestOutsideWorkdirToggleRequiresCurrentAgent(t *testing.T) {
	m := testModel()
	m.activeAgentID = ""
	m.showSettings = true
	m.settingsSelected = settingsAllowOutsideWorkdir
	for _, line := range m.settingsData().lines {
		if line.kind == settingsLineItem && line.index == settingsAllowOutsideWorkdir {
			t.Fatal("blank terminal exposes agent toggle")
		}
	}
	_, cmd := m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd != nil {
		t.Fatal("blank terminal sent update")
	}
}

func TestOutsideWorkdirSnapshotRefreshAndAgentSwitch(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	for _, raw := range []string{
		`{"allow_outside_workdir":true,"permission_mode":"manual"}`,
		`{"allow_outside_workdir":false,"permission_mode":"manual"}`,
		`{"allow_outside_workdir":true,"permission_mode":"manual"}`,
		`{"permission_mode":"manual"}`,
	} {
		var snapshot conversationPayload
		if err := json.Unmarshal([]byte(raw), &snapshot); err != nil {
			t.Fatal(err)
		}
		m.applyMetadata(snapshot)
		want := strings.Contains(raw, `"allow_outside_workdir":true`)
		if m.allowOutsideWorkdir != want || m.permissionMode != "manual" {
			t.Fatalf("snapshot %s yielded %t/%s", raw, m.allowOutsideWorkdir, m.permissionMode)
		}
		found := false
		for _, line := range m.settingsData().lines {
			if line.kind == settingsLineItem && line.index == settingsAllowOutsideWorkdir {
				found = true
				if line.detail != onOff(want) {
					t.Fatalf("toggle displays %s", line.detail)
				}
			}
		}
		if !found {
			t.Fatal("current agent toggle missing")
		}
	}
}

func TestOutsideWorkdirAgentSelectionDoesNotLeakGrant(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "enabled", AllowOutsideWorkdir: true}, {ID: "disabled"}}
	for _, id := range []string{"enabled", "disabled", "enabled", "unknown"} {
		m.openPendingAgent(id, "loading")
		if m.allowOutsideWorkdir != (id == "enabled") {
			t.Fatalf("agent %s inherited wrong grant", id)
		}
	}
	m.openPendingAgent("enabled", "loading")
	m.enterBlankConversation("blank")
	if m.allowOutsideWorkdir {
		t.Fatal("cleared conversation retained grant")
	}
}

func TestOutsideWorkdirUpdateResponseAndFailure(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.permissionMode = "manual"
	m.applyResponse(protocolMessage{Result: json.RawMessage(`{"agent":{"id":"agent-1","allow_outside_workdir":true,"permission_mode":"manual"}}`)}, requestContext{method: "agents.update"})
	if !m.allowOutsideWorkdir || m.permissionMode != "manual" {
		t.Fatal("confirmed update not applied independently")
	}
	m.applyProtocol(protocolMessage{Type: "error", Error: "update denied"})
	if !m.allowOutsideWorkdir || m.permissionMode != "manual" {
		t.Fatal("failed update changed current permission state")
	}
	m.applyResponse(protocolMessage{Result: json.RawMessage(`{"agent":{"id":"agent-1","allow_outside_workdir":false,"permission_mode":"manual"}}`)}, requestContext{method: "agents.update"})
	if m.allowOutsideWorkdir || m.permissionMode != "manual" {
		t.Fatal("confirmed disable not applied independently")
	}
}
