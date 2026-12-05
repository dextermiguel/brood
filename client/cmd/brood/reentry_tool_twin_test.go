package main

import "testing"

// Re-entry paints the cached payload first and the authoritative one second.
// A cache captured mid-turn still lists a call as running, so the second paint
// re-attached that live card below the settled row the fresh snapshot brought
// in: one finished tool call, rendered twice, the second copy still spinning.
func TestReentryDoesNotLeaveALiveTwinOfASettledToolCall(t *testing.T) {
	cached := conversationPayload{
		AgentID:  "agent-1",
		Status:   "running",
		Messages: []apiMessage{{Role: "user", Text: "do the thing"}},
		LiveTools: []liveToolPayload{
			{CallID: "call-1", Tool: "elixir_repl", Code: "x", Output: "o", Status: "running"},
		},
	}
	fresh := conversationPayload{
		AgentID: "agent-1",
		Status:  "idle",
		Messages: []apiMessage{
			{Role: "user", Text: "do the thing"},
			{Role: "tool", CallID: "call-1", Tool: "elixir_repl", Code: "x", Output: "o", Status: "success"},
			{Role: "assistant", Text: "here is what I found"},
		},
	}

	m := testModel()
	m.openPendingAgent("agent-1", "Loading agent…")
	m.setConversation(cached)
	m.setConversation(fresh)

	for _, entry := range m.messages {
		if entry.role == "ToolRunning" || entry.role == "ToolStreaming" {
			t.Fatalf("settled call still has a live card: %q", rolesAndBodies(m.messages))
		}
	}
	seen := 0
	for _, entry := range m.messages {
		if entry.toolID == "call-1" {
			seen++
		}
	}
	if seen != 1 {
		t.Fatalf("call-1 rendered %d times, want 1: %q", seen, rolesAndBodies(m.messages))
	}
}

// A call that opened after the snapshot was taken is absent from LiveTools and
// has no settled twin, so it must survive the prune.
func TestLiveCardOpenedAfterTheSnapshotSurvivesReentry(t *testing.T) {
	settled := conversationPayload{
		AgentID: "agent-1",
		Status:  "running",
		Messages: []apiMessage{
			{Role: "user", Text: "do the thing"},
			{Role: "tool", CallID: "call-1", Tool: "elixir_repl", Code: "x", Output: "o", Status: "success"},
		},
	}

	m := testModel()
	m.openPendingAgent("agent-1", "Loading agent…")
	m.setConversation(settled)
	// A second call starts live, after that snapshot.
	m.applyEvent(protocolMessage{Event: "tool.started", CallID: "call-2", Tool: "elixir_repl", Code: "y"})
	if countRole(m.messages, "ToolRunning") != 1 {
		t.Fatalf("live card missing before re-entry: %q", rolesAndBodies(m.messages))
	}

	// The same snapshot arrives again; the new call has no settled twin.
	m.setConversation(settled)
	if countRole(m.messages, "ToolRunning") != 1 {
		t.Fatalf("prune removed a still-running call: %q", rolesAndBodies(m.messages))
	}
}
