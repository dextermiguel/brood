package main

import "testing"

func TestLeavingPendingCreationClearsConnectingStatus(t *testing.T) {
	m, _ := recordingModel()
	m.loading = false
	m, _, _ = m.openNewAgentTerminal()
	if !m.connectingStatus() {
		t.Fatal("pending creation should show Connecting")
	}
	m.enterBlankConversation("")
	if m.connectingStatus() || m.creatingAgent {
		t.Fatal("blank view retained abandoned creation status")
	}
}

func TestOpeningExistingAgentClearsPendingCreationStatus(t *testing.T) {
	m, _ := recordingModel()
	m.loading = false
	m, _, _ = m.openNewAgentTerminal()
	m.agents = []agentSummary{{ID: "existing", Status: "idle"}}
	m, _ = m.openAgent(0)
	m.setConversation(conversationPayload{AgentID: "existing", Status: "idle"})
	if m.connectingStatus() || m.creatingAgent {
		t.Fatal("attached conversation retained abandoned creation status")
	}
	if got := m.activeAgentStatusLabel(); got != "idle" {
		t.Fatalf("status = %q, want idle", got)
	}
}
