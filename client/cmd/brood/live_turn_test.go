package main

import (
	"strings"
	"testing"
	"time"

	xansi "github.com/charmbracelet/x/ansi"
)

func countRole(entries []message, role string) int {
	count := 0
	for _, entry := range entries {
		if entry.role == role {
			count++
		}
	}
	return count
}

func findTool(entries []message, callID string) (message, bool) {
	for _, entry := range entries {
		if entry.toolID == callID {
			return entry, true
		}
	}
	return message{}, false
}

func runningSnapshot(agentID string) conversationPayload {
	return conversationPayload{
		AgentID:  agentID,
		Status:   "running",
		Messages: []apiMessage{{Role: "user", Text: "do the thing"}},
	}
}

func TestSnapshotRehydratesLiveTurnState(t *testing.T) {
	snapshot := runningSnapshot("agent-1")
	snapshot.Reasoning = "**Weighing the options** carefully"
	snapshot.Draft = "Here is what I found"
	snapshot.LiveTools = []liveToolPayload{
		{CallID: "call-1", Tool: "elixir_repl", Description: "Listing files", Code: "File.ls!()", Output: "partial", Status: "running"},
		{CallID: "call-2", Tool: "elixir_repl", Code: "File.read", Status: "pending"},
	}

	m := testModel()
	m.setConversation(snapshot)

	running, ok := findTool(m.messages, "call-1")
	if !ok || running.role != "ToolRunning" || running.body != "partial" || running.code != "File.ls!()" {
		t.Fatalf("running tool not rehydrated: %#v", running)
	}
	if running.toolDescription != "Listing files" {
		t.Fatalf("description = %q", running.toolDescription)
	}
	pending, ok := findTool(m.messages, "call-2")
	if !ok || pending.role != "ToolStreaming" || pending.code != "File.read" {
		t.Fatalf("pending tool not rehydrated: %#v", pending)
	}
	if countRole(m.messages, "Reasoning") != 1 || countRole(m.messages, "Brood") != 1 {
		t.Fatalf("reasoning/draft rows = %#v", m.messages)
	}
	last := m.messages[len(m.messages)-1]
	if last.role != "Brood" || last.body != "Here is what I found" {
		t.Fatalf("draft must be the streaming tail, got %#v", last)
	}
	if !m.loading || !m.receiving || !m.reasoning {
		t.Fatalf("live indicators = loading:%t receiving:%t reasoning:%t", m.loading, m.receiving, m.reasoning)
	}
	if !strings.Contains(m.toolActivity, "elixir_repl") {
		t.Fatalf("toolActivity = %q", m.toolActivity)
	}
	if m.currentThought == "" {
		t.Fatalf("currentThought should be restored from buffered reasoning")
	}
}

func TestSettledSnapshotCarriesNoLiveTurnRows(t *testing.T) {
	m := testModel()
	m.receiving, m.reasoning, m.toolActivity, m.currentThought = true, true, "running elixir_repl", "old"
	m.setConversation(conversationPayload{
		AgentID:  "agent-1",
		Status:   "idle",
		Messages: []apiMessage{{Role: "user", Text: "hi"}, {Role: "assistant", Text: "done"}},
	})

	if len(m.messages) != 2 {
		t.Fatalf("settled snapshot rows = %#v", m.messages)
	}
	if m.receiving || m.reasoning || m.toolActivity != "" || m.currentThought != "" {
		t.Fatalf("settled snapshot left live indicators: %t %t %q %q", m.receiving, m.reasoning, m.toolActivity, m.currentThought)
	}
}

