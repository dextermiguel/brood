package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestManualApprovalPendingOpensOverlayWithSource(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.ready = true
	m.activeAgentID = "agent-1"
	m.applyProtocol(protocolMessage{
		Type:        "event",
		Event:       "manual_approval.pending",
		AgentID:     "agent-1",
		CallID:      "call-1",
		Tool:        "elixir_repl",
		Description: "Write hello.txt",
		Source:      "File.write!(\"hello.txt\", \"hi\")",
	})
	if !m.manualPanelActive() {
		t.Fatal("pending event should open the manual overlay")
	}
	view := normalizedView(m)
	if !strings.Contains(view, "Write hello.txt") || !strings.Contains(view, "File.write!") {
		t.Fatalf("overlay missing description or source: %q", view)
	}
}

func TestManualApprovalSnapshotSetsQueue(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.ready = true
	m.activeAgentID = "agent-1"
	m.setPendingManualApprovals([]manualApprovalPayload{
		{CallID: "call-1", Description: "Remove x", Source: "File.rm!(\"x\")"},
	})
	if !m.manualPanelActive() {
		t.Fatal("snapshot queue should open the overlay")
	}
	if !strings.Contains(normalizedView(m), "File.rm!") {
		t.Fatalf("overlay missing source: %q", normalizedView(m))
	}
}

func TestManualApprovalAllowSendsDecision(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 80, 24
	m.ready = true
	m.loading = false
	m.activeAgentID = "agent-1"
	m.queueManualApproval(manualApprovalPayload{
		CallID:      "call-9",
		Description: "Write x",
		Source:      "File.write!(\"x\", \"1\")",
	})
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("allow should send a request")
	}
	cmd()
	request := writer.requested("conversation.manual_approval")
	if !strings.Contains(request, `"call_id":"call-9"`) || !strings.Contains(request, `"decision":"allow"`) {
		t.Fatalf("allow request = %q", request)
	}
	if got.manualPanelActive() {
		t.Fatal("allow should drop the current entry")
	}
}

func TestManualApprovalDenySendsDecision(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 80, 24
	m.ready = true
	m.loading = false
	m.activeAgentID = "agent-1"
	m.queueManualApproval(manualApprovalPayload{
		CallID: "call-9",
		Source: "File.rm!(\"x\")",
	})
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("n")})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("deny should send a request")
	}
	cmd()
	request := writer.requested("conversation.manual_approval")
	if !strings.Contains(request, `"decision":"deny"`) {
		t.Fatalf("deny request = %q", request)
	}
	if got.manualPanelActive() {
		t.Fatal("deny should drop the current entry")
	}
}

func TestManualApprovalResolvedClosesOverlay(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.ready = true
	m.activeAgentID = "agent-1"
	m.queueManualApproval(manualApprovalPayload{CallID: "call-1", Source: "1 + 1"})
	m.applyProtocol(protocolMessage{
		Type:     "event",
		Event:    "manual_approval.resolved",
		AgentID:  "agent-1",
		CallID:   "call-1",
		Decision: "deny",
	})
	if m.manualPanelActive() || len(m.pendingManualApprovals) != 0 {
		t.Fatalf("resolved should drop the matching entry: %#v", m.pendingManualApprovals)
	}
}
