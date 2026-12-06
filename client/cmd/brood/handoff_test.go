package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestManualCompactCommandSendsOptionalFocusAndArmsCompacting(t *testing.T) {
	writer := &recordingWriter{}
	m := testModel()
	m.backend.stdin = writer
	m.loading = false
	m.activeAgentID = "source"
	m.displayedAgentID = "source"
	m.composer.SetValue("/compact preserve the release checklist")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.status != "Compacting…" || !got.activeCompacting() {
		t.Fatalf("compact command = status %q compacting=%t cmd=%v", got.status, got.activeCompacting(), cmd != nil)
	}
	batch := cmd()
	if msgs, ok := batch.(tea.BatchMsg); ok {
		for _, sub := range msgs {
			if sub != nil {
				sub()
			}
		}
	}
	request := writer.requested("conversation.compact")
	if !strings.Contains(request, `"agent_id":"source"`) || !strings.Contains(request, `"focus":"preserve the release checklist"`) {
		t.Fatalf("conversation.compact request = %q", request)
	}
}

func TestConversationCompactingReplacedAndSkippedLifecycle(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.contextLimit = 200_000

	m.applyProtocol(protocolMessage{
		Type:         "event",
		Event:        "conversation.compacting",
		AgentID:      "agent-1",
		BeforeTokens: 180_000,
	})
	if !m.activeCompacting() || m.status != "Compacting…" || m.compactBeforeTokens != 180_000 {
		t.Fatalf("after compacting: compacting=%t status=%q before=%d", m.activeCompacting(), m.status, m.compactBeforeTokens)
	}

	used := 20_000
	limit := 200_000
	pct := 10.0
	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "conversation.replaced",
		AgentID: "agent-1",
		Conversation: &conversationPayload{
			AgentID:      "agent-1",
			Status:       "idle",
			ContextLimit: limit,
			InputTokens:  used,
			Context:      &contextAccountingPayload{Used: &used, Limit: &limit, UsedPct: &pct, Source: "estimated"},
			Messages: []apiMessage{
				{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\nSummary body"},
				{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 90% → 10% · summarized 12 messages"},
			},
		},
	})
	if m.activeCompacting() {
		t.Fatal("compacting flag did not clear after conversation.replaced")
	}
	if !strings.Contains(m.status, "90% → 10%") {
		t.Fatalf("post-compact status = %q", m.status)
	}
	m.width, m.height = 90, 24
	m.resize()
	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "▸ Context compacted · 90% → 10% · summarized 12 messages") {
		t.Fatalf("post-compact view missing collapsed marker:\n%s", view)
	}
	if strings.Contains(view, "Summary body") {
		t.Fatalf("post-compact view leaked summary body:\n%s", view)
	}

	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "conversation.compacting",
		AgentID: "agent-1",
	})
	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "conversation.compact_skipped",
		AgentID: "agent-1",
		Reason:  "summarizer failed: HTTP 503",
	})
	if m.activeCompacting() {
		t.Fatal("compacting flag did not clear after conversation.compact_skipped")
	}
	if !strings.Contains(m.status, "HTTP 503") {
		t.Fatalf("compact_skipped status = %q", m.status)
	}
}

func TestRejectedCompactReplyClearsCompactingFlag(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.startCompacting("agent-1")
	m.backend.pending = map[string]requestContext{"req-1": {method: "conversation.compact", agentID: "agent-1"}}

	raw, _ := json.Marshal(map[string]string{"error": "nothing to compact yet"})
	m.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     "req-1",
		Result: raw,
	})
	if m.activeCompacting() {
		t.Fatal("rejected compact reply left compacting armed")
	}
	if m.status != "nothing to compact yet" {
		t.Fatalf("rejected compact status = %q", m.status)
	}
}

func TestHandoffRequestedRejectsForeignSource(t *testing.T) {
	m := model{activeAgentID: "active", status: "Connected"}
	m.applyProtocol(protocolMessage{Type: "event", Event: "handoff.requested", AgentID: "background", TargetAgentID: "target", Token: "secret", CountdownSeconds: 5})
	if m.handoffToken != "" || m.status != "Connected" {
		t.Fatalf("foreign handoff changed model: token=%q status=%q", m.handoffToken, m.status)
	}
}

func TestHandoffCommittedRedirectsWhenRequestEventWasMissed(t *testing.T) {
	m := model{activeAgentID: "source", status: "Connected"}
	m.applyProtocol(protocolMessage{
		Type:          "event",
		Event:         "handoff.committed",
		AgentID:       "source",
		TargetAgentID: "target",
		Token:         "server-token",
	})

	if m.redirectAgentID != "target" || m.status != "Switching agent…" {
		t.Fatalf("committed fallback did not redirect: target=%q status=%q", m.redirectAgentID, m.status)
	}
}

