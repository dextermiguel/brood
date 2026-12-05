package main

import (
	"testing"
	"time"
)

// Escape mid-tool used to either drop the live card (the cancel snapshot
// wipes live_tools and the merge has no cancelled tombstone) or leave it
// spinning. The card the user watched must stay, marked cancelled.
func TestStopMarksTheLiveToolCardCancelled(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.messages = []message{
		{role: "You", body: "do the thing"},
		{role: "Brood", body: "I'll look"},
		{role: "ToolRunning", toolID: "call-1", toolName: "elixir_repl", code: "x", body: ""},
	}

	m.applyEvent(protocolMessage{Event: "assistant.cancelled", AgentID: "agent-1"})

	if got := countRole(m.messages, "ToolRunning") + countRole(m.messages, "ToolStreaming"); got != 0 {
		t.Fatalf("live card still running after stop: %q", rolesAndBodies(m.messages))
	}
	if countRole(m.messages, "ToolCancelled") != 1 {
		t.Fatalf("cancelled card missing: %q", rolesAndBodies(m.messages))
	}
}

// The cancel RPC replies with a snapshot that has persisted the draft and
// dropped live_tools. Applying that snapshot must not resurrect a spinner or
// erase the cancelled card, and must not clone the last assistant row.
func TestStopSnapshotDoesNotDropCancelledToolOrDuplicateAssistant(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.messages = []message{
		{role: "You", body: "first"},
		{role: "Brood", body: "first answer"},
		{role: "You", body: "now the next thing"},
		{role: "Brood", body: "I'll look", live: liveDraft},
		{role: "ToolRunning", toolID: "call-1", toolName: "elixir_repl", code: "x", live: liveTool},
	}

	m.applyEvent(protocolMessage{Event: "assistant.cancelled", AgentID: "agent-1"})
	m.setConversation(conversationPayload{
		AgentID: "agent-1",
		Status:  "idle",
		Messages: []apiMessage{
			{Role: "user", Text: "first"},
			{Role: "assistant", Text: "first answer"},
			{Role: "user", Text: "now the next thing"},
			{Role: "assistant", Text: "I'll look"},
			{Role: "tool", CallID: "call-1", Tool: "elixir_repl", Code: "x", Status: "cancelled"},
		},
	})

	if got := countRole(m.messages, "Brood"); got != 2 {
		t.Fatalf("assistant rows = %d, want 2 (settled + cancelled draft): %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "first answer" || m.messages[3].body != "I'll look" {
		t.Fatalf("assistant text shuffled: %q", rolesAndBodies(m.messages))
	}
	if countRole(m.messages, "ToolRunning") != 0 {
		t.Fatalf("snapshot resurrected a spinner: %q", rolesAndBodies(m.messages))
	}
	if countRole(m.messages, "ToolCancelled") != 1 {
		t.Fatalf("cancelled tool missing after snapshot: %q", rolesAndBodies(m.messages))
	}
}

// Even when the server has not yet started persisting cancelled tools, the
// card the user watched must not vanish just because live_tools is empty.
func TestStopSnapshotWithoutACancelledRowKeepsTheCard(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.messages = []message{
		{role: "You", body: "do the thing"},
		{role: "ToolRunning", toolID: "call-1", toolName: "elixir_repl", code: "x"},
	}

	m.applyEvent(protocolMessage{Event: "assistant.cancelled", AgentID: "agent-1"})
	m.setConversation(conversationPayload{
		AgentID: "agent-1",
		Status:  "idle",
		Messages: []apiMessage{
			{Role: "user", Text: "do the thing"},
		},
	})

	if countRole(m.messages, "ToolRunning") != 0 {
		t.Fatalf("card still spinning: %q", rolesAndBodies(m.messages))
	}
	if countRole(m.messages, "ToolCancelled") != 1 {
		t.Fatalf("card disappeared on stop: %q", rolesAndBodies(m.messages))
	}
}

// A killed run can still emit assistant.completed. After stop that event must
// not open a second assistant row under the one the user already watched.
func TestLateCompletionAfterStopDoesNotDuplicateAssistant(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.messages = []message{
		{role: "You", body: "do the thing"},
		{role: "Brood", body: "I'll look", live: liveDraft},
		{role: "ToolRunning", toolID: "call-1", toolName: "elixir_repl", code: "x"},
	}

	m.applyEvent(protocolMessage{Event: "assistant.cancelled", AgentID: "agent-1"})
	m.applyEvent(protocolMessage{
		Event:   "assistant.completed",
		AgentID: "agent-1",
		Message: &apiMessage{Role: "assistant", Text: "I'll look"},
	})

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("late completion cloned the assistant: %q", rolesAndBodies(m.messages))
	}
	if countRole(m.messages, "ToolCancelled") != 1 {
		t.Fatalf("cancelled card lost after late completion: %q", rolesAndBodies(m.messages))
	}
}
