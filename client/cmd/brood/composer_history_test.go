package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

// The composer recalls user-authored messages, never agent or peer traffic.
func TestUserHistoryStoreHoldsOnlyMessagesTheUserSent(t *testing.T) {
	m := testModel()
	m.messages = []message{
		{role: "You", body: "first thing I typed"},
		{role: "Brood", body: "an agent reply"},
		{role: "Peer", body: "[from: peer-1]\n\ndo the thing"},
		{role: "You", body: "second thing I typed"},
	}
	m.syncUserHistory()

	want := []string{"first thing I typed", "second thing I typed"}
	if strings.Join(m.userHistory, "|") != strings.Join(want, "|") {
		t.Fatalf("user history = %q, want %q", m.userHistory, want)
	}
}

func TestSnapshotRebuildKeepsLocalSendsExactlyOnce(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("just sent")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(model)

	m.setConversation(conversationPayload{
		AgentID: "agent-1",
		Messages: []apiMessage{
			{Role: "user", Text: "from an earlier session"},
			{Role: "user", Text: "## Compacted conversation summary\n\nold context", Kind: "summary"},
			{Role: "assistant", Text: "a reply"},
		},
	})

	want := []string{"from an earlier session", "just sent"}
	if strings.Join(m.userHistory, "|") != strings.Join(want, "|") {
		t.Fatalf("history after snapshot = %q, want %q", m.userHistory, want)
	}

	// The same snapshot arriving again must not duplicate the local send.
	m.setConversation(conversationPayload{
		AgentID: "agent-1",
		Messages: []apiMessage{
			{Role: "user", Text: "from an earlier session"},
			{Role: "assistant", Text: "a reply"},
			{Role: "user", Text: "just sent"},
		},
	})
	want = []string{"from an earlier session", "just sent"}
	if strings.Join(m.userHistory, "|") != strings.Join(want, "|") {
		t.Fatalf("history after durable send = %q, want %q", m.userHistory, want)
	}
}

// The kind tag must survive the protocol boundary, or the client is back to
// guessing which "user" rows a user actually typed.
func TestSummaryKindDecodesFromTheWire(t *testing.T) {
	var decoded apiMessage
	if err := json.Unmarshal([]byte(`{"role":"user","text":"summary body","kind":"summary"}`), &decoded); err != nil {
		t.Fatalf("decode: %v", err)
	}
	rows := fromAPI([]apiMessage{decoded})
	if len(rows) != 1 || rows[0].kind != "summary" {
		t.Fatalf("kind lost in translation: %#v", rows)
	}
	if userAuthored(rows[0]) {
		t.Fatal("a summary row must not count as user-authored")
	}
}

// Switching agents must not carry one conversation's history into another.
func TestOpeningAnotherAgentClearsHistoryStore(t *testing.T) {
	m := testModel()
	m.messages = []message{{role: "You", body: "agent one message"}}
	m.syncUserHistory()

	m.openPendingAgent("agent-2", "Loading…")
	if len(m.userHistory) != 0 || len(m.localUserSends) != 0 {
		t.Fatalf("history leaked across agents: %q / %q", m.userHistory, m.localUserSends)
	}
}

// Arrows edit the draft first: inside a multi-line message ↑/↓ move the cursor
// between lines, and only reach history from the first/last line. Without this
// a long draft was impossible to move around in — one ↑ replaced it wholesale.
func TestArrowsMoveThroughMultilineDraftBeforeReachingHistory(t *testing.T) {
	m := testModel()
	m.loading = false
	m.userHistory = []string{"older message"}
	m.composer.SetValue("line one\nline two\nline three")
	m.composer.CursorEnd()
	m.syncComposerHeight()

	// ↑ from the last line walks up the draft rather than recalling history.
	for step, wantLine := range []int{1, 0} {
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
		m = updated.(model)
		if m.composer.Value() != "line one\nline two\nline three" {
			t.Fatalf("step %d replaced the draft with %q", step, m.composer.Value())
		}
		if m.composer.Line() != wantLine {
			t.Fatalf("step %d cursor line = %d, want %d", step, m.composer.Line(), wantLine)
		}
	}

	// Only from the first line does ↑ enter history, keeping the draft to restore.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(model)
	if m.composer.Value() != "older message" {
		t.Fatalf("up on the first line should recall history, got %q", m.composer.Value())
	}

	// ↓ returns the draft, and then moves down its lines instead of leaving it.
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyDown})
	m = updated.(model)
	if m.composer.Value() != "line one\nline two\nline three" {
		t.Fatalf("down should restore the draft, got %q", m.composer.Value())
	}
	m.composer.SetCursor(0)
	for m.composer.Line() > 0 {
		m.composer.CursorUp()
	}
	for step, wantLine := range []int{1, 2} {
		updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyDown})
		m = updated.(model)
		if m.composer.Value() != "line one\nline two\nline three" {
			t.Fatalf("down step %d replaced the draft with %q", step, m.composer.Value())
		}
		if m.composer.Line() != wantLine {
			t.Fatalf("down step %d cursor line = %d, want %d", step, m.composer.Line(), wantLine)
		}
	}
}
