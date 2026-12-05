package main

import (
	"encoding/json"
	"testing"
)

// A fresh launch with no remembered agent must open the blank terminal even
// when the project already has agents (created via channels, peers, or after
// the last-agent record was lost). Regression: this path used to leave the
// client stuck on "Connecting…" with the composer unusable forever.
func TestNonEmptyRosterWithNoRememberedAgentOpensTheBlankTerminal(t *testing.T) {
	backend := &backend{messages: make(chan protocolMessage), pending: map[string]requestContext{
		"list": {method: "agents.list", sequence: 1},
	}}
	m := newModel(backend)
	m.activeAgentID, m.lastAgentFile = "", ""

	listResult, _ := json.Marshal(map[string]any{"agents": []agentSummary{{ID: "agent-1", Name: "agent-1"}}})
	updated, _ := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", ID: "list", Result: listResult}})
	got := updated.(model)
	if got.loading || got.status == "Connecting…" {
		t.Fatalf("blank launch stuck: loading=%t status=%q", got.loading, got.status)
	}
	if got.activeAgentID != "" {
		t.Fatalf("blank launch must not adopt an arbitrary agent: active=%q", got.activeAgentID)
	}
	if !got.composer.Focused() {
		t.Fatal("the blank terminal must be typable immediately")
	}
}
