package main

import (
	"testing"
	"time"
)

// The user-visible bug: the model says what it is about to do, then makes the
// call. Leaving and re-entering rendered the prose BELOW the tool card, so the
// transcript read backwards.
func saidThenCalled() conversationPayload {
	return conversationPayload{
		AgentID:  "agent-1",
		Status:   "running",
		Messages: []apiMessage{{Role: "user", Text: "are we ready?"}},
		Draft:    "Let me check the actual state.",
		DraftSeq: 0,
		LiveTools: []liveToolPayload{
			{CallID: "call-1", Tool: "elixir_repl", Code: "x", Status: "running", Seq: 1},
		},
	}
}

func TestReattachKeepsProseAboveTheCallItPreceded(t *testing.T) {
	m := testModel()
	m.setConversation(saidThenCalled())

	got := rolesAndBodies(m.messages)
	want := []string{"You:are we ready?", "Brood:Let me check the actual state.", "ToolRunning#call-1"}
	if len(got) != len(want) {
		t.Fatalf("rows = %q, want %q", got, want)
	}
	for index := range want {
		if got[index] != want[index] {
			t.Fatalf("rows = %q, want %q", got, want)
		}
	}
}

func TestReattachKeepsProseBelowAnEarlierCall(t *testing.T) {
	snapshot := saidThenCalled()
	snapshot.Draft = "and here is what it showed"
	snapshot.DraftSeq = 5
	snapshot.LiveTools[0].Seq = 1

	m := testModel()
	m.setConversation(snapshot)

	got := rolesAndBodies(m.messages)
	if got[1] != "ToolRunning#call-1" || got[2] != "Brood:and here is what it showed" {
		t.Fatalf("rows = %q", got)
	}
}

// After a reattach the draft no longer sits last, so a delta must still extend
// it in place instead of opening a second assistant row below the tool card.
func TestDeltaContinuesTheDraftAboveALiveCall(t *testing.T) {
	m := testModel()
	m.setConversation(saidThenCalled())

	m.onAssistantDelta(protocolMessage{Text: " Checking now."})

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("assistant rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "Let me check the actual state. Checking now." {
		t.Fatalf("draft not extended in place: %q", rolesAndBodies(m.messages))
	}
}