func TestHandoffCommittedRejectsForeignSource(t *testing.T) {
	m := model{activeAgentID: "active", status: "Connected"}
	m.applyProtocol(protocolMessage{
		Type:          "event",
		Event:         "handoff.committed",
		AgentID:       "background",
		TargetAgentID: "target",
		Token:         "server-token",
	})

	if m.redirectAgentID != "" || m.status != "Connected" {
		t.Fatalf("foreign completion changed model: target=%q status=%q", m.redirectAgentID, m.status)
	}
}

func TestHandoffEscapeCancelsToken(t *testing.T) {
	writer := &recordingWriter{}
	backend := &backend{stdin: writer, pending: make(map[string]requestContext)}
	m := model{backend: backend, activeAgentID: "source", handoffToken: "tok", handoffTargetAgentID: "target"}
	next, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEsc})
	if !consumed || cmd == nil || next.handoffToken != "" {
		t.Fatalf("escape did not clear and consume handoff")
	}
	cmd()
	written := strings.Join(writer.lines, "\n")
	if !strings.Contains(written, `"method":"conversation.handoff.cancel"`) || !strings.Contains(written, `"token":"tok"`) {
		t.Fatalf("cancel request = %s", written)
	}
}

func TestHandoffExpiryCommitsOnce(t *testing.T) {
	writer := &recordingWriter{}
	backend := &backend{stdin: writer, pending: make(map[string]requestContext)}
	deadline := time.Now()
	m := model{backend: backend, handoffToken: "tok", handoffTargetAgentID: "target", handoffDeadline: deadline}
	next, cmd := m.handleHandoffTick(handoffTickMsg{token: "tok", at: deadline})
	if cmd == nil || !next.handoffCommitSent {
		t.Fatal("expiry did not schedule commit")
	}
	cmd()
	if !strings.Contains(strings.Join(writer.lines, "\n"), `"method":"conversation.handoff.commit"`) {
		t.Fatalf("commit request = %s", strings.Join(writer.lines, "\n"))
	}
	if _, again := next.handleHandoffTick(handoffTickMsg{token: "tok", at: deadline.Add(time.Second)}); again != nil {
		t.Fatal("expiry committed twice")
	}
}

func TestConversationReplacedResetsHistoryOmittedAndInlineFrontier(t *testing.T) {
	m := testModel()
	m.loading = false
	m.inline = true
	m.inlineBannerPrinted = true
	m.committedThrough = 4
	m.historyOmitted = 608
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.width, m.height = 90, 24
	m.messages = []message{{role: "You", body: "old turn"}}
	m.resize()

	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "conversation.replaced",
		AgentID: "agent-1",
		Conversation: &conversationPayload{
			AgentID:        "agent-1",
			Status:         "idle",
			HistoryOmitted: 0,
			Messages: []apiMessage{
				{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\nHidden blob"},
				{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 71% → 1% · summarized 658 messages"},
			},
		},
	})

	if m.historyOmitted != 0 {
		t.Fatalf("historyOmitted = %d, want 0 after compaction replacement", m.historyOmitted)
	}
	if m.committedThrough != 0 || !m.inlinePendingSeparator {
		t.Fatalf("inline frontier not reset: committed=%d separator=%t", m.committedThrough, m.inlinePendingSeparator)
	}
	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "▸ Context compacted · 71% → 1% · summarized 658 messages") || strings.Contains(view, "Hidden blob") {
		t.Fatalf("compacted view = %q", view)
	}

	// Verify what inline mode actually prints when entries spill into scrollback:
	// the pending separator is consumed and only the collapsed compaction row is
	// emitted, never the summary blob.
	m.messages = append(m.messages, inlineChat(8)...)
	m.refreshConversation()
	blocks := inlineFlushBlocks(&m)
	if m.inlinePendingSeparator {
		t.Fatal("inlineFlush did not emit the replacement separator")
	}
	if len(blocks) == 0 {
		t.Fatal("inlineFlush did not spill compacted head into scrollback")
	}
	first := xansi.Strip(blocks[0])
	if !strings.Contains(first, "▸ Context compacted · 71% → 1% · summarized 658 messages") {
		t.Fatalf("first inline scrollback block = %q", first)
	}
	printed := xansi.Strip(strings.Join(blocks, "\n"))
	if strings.Contains(printed, "Hidden blob") {
		t.Fatalf("inline scrollback leaked compaction summary blob:\n%s", printed)
	}
}
