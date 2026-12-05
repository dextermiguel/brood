package main

import "testing"

func rolesAndBodies(entries []message) []string {
	out := make([]string, 0, len(entries))
	for _, entry := range entries {
		label := entry.role + ":" + entry.body
		if entry.toolID != "" {
			label = entry.role + "#" + entry.toolID
		}
		out = append(out, label)
	}
	return out
}

func midTurnSnapshot() conversationPayload {
	return conversationPayload{
		AgentID:   "agent-1",
		Status:    "running",
		Messages:  []apiMessage{{Role: "user", Text: "do the thing"}},
		Reasoning: "weighing options",
		Draft:     "here is what",
		LiveTools: []liveToolPayload{
			{CallID: "call-1", Tool: "elixir_repl", Code: "x", Output: "o", Status: "running"},
		},
	}
}

// Going in and out of a conversation duplicated every message on screen.
// Re-entry paints the cached snapshot and then the fresh one for the SAME
// agent, so the merge path runs against a transcript that already holds the
// live turn. Reasoning and the draft are both tail buffers; matching only the
// final row meant the reasoning entry could never find its own row while a
// draft sat below it, so each snapshot appended a second copy of both.
func TestRepeatedMidTurnSnapshotsDoNotDuplicateTailBuffers(t *testing.T) {
	snapshot := midTurnSnapshot()

	m := testModel()
	m.setConversation(snapshot)
	first := len(m.messages)

	for round := 0; round < 4; round++ {
		m.setConversation(snapshot)
		if len(m.messages) != first {
			t.Fatalf("round %d grew the transcript to %d rows: %q",
				round, len(m.messages), rolesAndBodies(m.messages))
		}
	}

	if got := countRole(m.messages, "Reasoning"); got != 1 {
		t.Fatalf("reasoning rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("draft rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if got := countRole(m.messages, "ToolRunning"); got != 1 {
		t.Fatalf("tool cards = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
}

// The live buffers must still grow as the turn advances: reconciliation keeps
// the longer copy, so a snapshot may never shorten what the user watched
// arrive, and a later snapshot must extend the row in place rather than append.
func TestLaterSnapshotExtendsTailBuffersInPlace(t *testing.T) {
	m := testModel()
	m.setConversation(midTurnSnapshot())

	later := midTurnSnapshot()
	later.Reasoning = "weighing options carefully"
	later.Draft = "here is what I found"
	m.setConversation(later)

	if got := countRole(m.messages, "Reasoning"); got != 1 {
		t.Fatalf("reasoning rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("draft rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	last := m.messages[len(m.messages)-1]
	if last.role != "Brood" || last.body != "here is what I found" {
		t.Fatalf("draft not extended in place: %q", rolesAndBodies(m.messages))
	}
}

// A settled assistant message in history must never absorb the next turn's
// draft: reconciliation is scoped to rows re-attached from the live turn.
func TestSettledAssistantRowDoesNotAbsorbTheNextDraft(t *testing.T) {
	settled := conversationPayload{
		AgentID: "agent-1",
		Status:  "idle",
		Messages: []apiMessage{
			{Role: "user", Text: "first"},
			{Role: "assistant", Text: "first answer"},
		},
	}

	m := testModel()
	m.setConversation(settled)

	running := settled
	running.Status = "running"
	running.Draft = "second"
	m.setConversation(running)

	if got := countRole(m.messages, "Brood"); got != 2 {
		t.Fatalf("want the settled answer plus a new draft row, got %d: %q",
			got, rolesAndBodies(m.messages))
	}
	if last := m.messages[len(m.messages)-1]; last.body != "second" {
		t.Fatalf("draft row not appended: %q", rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "first answer" {
		t.Fatalf("settled answer was overwritten: %q", rolesAndBodies(m.messages))
	}
}

// Leave mid-turn, the run settles while away, come back: the cached mid-turn
// payload is painted first, then the authoritative settled snapshot.
func TestReentryAfterSettleDoesNotDuplicateRows(t *testing.T) {
	cached := midTurnSnapshot()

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
	m.setConversation(cached)
	m.setConversation(fresh)

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("assistant rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	for _, entry := range m.messages {
		if entry.role == "ToolRunning" || entry.role == "ToolStreaming" {
			t.Fatalf("settled snapshot left a live card: %q", rolesAndBodies(m.messages))
		}
	}
	if last := m.messages[len(m.messages)-1]; last.body != "here is what I found" {
		t.Fatalf("final assistant text not authoritative: %q", rolesAndBodies(m.messages))
	}
}
