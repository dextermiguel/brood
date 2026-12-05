package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func numberedUserMessages(from, to int) []message {
	out := make([]message, 0, to-from+1)
	for n := from; n <= to; n++ {
		out = append(out, message{role: "You", body: fmt.Sprintf("m%d", n)})
	}
	return out
}

func messageBodies(messages []message) string {
	parts := make([]string, 0, len(messages))
	for _, entry := range messages {
		parts = append(parts, entry.body)
	}
	return strings.Join(parts, ",")
}

func TestMergeHistoryWindowKeepsOlderRowsOnTailRefresh(t *testing.T) {
	merged, ok := mergeHistoryWindow(numberedUserMessages(1, 10), numberedUserMessages(6, 10))
	if !ok {
		t.Fatal("overlapping tail should merge")
	}
	if got := messageBodies(merged); got != "m1,m2,m3,m4,m5,m6,m7,m8,m9,m10" {
		t.Fatalf("merged = %q", got)
	}
}

func TestMergeHistoryWindowExtendsWhenTailGrows(t *testing.T) {
	merged, ok := mergeHistoryWindow(numberedUserMessages(1, 8), numberedUserMessages(4, 10))
	if !ok {
		t.Fatal("shifted tail should merge")
	}
	if got := messageBodies(merged); got != "m1,m2,m3,m4,m5,m6,m7,m8,m9,m10" {
		t.Fatalf("merged = %q", got)
	}
}

func TestMergeHistoryWindowRejectsDisjointWindows(t *testing.T) {
	if _, ok := mergeHistoryWindow(numberedUserMessages(1, 3), numberedUserMessages(8, 10)); ok {
		t.Fatal("disjoint windows must not pretend to overlap")
	}
}

func TestCachedSwitchRestoresPaintedRowsWithoutBlanking(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{{ID: "agent-a", Status: "idle"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(conversationPayload{AgentID: "agent-a", Messages: []apiMessage{{Role: "assistant", Text: "cached transcript"}}})
	if !strings.Contains(xansi.Strip(m.transcript), "cached transcript") {
		t.Fatalf("setup transcript = %q", m.transcript)
	}
	firstPaint := m.transcript
	m.activeAgentID = "agent-b"
	m.displayedAgentID = "agent-b"
	m.selectedAgent = 0
	m.showAgentList = true

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	selected := updated.(model)
	runCmd(cmd)
	if selected.transcript != firstPaint {
		t.Fatalf("cache hit re-painted the tail")
	}
	got := writer.requested("conversation.get")
	if !strings.Contains(got, `"agent_id":"agent-a"`) || !strings.Contains(got, `"limit":50`) {
		t.Fatalf("tail get = %q", got)
	}
}

func TestSetConversationKeepsOlderRowsWhenTailArrives(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	older := make([]apiMessage, 0, 8)
	for i := 1; i <= 8; i++ {
		older = append(older, apiMessage{Role: "user", Text: fmt.Sprintf("u%d", i)})
	}
	m.setConversation(conversationPayload{AgentID: "a1", Messages: older})
	tail := append(append([]apiMessage{}, older[3:]...), apiMessage{Role: "assistant", Text: "new"})
	m.setConversation(conversationPayload{AgentID: "a1", Messages: tail, HistoryOmitted: 3, HasMore: true})
	if len(m.messages) != 9 {
		t.Fatalf("messages = %d, want 9 (8 kept + 1 new)", len(m.messages))
	}
	if m.messages[0].body != "u1" || m.messages[len(m.messages)-1].body != "new" {
		t.Fatalf("window = %#v", m.messages)
	}
	if m.historyOmitted != 0 {
		t.Fatalf("kept-older omitted should stay 0, got %d", m.historyOmitted)
	}
}

func TestPrependConversationHistoryShiftsScrollAndLowersOmitted(t *testing.T) {
	m := testModel()
	m.width, m.height = 40, 12
	m.resize()
	m.setConversation(conversationPayload{
		AgentID:        "a1",
		Messages:       []apiMessage{{Role: "user", Text: "u3"}, {Role: "user", Text: "u4"}},
		HistoryOmitted: 2,
		HasMore:        true,
		HistoryTotal:   4,
	})
	m.pinnedToBottom = false
	m.conversation.SetYOffset(0)
	beforeOffset := m.conversation.YOffset
	m.prependConversationHistory(conversationPayload{
		Messages:       []apiMessage{{Role: "user", Text: "u1"}, {Role: "user", Text: "u2"}, {Role: "user", Text: "u3"}},
		HistoryOmitted: 0,
		HistoryTotal:   4,
	})
	if len(m.messages) != 4 || m.messages[0].body != "u1" || m.historyOmitted != 0 {
		t.Fatalf("prepended = %#v omitted=%d", m.messages, m.historyOmitted)
	}
	if m.conversation.YOffset <= beforeOffset {
		t.Fatalf("prepend should keep the visual place by pushing YOffset, got %d", m.conversation.YOffset)
	}
}

func TestConversationGetParamsEncodeLimitAndBefore(t *testing.T) {
	raw, err := json.Marshal(conversationGetParams("abc", 50))
	if err != nil {
		t.Fatal(err)
	}
	got := string(raw)
	if !strings.Contains(got, `"limit":50`) || !strings.Contains(got, `"before":50`) || !strings.Contains(got, `"agent_id":"abc"`) {
		t.Fatalf("params = %s", got)
	}
}

func TestScrollToTopRequestsOlderHistoryOnce(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 40, 12
	m.resize()
	m.activeAgentID = "a1"
	m.displayedAgentID = "a1"
	m.historyOmitted = 20
	m.messages = numberedUserMessages(21, 30)
	m.pinnedToBottom = false
	m.conversation.SetYOffset(0)
	cmd := m.maybeFetchOlderHistory()
	if cmd == nil || !m.historyLoading {
		t.Fatal("expected a single older-page request")
	}
	if second := m.maybeFetchOlderHistory(); second != nil {
		t.Fatal("in-flight page must not stack another get")
	}
	runCmd(cmd)
	got := writer.requested("conversation.get")
	if !strings.Contains(got, `"before":10`) || !strings.Contains(got, `"limit":50`) {
		t.Fatalf("older get = %q", got)
	}
}

func TestHistoryOmittedPaintsMoreAboveMarker(t *testing.T) {
	m := testModel()
	m.width, m.height = 40, 12
	m.resize()
	m.setConversation(conversationPayload{
		AgentID:        "a1",
		Messages:       []apiMessage{{Role: "user", Text: "tail"}},
		HistoryOmitted: 12,
		HasMore:        true,
		HistoryTotal:   13,
	})
	if !strings.Contains(xansi.Strip(m.transcript), "older messages") {
		t.Fatalf("expected more-above marker, transcript=%q", m.transcript)
	}
}
