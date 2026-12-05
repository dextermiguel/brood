package main

import (
	"strings"
	"testing"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// The reported regression: a failed command (or any transient notice) used to
// change footer row count, re-budgeting the transcript viewport for about a
// second before snapping back. The frame must stay exactly window-sized, and
// the only legitimate chrome change is the live ticker appearing for a run
// and vanishing with it — any other event moving chrome is the bug.
func TestChromeHeightInvariantAcrossTransientEvents(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	wantRows := m.statusRows()
	idleChrome := m.chromeRows()
	if got := lipgloss.Height(m.View()); got != m.height {
		t.Fatalf("baseline frame height = %d, want %d", got, m.height)
	}

	paused := goalPayload{Goal: "", GoalStatus: "paused"}
	active := goalPayload{Goal: "ship footer", GoalStatus: "active", GoalTurns: 2}
	sequence := []protocolMessage{
		{Type: "event", Event: "run.started", AgentID: "agent-1"},
		{Type: "event", Event: "assistant.failed", AgentID: "agent-1", Error: "provider exploded"},
		{Type: "error", Error: "compact failed: boom"},
		{Type: "event", Event: "goal.updated", AgentID: "agent-1", Goal: &paused},
		{Type: "event", Event: "goal.updated", AgentID: "agent-1", Goal: &active},
		{Type: "event", Event: "update_available", Version: "v9.9.9"},
	}
	for at, envelope := range sequence {
		m.applyProtocol(envelope)
		if got := m.statusRows(); got != wantRows {
			t.Fatalf("event %d: statusRows = %d, want %d", at, got, wantRows)
		}
		if got, want := m.chromeRows(), idleChrome+m.activityRows(); got != want {
			t.Fatalf("event %d: chromeRows = %d, want %d (only the live ticker may change chrome)", at, got, want)
		}
		if got, want := m.conversation.Height, max(1, m.height-m.composerRows()-m.chromeRows()-m.pendingHeight()); got != want {
			t.Fatalf("event %d: viewport height = %d, want budget %d (transient state re-budgeted the transcript)", at, got, want)
		}
		if got := lipgloss.Height(m.View()); got != m.height {
			t.Fatalf("event %d: frame height = %d, want %d", at, got, m.height)
		}
	}
}

// Run errors belong in the transcript's system rows only; the footer's system
// slot must never duplicate assistant-failure text.
func TestAssistantFailureStaysOutOfTheFooter(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	failure := "The assistant run failed before completing: provider exploded"
	system := apiMessage{Role: "system", Text: failure}
	m.applyProtocol(protocolMessage{Type: "event", Event: "message.created", AgentID: "agent-1", Message: &system})
	m.applyProtocol(protocolMessage{Type: "event", Event: "assistant.failed", AgentID: "agent-1", Error: "provider exploded"})

	frame := xansi.Strip(m.View())
	lines := strings.Split(frame, "\n")
	footer := lines[len(lines)-1]
	if strings.Contains(footer, "provider exploded") {
		t.Fatalf("footer duplicated the run error: %q", footer)
	}
	if !strings.Contains(frame, failure) {
		t.Fatalf("transcript lost the failure row: %q", frame)
	}
}
