package main

import (
	"fmt"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestCompactDuringRun(t *testing.T) {
	for _, end := range []string{"assistant.cancelled", "assistant.failed"} {
		t.Run(end, func(t *testing.T) {
			writer := &recordingWriter{}
			m := testModel()
			m.backend.stdin = writer
			m.loading = true
			m.generationStarted = time.Now()
			m.activeAgentID = "a"
			m.displayedAgentID = "a"
			m.composer.SetValue("/compact keep notes")
			updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
			got := updated.(model)
			if cmd == nil || got.activeCompacting() || !got.isGenerating() {
				t.Fatalf("deferred command: %s", got.status)
			}
			if batch, ok := cmd().(tea.BatchMsg); ok {
				for _, sub := range batch {
					if sub != nil {
						sub()
					}
				}
			}
			if req := writer.requested("conversation.compact"); !strings.Contains(req, `"focus":"keep notes"`) {
				t.Fatalf("request %q, status %q", req, got.status)
			}
			got.applyProtocol(protocolMessage{Type: "event", Event: "conversation.compacting", AgentID: "a"})
			if !got.activeCompacting() {
				t.Fatal("missing boundary spinner")
			}
			got.applyProtocol(protocolMessage{Type: "event", Event: end, AgentID: "a"})
			// The deferred request's running snapshot can arrive after cancellation.
			got.backend.pending = map[string]requestContext{"late": {method: "conversation.compact", agentID: "a"}}
			got.applyProtocol(protocolMessage{Type: "response", ID: "late",
				Result: []byte(`{"conversation":{"agent_id":"a","status":"running"}}`)})
			if got.activeCompacting() || got.isGenerating() {
				t.Fatal("spinner left active")
			}
		})
	}
}

func compactRows() []apiMessage {
	return []apiMessage{
		{Role: "user", Text: "original question"},
		{Role: "user", Kind: "summary", Text: "hidden first"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · summarized 3 messages"},
		{Role: "assistant", Text: "middle reply"},
		{Role: "user", Kind: "summary", Text: "hidden second"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · summarized 7 messages"},
		{Role: "user", Text: "recent question"},
	}
}

func TestCompactScrollback(t *testing.T) {
	rows := compactRows()
	for _, mode := range []string{"replace", "reload"} {
		t.Run(mode, func(t *testing.T) {
			m := testModel()
			m.loading = false
			m.activeAgentID = "a"
			m.width, m.height = 100, 50
			m.resize()
			if mode == "replace" {
				m.setConversation(conversationPayload{AgentID: "a", Messages: rows[:4]})
				m.applyProtocol(protocolMessage{Type: "event", Event: "conversation.replaced", AgentID: "a", Conversation: &conversationPayload{AgentID: "a", Messages: rows}})
			} else {
				// The newest page begins with the marker, not its summary.
				m.setConversation(conversationPayload{AgentID: "a", Messages: rows[5:], HistoryOmitted: 5, HistoryTotal: len(rows), HasMore: true})
				if countPersistent(m.messages) != 2 {
					t.Fatal("incorrect older-page cursor")
				}
				m.prependConversationHistory(conversationPayload{AgentID: "a", Messages: rows[:5], HistoryTotal: len(rows)})
			}
			m.applyProtocol(protocolMessage{Type: "event", Event: "message.created", AgentID: "a", Message: &apiMessage{Role: "user", Text: "later question"}})
			view := xansi.Strip(m.conversation.View())
			if strings.Contains(view, "hidden") || strings.Count(view, "▸ Context compacted") != 2 || countPersistent(m.messages) != len(rows)+1 {
				t.Fatalf("incorrect boundaries: %s", view)
			}
			rest := view
			for _, want := range []string{"original question", "summarized 3", "middle reply", "summarized 7", "recent question", "later question"} {
				var ok bool
				_, rest, ok = strings.Cut(rest, want)
				if !ok {
					t.Fatalf("missing or misplaced %q: %s", want, view)
				}
			}
		})
	}
}

func TestNewestGetAcrossReplacement(t *testing.T) {
	m := testModel()
	m.activeAgentID = "a"
	m.backend.pending = map[string]requestContext{"latest": {method: "conversation.get", agentID: "a"}}
	rows := compactRows()[:6]
	m.applyProtocol(protocolMessage{Type: "event", Event: "conversation.replaced", AgentID: "a",
		Conversation: &conversationPayload{AgentID: "a", Messages: rows, HistoryTotal: len(rows)}})
	m.applyProtocol(protocolMessage{Type: "event", Event: "run.started", AgentID: "a"})
	started := m.generationStarted
	m.applyProtocol(protocolMessage{Type: "response", ID: "latest",
		Result: []byte(`{"conversation":{"agent_id":"a","status":"compacting","history_total":4,"history_omitted":3,"messages":[{"role":"assistant","text":"middle reply"}]}}`)})
	if got := countPersistent(m.messages); got != len(rows) || m.activeCompacting() || !m.isGenerating() || !started.Equal(m.generationStarted) {
		t.Fatalf("stale snapshot won: rows=%d, compacting=%t, generating=%t", got, m.activeCompacting(), m.isGenerating())
	}
}

func TestOlderGetAcrossReplacement(t *testing.T) {
	for _, omitted := range []int{0, 1, 2, 3} {
		t.Run(fmt.Sprint(omitted), func(t *testing.T) {
			m := testModel()
			m.activeAgentID = "a"
			repeat := apiMessage{Role: "user", Text: "again"}
			rows := []apiMessage{{Role: "user", Text: "first"}, repeat, repeat, {Role: "assistant", Text: "end"}}
			m.setConversation(conversationPayload{AgentID: "a", Messages: rows[2:], HistoryOmitted: 2, HistoryTotal: 4})
			m.backend.pending = map[string]requestContext{"older": {method: "conversation.get", agentID: "a", historyBefore: 2}}
			m.historyLoading = true
			m.applyProtocol(protocolMessage{Type: "event", Event: "conversation.replaced", AgentID: "a", Conversation: &conversationPayload{AgentID: "a", Messages: rows[omitted:], HistoryOmitted: omitted, HistoryTotal: 4}})
			m.applyProtocol(protocolMessage{Type: "response", ID: "older", Result: []byte(`{"conversation":{"agent_id":"a","history_total":4,"messages":[{"role":"user","text":"first"},{"role":"user","text":"again"}]}}`)})
			want := 0
			if omitted == 3 {
				want = 3
			} // gap: do not splice disjoint pages
			if m.historyLoading || m.historyOmitted != want || len(m.messages) != len(rows)-want {
				t.Fatalf("history %v omitted=%d loading=%v", m.messages, m.historyOmitted, m.historyLoading)
			}
			for i, row := range m.messages {
				if row.body != rows[want+i].Text {
					t.Fatalf("wrong row %d: %v", i, row)
				}
			}
		})
	}
}

func TestInlineCappedReplacement(t *testing.T) {
	for _, dropped := range []int{1, 2, 3} {
		t.Run(fmt.Sprint(dropped), func(t *testing.T) {
			m := testModel()
			m.loading = false
			m.inline = true
			m.activeAgentID = "a"
			m.width, m.height = 100, 15
			m.resize()
			rows := compactRows()
			m.setConversation(conversationPayload{AgentID: "a", Messages: rows[:6], HistoryOmitted: 500, HistoryTotal: 506})
			m.conversation.Height = 1
			printed := strings.Join(inlineFlushBlocks(&m), "")
			if !strings.Contains(xansi.Strip(printed), "middle reply") {
				t.Fatalf("initial flush: %s", printed)
			}
			m.applyProtocol(protocolMessage{Type: "event", Event: "conversation.replaced", AgentID: "a", Conversation: &conversationPayload{AgentID: "a", Messages: rows[dropped:], HistoryOmitted: 500 + dropped, HistoryTotal: 507}})
			m.conversation.Height = 1
			tail := strings.Join(inlineFlushBlocks(&m), "") + inlineLiveTranscript(m.conv, m.committedThrough)
			if strings.Contains(xansi.Strip(tail), "middle reply") || strings.Contains(tail, "summarized 3") || !strings.Contains(tail, "recent question") {
				t.Fatalf("wrong tail: %s", tail)
			}
		})
	}
}

func TestInlineCompactScrollbackPrintsOnce(t *testing.T) {
	for _, omitted := range []int{0, 3} {
		t.Run(fmt.Sprintf("omitted=%d", omitted), func(t *testing.T) {
			checkInlineReplacement(t, omitted)
		})
	}
}

func checkInlineReplacement(t *testing.T, omitted int) {
	m := testModel()
	m.loading = false
	m.inline = true
	m.activeAgentID = "a"
	m.width, m.height = 100, 15
	m.resize()
	rows := compactRows()
	m.setConversation(conversationPayload{AgentID: "a", Messages: rows[:4], HistoryOmitted: omitted})
	m.conversation.Height = 1
	printed := strings.Join(inlineFlushBlocks(&m), "")
	if !strings.Contains(printed, "original question") {
		t.Fatal("expected original question in scrollback")
	}
	rows = append(compactRows()[:omitted:omitted], rows...)
	m.applyProtocol(protocolMessage{Type: "event", Event: "conversation.replaced", AgentID: "a", Conversation: &conversationPayload{AgentID: "a", Messages: rows}})
	m.conversation.Height = 1
	tail := strings.Join(inlineFlushBlocks(&m), "") + inlineLiveTranscript(m.conv, m.committedThrough)
	if strings.Contains(tail, "original question") || !strings.Contains(tail, "recent question") {
		t.Fatalf("incorrect replacement tail: %s", tail)
	}
}
