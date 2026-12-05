package main

import (
	"encoding/json"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

// Recalling a sent message with ↑ is reading, not drafting. Switching agents
// snapshots the live composer as that conversation's draft, so an unmodified
// recalled entry used to be stored as a draft and handed back on re-entry —
// the user saw a "draft" they had already sent.
func TestRecalledHistoryEntryIsNotSavedAsAConversationDraft(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.messages = []message{{role: "You", body: "already sent this"}}
	m.syncUserHistory()

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(model)
	if m.composer.Value() != "already sent this" {
		t.Fatalf("up did not recall the sent message: %q", m.composer.Value())
	}

	m.saveAgentDraft()
	if draft, ok := m.conversationDrafts["agent-1"]; ok {
		t.Fatalf("a recalled history entry was stored as a draft: %q", draft)
	}
}

// The pre-navigation draft is what belongs to the conversation: recall, then
// leave, and the text the user was actually writing must come back.
func TestSwitchingAwayMidRecallKeepsTheRealDraft(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.messages = []message{{role: "You", body: "already sent this"}}
	m.syncUserHistory()
	m.composer.SetValue("what I was really writing")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(model)
	m.saveAgentDraft()

	if got := m.conversationDrafts["agent-1"]; got != "what I was really writing" {
		t.Fatalf("saved draft = %q, want the pre-recall draft", got)
	}
}

// Sending owns the draft slot: once the text is on its way to the server it is
// no longer a draft, so a stale saved copy must not resurface on re-entry.
func TestSendingClearsAnyStoredDraftForThatConversation(t *testing.T) {
	m, _ := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.conversationDrafts = map[string]string{"agent-1": "stale copy"}
	m.composer.SetValue("the real send")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(model)
	runCmd(cmd)

	if draft, ok := m.conversationDrafts["agent-1"]; ok {
		t.Fatalf("sending left a stored draft behind: %q", draft)
	}
}

// conversation.unqueue is a round trip. The user keeps typing while it is in
// flight, and the reply used to overwrite the composer wholesale — the draft
// "randomly" became a message from the queue.
func TestUnqueueReplyDoesNotClobberTypingThatStartedWhileItWasInFlight(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "recall me"}}
	// ↑ fired on an empty composer; the user then started a new thought.
	m.composer.SetValue("a brand new thought")

	result, _ := json.Marshal(map[string]any{"text": "recall me", "queue_count": 0, "index": 0})
	m.applyResponse(protocolMessage{Result: result},
		requestContext{method: "conversation.unqueue", agentID: "agent-1"})

	if got := m.composer.Value(); got != "a brand new thought" {
		t.Fatalf("in-flight unqueue reply replaced live typing with %q", got)
	}
	// The row still left the queue: reconciliation is not conditional on the
	// composer, only the composer hand-back is.
	if len(m.queuedInbox) != 0 {
		t.Fatalf("queue not reconciled: %#v", m.queuedInbox)
	}
}

// A reply for the conversation the user has since left must never reach the
// composer of the one now open.
func TestUnqueueReplyForAnotherAgentIsIgnored(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-2"

	result, _ := json.Marshal(map[string]any{"text": "belongs to agent-1", "queue_count": 0, "index": 0})
	m.applyResponse(protocolMessage{Result: result},
		requestContext{method: "conversation.unqueue", agentID: "agent-1"})

	if got := m.composer.Value(); got != "" {
		t.Fatalf("another agent's queued message landed in the composer: %q", got)
	}
}

// The pointer must not survive an edit. Recall, then type something new: the
// next ↑ has to start a fresh walk from the newest entry, and ↓ has to bring
// back what was just typed rather than a snapshot from the earlier walk. This
// is the "I was typing and the composer randomly became an older message" bug:
// the stale pointer stepped past the newest entry and the stale historyDraft
// made the typed text unrecoverable.
func TestTypingAfterARecallRestartsTheHistoryWalk(t *testing.T) {
	m := testModel()
	m.loading = false
	m.messages = []message{
		{role: "You", body: "oldest"},
		{role: "You", body: "middle"},
		{role: "You", body: "newest"},
	}
	m.syncUserHistory()

	// Walk back twice, landing on "middle".
	for i := 0; i < 2; i++ {
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
		m = updated.(model)
	}
	if m.composer.Value() != "middle" {
		t.Fatalf("walk landed on %q, want middle", m.composer.Value())
	}

	// Abandon the walk and type a fresh message.
	m.composer.SetValue("")
	for _, r := range "a fresh thought" {
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}})
		m = updated.(model)
	}
	if m.composer.Value() != "a fresh thought" {
		t.Fatalf("typed draft = %q", m.composer.Value())
	}

	// A fresh walk starts at the newest entry, not wherever the old one stopped.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(model)
	if m.composer.Value() != "newest" {
		t.Fatalf("stale pointer drifted: ↑ recalled %q, want newest", m.composer.Value())
	}

	// And coming back down returns the draft that was displaced.
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyDown})
	m = updated.(model)
	if m.composer.Value() != "a fresh thought" {
		t.Fatalf("↓ restored %q, want the typed draft back", m.composer.Value())
	}
}

// The blank terminal has no agent id, so the "same agent" comparison must not
// be waived there: a pop in flight for a real conversation would otherwise land
// its already-sent text in the blank composer, and the next send would create a
// new agent and deliver it there.
func TestUnqueueReplyDoesNotLeakIntoTheBlankTerminal(t *testing.T) {
	m := testModel()
	m.activeAgentID = ""

	result, _ := json.Marshal(map[string]any{"text": "already queued to agent-1", "queue_count": 0, "index": 0})
	m.applyResponse(protocolMessage{Result: result},
		requestContext{method: "conversation.unqueue", agentID: "agent-1"})

	if got := m.composer.Value(); got != "" {
		t.Fatalf("blank terminal composer = %q, want empty", got)
	}
}

// Archiving or deleting the open conversation clears displayedAgentID and moves
// activeAgentID to a fallback without touching the composer. Whatever is in the
// composer belonged to the conversation that is gone, so it must not be filed
// as the fallback conversation's draft.
func TestDraftIsNotAttributedToTheFallbackAfterTheOpenAgentDisappears(t *testing.T) {
	m := testModel()
	m.composer.SetValue("text typed for the agent that is gone")
	m.displayedAgentID = ""
	m.activeAgentID = "agent-b"

	m.saveAgentDraft()

	if draft, ok := m.conversationDrafts["agent-b"]; ok {
		t.Fatalf("draft misattributed to the fallback conversation: %q", draft)
	}
}