func TestStreamEventsContinueRehydratedLiveTurnWithoutDuplicates(t *testing.T) {
	snapshot := runningSnapshot("agent-1")
	snapshot.Draft = "Here is"
	snapshot.LiveTools = []liveToolPayload{
		{CallID: "call-1", Tool: "elixir_repl", Code: "IO.puts(1)", Output: "part", Status: "running"},
		{CallID: "call-2", Tool: "elixir_repl", Code: "IO.pu", Status: "pending"},
	}

	m := testModel()
	m.setConversation(snapshot)
	before := len(m.messages)

	m.onToolOutput(protocolMessage{CallID: "call-1", Text: "ial output"})
	m.onToolCallDelta(protocolMessage{CallID: "call-2", Tool: "elixir_repl", Code: "ts(2)"})
	m.onAssistantDelta(protocolMessage{Text: " what I found"})

	if len(m.messages) != before {
		t.Fatalf("continuation appended duplicate rows: %#v", m.messages)
	}
	if entry, _ := findTool(m.messages, "call-1"); entry.body != "partial output" {
		t.Fatalf("tool output = %q", entry.body)
	}
	if entry, _ := findTool(m.messages, "call-2"); entry.code != "IO.puts(2)" {
		t.Fatalf("tool code = %q", entry.code)
	}
	if last := m.messages[len(m.messages)-1]; last.role != "Brood" || last.body != "Here is what I found" {
		t.Fatalf("assistant delta did not continue the draft: %#v", last)
	}

	m.onToolStarted(protocolMessage{CallID: "call-2", Tool: "elixir_repl", Code: "IO.puts(2)", Description: "Printing"})
	m.onToolCompleted(protocolMessage{CallID: "call-1", Tool: "elixir_repl", Status: "success", Output: "partial output", Code: "IO.puts(1)"})
	if len(m.messages) != before {
		t.Fatalf("lifecycle events duplicated rehydrated cards: %#v", m.messages)
	}
	if entry, _ := findTool(m.messages, "call-1"); entry.role != "ToolSuccess" {
		t.Fatalf("completed card role = %q", entry.role)
	}
	if entry, _ := findTool(m.messages, "call-2"); entry.role != "ToolRunning" {
		t.Fatalf("started card role = %q", entry.role)
	}
}

func TestReasoningDeltaContinuesRestoredReasoningBuffer(t *testing.T) {
	snapshot := runningSnapshot("agent-1")
	snapshot.Reasoning = "first I"

	m := testModel()
	m.setConversation(snapshot)
	m.onReasoningDelta(protocolMessage{Text: " check the tests"})

	if countRole(m.messages, "Reasoning") != 1 {
		t.Fatalf("reasoning rows = %#v", m.messages)
	}
	if last := m.messages[len(m.messages)-1]; last.body != "first I check the tests" {
		t.Fatalf("reasoning body = %q", last.body)
	}
}

func TestRepeatedSnapshotsReconcileLiveToolsInPlace(t *testing.T) {
	first := runningSnapshot("agent-1")
	first.LiveTools = []liveToolPayload{{CallID: "call-1", Tool: "elixir_repl", Code: "IO.pu", Status: "pending"}}

	m := testModel()
	m.setConversation(first)
	if got := countRole(m.messages, "ToolStreaming"); got != 1 {
		t.Fatalf("initial streaming cards = %d", got)
	}

	second := runningSnapshot("agent-1")
	second.LiveTools = []liveToolPayload{{CallID: "call-1", Tool: "elixir_repl", Code: "IO.puts(1)", Output: "hi", Status: "running"}}
	m.setConversation(second)

	if got := countRole(m.messages, "ToolStreaming") + countRole(m.messages, "ToolRunning"); got != 1 {
		t.Fatalf("snapshot re-apply duplicated live tool cards: %#v", m.messages)
	}
	entry, _ := findTool(m.messages, "call-1")
	if entry.role != "ToolRunning" || entry.code != "IO.puts(1)" || entry.body != "hi" {
		t.Fatalf("live tool not advanced by newer snapshot: %#v", entry)
	}

	// A snapshot that lags the event stream must not truncate what the user
	// already watched arrive.
	m.onToolOutput(protocolMessage{CallID: "call-1", Text: " there"})
	m.setConversation(second)
	entry, _ = findTool(m.messages, "call-1")
	if entry.role != "ToolRunning" || entry.body != "hi there" {
		t.Fatalf("stale snapshot regressed live tool: %#v", entry)
	}
}

func TestStaleSnapshotDoesNotShortenStreamedDraft(t *testing.T) {
	snapshot := runningSnapshot("agent-1")
	snapshot.Draft = "Here is"

	m := testModel()
	m.setConversation(snapshot)
	m.onAssistantDelta(protocolMessage{Text: " more"})
	m.setConversation(snapshot)

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("draft rows = %d in %#v", got, m.messages)
	}
	if last := m.messages[len(m.messages)-1]; last.body != "Here is more" {
		t.Fatalf("draft body = %q", last.body)
	}
}

