package main

import (
	"fmt"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func historyFillTools(start, count int) []apiMessage {
	out := make([]apiMessage, count)
	for i := range out {
		id := fmt.Sprintf("tool-%d", start+i)
		out[i] = apiMessage{Role: "tool", Tool: "elixir_repl", CallID: id, Code: id, Description: id, Status: "success"}
	}
	return out
}

func TestHistoryFillPagesByRenderedRows(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.width, m.height = 90, 100
	m.activeAgentID, m.displayedAgentID = "a", "a"
	m.setConversation(conversationPayload{AgentID: "a", Messages: historyFillTools(200, 50), HistoryOmitted: 200, HasMore: true})
	if transcriptLineCount(m.transcript) >= m.conversation.Height {
		t.Fatal("fixture must leave viewport underfilled")
	}
	next, cmd := m.Update(nil)
	m = next.(model)
	runCmd(cmd)
	if !m.historyLoading || !strings.Contains(strings.Join(writer.lines, "\n"), `"before":50`) {
		t.Fatalf("underfilled tool page did not request older history: %s", strings.Join(writer.lines, "\n"))
	}
	if cmd := m.maybeFillHistoryViewport(); cmd != nil {
		t.Fatal("issued duplicate request while a page is loading")
	}
	// Hidden reasoning consumes a page without adding any visible rows.
	m.prependConversationHistory(conversationPayload{AgentID: "a", Messages: []apiMessage{{Role: "reasoning", Text: "hidden older reasoning"}}, HistoryOmitted: 199, HasMore: true})
	next, cmd = m.Update(nil)
	m = next.(model)
	runCmd(cmd)
	if !m.historyLoading || !strings.Contains(strings.Join(writer.lines, "\n"), `"before":51`) {
		t.Fatalf("hidden page stopped automatic refill: %s", strings.Join(writer.lines, "\n"))
	}
	m.prependConversationHistory(conversationPayload{AgentID: "a", Messages: historyFillTools(0, 150), HistoryOmitted: 49, HasMore: true})
	next, _ = m.Update(nil)
	m = next.(model)
	if transcriptLineCount(m.transcript) < m.conversation.Height || m.historyLoading {
		t.Fatal("refill did not stop once rendered content filled viewport")
	}
	if !m.pinnedToBottom || !m.conversation.AtBottom() {
		t.Fatal("automatic prepend moved the newest-message anchor")
	}
}

func TestHistoryFillGuards(t *testing.T) {
	for _, tc := range []struct {
		name   string
		change func(*model)
	}{
		{"inline", func(m *model) { m.inline = true }},
		{"snapshot loading", func(m *model) { m.retrieving = true }},
		{"old conversation visible", func(m *model) { m.displayedAgentID = "other" }},
		{"no older history", func(m *model) { m.historyOmitted = 0 }},
		{"no terminal dimensions", func(m *model) { m.height = 0 }},
		{"no persistent cursor", func(m *model) { m.messages = nil }},
		{"failed automatic request", func(m *model) {
			if m.maybeFillHistoryViewport() == nil {
				t.Fatal("expected initial request")
			}
			// Request failure clears the in-flight latch, but must not retry each tick.
			m.historyLoading = false
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := testModel()
			m.loading = false
			m.width, m.height = 90, 100
			m.activeAgentID, m.displayedAgentID = "a", "a"
			m.setConversation(conversationPayload{AgentID: "a", Messages: historyFillTools(50, 1), HistoryOmitted: 50, HasMore: true})
			tc.change(&m)
			if m.maybeFillHistoryViewport() != nil {
				t.Fatal("unexpected automatic history request")
			}
		})
	}
}

func TestHistoryFillPreservesUnpinnedAnchor(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 90, 100
	m.activeAgentID, m.displayedAgentID = "a", "a"
	m.setConversation(conversationPayload{AgentID: "a", Messages: historyFillTools(200, 1), HistoryOmitted: 200, HasMore: true})
	m.pinnedToBottom = false
	if m.maybeFillHistoryViewport() == nil {
		t.Fatal("expected refill")
	}
	m.prependConversationHistory(conversationPayload{AgentID: "a", Messages: historyFillTools(0, 150), HistoryOmitted: 50, HasMore: true})
	if m.pinnedToBottom || !strings.Contains(m.conversation.View(), "tool-200") {
		t.Fatal("refill lost the previously visible row or changed follow mode")
	}
}

func TestHistoryFillOnResize(t *testing.T) {

	m := testModel()
	m.loading = false
	m.width, m.height = 90, 24
	m.activeAgentID, m.displayedAgentID = "a", "a"
	m.setConversation(conversationPayload{AgentID: "a", Messages: historyFillTools(50, 50), HistoryOmitted: 50, HasMore: true})
	if cmd := m.maybeFillHistoryViewport(); cmd != nil {
		t.Fatal("already full viewport requested history")
	}
	next, _ := m.Update(tea.WindowSizeMsg{Width: 90, Height: 100})
	if !next.(model).historyLoading {
		t.Fatal("enlarged viewport did not fetch older content")
	}
}

func TestHistoryFillStopsWithoutProgressAndAtHistoryEnd(t *testing.T) {
	for _, exhausted := range []bool{false, true} {
		t.Run(fmt.Sprintf("exhausted=%v", exhausted), func(t *testing.T) {
			m := testModel()
			m.loading = false
			m.width, m.height = 90, 100
			m.activeAgentID, m.displayedAgentID = "a", "a"
			m.setConversation(conversationPayload{AgentID: "a", Messages: historyFillTools(50, 1), HistoryOmitted: 50, HasMore: true})
			if m.maybeFillHistoryViewport() == nil {
				t.Fatal("expected initial refill")
			}
			page := conversationPayload{AgentID: "a", HistoryTotal: 1}
			if !exhausted {
				page.HistoryOmitted, page.HasMore = 50, true
			}
			m.prependConversationHistory(page)
			for i := 0; i < 3; i++ {
				next, _ := m.Update(nil)
				m = next.(model)
				if m.historyLoading {
					t.Fatal("empty page caused an automatic retry loop")
				}
			}
			if !exhausted && m.maybeFetchOlderHistory() == nil {
				t.Fatal("no-progress guard prevented an explicit manual retry")
			}
		})
	}
}

func TestHistoryFillDuringRunningToolOnlyTurn(t *testing.T) {
	m := testModel()
	m.width, m.height = 90, 100
	m.activeAgentID, m.displayedAgentID = "a", "a"
	m.setConversation(conversationPayload{AgentID: "a", Status: "running", Messages: historyFillTools(50, 1), HistoryOmitted: 50, HasMore: true})
	if !m.loading {
		t.Fatal("running snapshot must exercise the busy state")
	}
	if m.maybeFillHistoryViewport() == nil {
		t.Fatal("active tool turn must still fill unused viewport rows")
	}
}