func TestReasoningDeltaContinuesAboveALiveCall(t *testing.T) {
	snapshot := saidThenCalled()
	snapshot.Draft = ""
	snapshot.Reasoning = "weighing"
	snapshot.ReasoningSeq = 0

	m := testModel()
	m.setConversation(snapshot)
	m.onReasoningDelta(protocolMessage{Text: " options"})

	if got := countRole(m.messages, "Reasoning"); got != 1 {
		t.Fatalf("reasoning rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "weighing options" {
		t.Fatalf("reasoning not extended in place: %q", rolesAndBodies(m.messages))
	}
}

// The final text must land in the row it streamed into, not be appended below
// the tool card as a second copy.
func TestCompletionReplacesTheDraftRowItStreamedInto(t *testing.T) {
	m := testModel()
	m.setConversation(saidThenCalled())

	m.onAssistantCompleted(protocolMessage{
		Message: &apiMessage{Role: "assistant", Text: "Let me check the actual state. Done."},
	})

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("assistant rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "Let me check the actual state. Done." {
		t.Fatalf("completion did not replace the streamed row: %q", rolesAndBodies(m.messages))
	}
}

// Live deltas used to open an untagged Brood row. After message.completed
// cleared any tag and a tool card became last, assistant.completed missed
// that row and appended a second copy of the same answer.
func TestCompletionDoesNotDuplicateProseSettledBeforeATool(t *testing.T) {
	m := testModel()
	m.messages = []message{{role: "You", body: "go"}}

	m.onAssistantDelta(protocolMessage{Text: "Let me check."})
	m.onMessageCompleted(protocolMessage{Text: "Let me check."})
	m.onToolStarted(protocolMessage{CallID: "c1", Tool: "elixir_repl", Code: "x"})
	m.onToolCompleted(protocolMessage{
		CallID: "c1", Tool: "elixir_repl", Code: "x", Status: "success", Output: "2",
	})
	m.onAssistantCompleted(protocolMessage{
		Message: &apiMessage{Role: "assistant", Text: "Let me check."},
	})

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("assistant rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "Let me check." {
		t.Fatalf("settled prose moved: %q", rolesAndBodies(m.messages))
	}
}

// A live-from-start draft must stay tagged so a tool card below it does not
// make assistant.completed append a second row.
func TestLiveDeltaCompletionReplacesDraftAboveATool(t *testing.T) {
	m := testModel()
	m.messages = []message{{role: "You", body: "go"}}

	m.onAssistantDelta(protocolMessage{Text: "Let me check."})
	m.onToolStarted(protocolMessage{CallID: "c1", Tool: "elixir_repl", Code: "x"})
	m.onAssistantCompleted(protocolMessage{
		Message: &apiMessage{Role: "assistant", Text: "Let me check. Done."},
	})

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("assistant rows = %d, want 1: %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "Let me check. Done." {
		t.Fatalf("completion did not replace the live draft: %q", rolesAndBodies(m.messages))
	}
}

// A settled turn's assistant row must not absorb the next turn's draft just
// because it was once tagged live.
func TestNextTurnOpensItsOwnDraftRow(t *testing.T) {
	m := testModel()
	m.setConversation(saidThenCalled())
	m.onAssistantCompleted(protocolMessage{
		Message: &apiMessage{Role: "assistant", Text: "first answer"},
	})

	m.onAssistantDelta(protocolMessage{Text: "second"})

	if got := countRole(m.messages, "Brood"); got != 2 {
		t.Fatalf("assistant rows = %d, want 2: %q", got, rolesAndBodies(m.messages))
	}
	if m.messages[1].body != "first answer" {
		t.Fatalf("settled answer was overwritten: %q", rolesAndBodies(m.messages))
	}
}

// The live path and a reattach must agree on the shape of a turn: prose,
// tool card, prose. Before message.completed was handled, the client kept
// appending later prose to the first row, so live showed one merged assistant
// message where the transcript held two.
func TestLiveStreamMatchesReattachedShape(t *testing.T) {
	live := testModel()
	live.messages = []message{{role: "You", body: "go"}}

	live.onAssistantDelta(protocolMessage{Text: "Let me check."})
	live.onMessageCompleted(protocolMessage{Text: "Let me check."})
	live.onToolStarted(protocolMessage{CallID: "c1", Tool: "elixir_repl", Code: "x"})
	live.onToolCompleted(protocolMessage{
		CallID: "c1", Tool: "elixir_repl", Code: "x", Status: "success", Output: "2",
	})
	live.onAssistantDelta(protocolMessage{Text: "Done."})

	if got := countRole(live.messages, "Brood"); got != 2 {
		t.Fatalf("assistant rows = %d, want 2: %q", got, rolesAndBodies(live.messages))
	}
	if live.messages[1].body != "Let me check." {
		t.Fatalf("committed prose was extended: %q", rolesAndBodies(live.messages))
	}
	if last := live.messages[len(live.messages)-1]; last.role != "Brood" || last.body != "Done." {
		t.Fatalf("second prose row missing: %q", rolesAndBodies(live.messages))
	}
}

// A payload with no sequence numbers (an older server) must not be reshuffled.
func TestMissingSequenceNumbersKeepArrivalOrder(t *testing.T) {
	snapshot := saidThenCalled()
	snapshot.DraftSeq = 0
	snapshot.LiveTools[0].Seq = 0

	m := testModel()
	m.setConversation(snapshot)

	got := rolesAndBodies(m.messages)
	if got[1] != "ToolRunning#call-1" || got[2] != "Brood:Let me check the actual state." {
		t.Fatalf("rows = %q", got)
	}
}
func TestNonDeltaToolStartedAdvancesIncomingTokensWithoutDoubleCountingStreamedTools(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.loading = true
	m.generationStarted = time.Now()

	// Non-delta tool start (Codex / Antigravity ReplBridge path) must advance incomingChars.
	code := "Brood.read(\"server/lib/brood/server/codex.ex\")"
	desc := "Read codex.ex"
	m.onToolStarted(protocolMessage{CallID: "bridge-1", Tool: "elixir_repl", Code: code, Description: desc})
	wantNonDelta := len([]rune(code)) + len([]rune(desc))
	if m.incomingChars != wantNonDelta {
		t.Fatalf("incomingChars after non-delta tool.started = %d, want %d", m.incomingChars, wantNonDelta)
	}

	// Streamed tool.call.delta followed by tool.started must not double-count the streamed code.
	m.incomingChars = 0
	m.onToolCallDelta(protocolMessage{CallID: "stream-1", Tool: "elixir_repl", Code: "IO.puts("})
	m.onToolCallDelta(protocolMessage{CallID: "stream-1", Tool: "elixir_repl", Code: ":ok)"})
	afterDeltas := m.incomingChars
	m.onToolStarted(protocolMessage{CallID: "stream-1", Tool: "elixir_repl", Code: "IO.puts(:ok)", Description: "Print ok"})
	if m.incomingChars != afterDeltas {
		t.Fatalf("streaming tool.started double-counted incomingChars: got %d, want %d", m.incomingChars, afterDeltas)
	}
}

func TestToolCompletedUpdatesLiveContextBarMidTurn(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.contextLimit = 272000
	m.contextUsed = 12000

	m.onToolStarted(protocolMessage{CallID: "c-live", Tool: "elixir_repl", Code: "1 + 1", Description: "Add"})

	used := 18500
	limit := 272000
	pct := 6.8
	m.onToolCompleted(protocolMessage{
		CallID:  "c-live",
		Tool:    "elixir_repl",
		Status:  "success",
		Output:  "2",
		Context: &contextAccountingPayload{Used: &used, Limit: &limit, UsedPct: &pct, Source: "measured"},
	})

	if m.contextUsed != 18500 || !m.contextUsedKnown || m.contextSource != "measured" {
		t.Fatalf("tool.completed did not update live context: used=%d known=%v source=%q", m.contextUsed, m.contextUsedKnown, m.contextSource)
	}
}
func TestLiveMetadataUpdatedPreservesOmittedPermissionSettings(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.allowOutsideWorkdir = true
	m.permissionMode = "allow_all"

	used := 42000
	limit := 272000
	pct := 15.4
	m.onMetadataUpdated(protocolMessage{
		Type:     "event",
		Event:    "metadata.updated",
		AgentID:  "agent-1",
		Metadata: &conversationPayload{Provider: "codex", Model: "gpt-6.3-astra", InputTokens: 42000},
		Context:  &contextAccountingPayload{Used: &used, Limit: &limit, UsedPct: &pct, Source: "measured"},
	})

	if !m.allowOutsideWorkdir {
		t.Fatalf("metadata.updated without allow_outside_workdir cleared allowOutsideWorkdir")
	}
	if m.permissionMode != "allow_all" {
		t.Fatalf("metadata.updated without permission_mode cleared permissionMode: got %q", m.permissionMode)
	}
	if m.contextUsed != 42000 {
		t.Fatalf("metadata.updated did not apply context: got %d", m.contextUsed)
	}
}

func TestCompletionOnlyToolAdvancesIncomingChars(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.loading = true
	m.generationStarted = time.Now()

	code := "Brood.sh(\"git status\")"
	desc := "Check git status"
	m.onToolCompleted(protocolMessage{
		CallID:      "orphan-1",
		Tool:        "elixir_repl",
		Code:        code,
		Description: desc,
		Status:      "success",
		Output:      "clean",
	})

	want := len([]rune(code)) + len([]rune(desc))
	if m.incomingChars != want {
		t.Fatalf("completion-only incomingChars = %d, want %d", m.incomingChars, want)
	}
}