func TestContextBarSurvivesLeavingAndReturningToARunningConversation(t *testing.T) {
	started := time.Now().Add(-4 * time.Minute).UTC().Format(time.RFC3339)
	running := conversationPayload{
		AgentID:      "agent-a",
		Status:       "running",
		RunStartedAt: started,
		ContextLimit: 272_000,
		InputTokens:  41_000,
		Messages:     []apiMessage{{Role: "user", Text: "go"}},
		Draft:        "working on it",
	}

	m := testModel()
	m.agents = []agentSummary{{ID: "agent-a", Status: "running"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(running)
	if m.inputTokens != 41_000 || m.contextLimit != 272_000 {
		t.Fatalf("initial context bar = %d/%d", m.inputTokens, m.contextLimit)
	}
	elapsed := time.Since(m.generationStarted)

	away, _ := m.openAgent(1)
	away.setConversation(conversationPayload{AgentID: "agent-b", Status: "idle"})
	if away.inputTokens != 0 || !away.generationStarted.IsZero() {
		t.Fatalf("idle conversation kept the other run's context: %d %v", away.inputTokens, away.generationStarted)
	}

	back, _ := away.openAgent(0)
	if back.inputTokens != 41_000 || back.contextLimit != 272_000 {
		t.Fatalf("context bar lost on return: %d/%d", back.inputTokens, back.contextLimit)
	}
	if !back.loading {
		t.Fatal("returning to a running conversation should show it running")
	}
	if got := time.Since(back.generationStarted); got < elapsed {
		t.Fatalf("run duration restarted on return: %s < %s", got, elapsed)
	}
	if last := back.messages[len(back.messages)-1]; last.role != "Brood" || last.body != "working on it" {
		t.Fatalf("cached snapshot lost the live draft: %#v", back.messages)
	}
}

func TestSwitchingBetweenRunningAgentsUsesEachRunStart(t *testing.T) {
	firstStarted := time.Now().Add(-8 * time.Minute).UTC().Truncate(time.Second)
	secondStarted := time.Now().Add(-90 * time.Second).UTC().Truncate(time.Second)

	m := testModel()
	m.setConversation(conversationPayload{
		AgentID:      "agent-a",
		Status:       "running",
		RunStartedAt: firstStarted.Format(time.RFC3339),
	})
	m.setConversation(conversationPayload{
		AgentID:      "agent-b",
		Status:       "running",
		RunStartedAt: secondStarted.Format(time.RFC3339),
	})

	if !m.generationStarted.Equal(secondStarted.Local()) {
		t.Fatalf("generation start = %s, want second agent start %s", m.generationStarted, secondStarted.Local())
	}
}

func TestReattachedRunningConversationRendersLiveTurn(t *testing.T) {
	snapshot := runningSnapshot("agent-1")
	snapshot.Draft = "streamed answer so far"
	snapshot.LiveTools = []liveToolPayload{{CallID: "call-1", Tool: "elixir_repl", Description: "Listing files", Code: "File.ls!()", Status: "running"}}

	m := testModel()
	m.width, m.height = 100, 30
	m.resize()
	m.openPendingAgent("agent-1", "Loading agent…")
	m.setConversation(snapshot)

	view := xansi.Strip(m.View())
	if !strings.Contains(view, "Listing files") {
		t.Fatalf("in-flight tool call missing from reattached view: %q", view)
	}
	if !strings.Contains(view, "streamed answer so far") {
		t.Fatalf("streamed draft missing from reattached view: %q", view)
	}
	if m.retrieving {
		t.Fatal("snapshot should end retrieval")
	}
}

// A mid-turn snapshot can carry a new stored message beneath rows the screen
// is holding for the in-flight turn. The history must land above the live tail
// without overwriting or duplicating it.
func TestSnapshotGrowsHistoryBeneathLiveTurnRows(t *testing.T) {
	first := runningSnapshot("agent-1")
	first.LiveTools = []liveToolPayload{{CallID: "call-1", Tool: "elixir_repl", Code: "IO.puts(1)", Status: "running"}}

	m := testModel()
	m.setConversation(first)

	second := runningSnapshot("agent-1")
	second.Messages = append(second.Messages, apiMessage{Role: "assistant", Text: "interim answer"})
	second.LiveTools = first.LiveTools
	m.setConversation(second)

	if got := countRole(m.messages, "Brood"); got != 1 {
		t.Fatalf("stored assistant rows = %d in %#v", got, m.messages)
	}
	entry, ok := findTool(m.messages, "call-1")
	if !ok || entry.role != "ToolRunning" || entry.code != "IO.puts(1)" {
		t.Fatalf("live tool card clobbered by new history: %#v", m.messages)
	}
	if last := m.messages[len(m.messages)-1]; last.toolID != "call-1" {
		t.Fatalf("live tail should stay below stored history: %#v", m.messages)
	}
}
