package main

import (
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

// transcriptTailLimit is how many newest durable messages conversation.get
// asks for. Long sessions stay instant; scroll-to-top pages older history.
const transcriptTailLimit = 50

type conversationView struct {
	messages []message
	memo     []renderedMessage
	omitted  int
}

func conversationGetParams(agentID string, before int) map[string]any {
	params := map[string]any{"agent_id": agentID, "limit": transcriptTailLimit}
	if before > 0 {
		params["before"] = before
	}
	return params
}

func countPersistent(messages []message) int {
	count := 0
	for _, entry := range messages {
		if isPersistent(entry) {
			count++
		}
	}
	return count
}

func persistentMessages(messages []message) []message {
	out := make([]message, 0, len(messages))
	for _, entry := range messages {
		if isPersistent(entry) {
			out = append(out, entry)
		}
	}
	return out
}

func cloneMessages(messages []message) []message {
	if len(messages) == 0 {
		return nil
	}
	out := make([]message, len(messages))
	copy(out, messages)
	return out
}

func cloneRenderedMessages(memo []renderedMessage) []renderedMessage {
	if len(memo) == 0 {
		return nil
	}
	out := make([]renderedMessage, len(memo))
	copy(out, memo)
	return out
}

// mergeHistoryWindow keeps already-loaded older rows when a newest-N snapshot
// arrives. incoming is treated as a window onto the end of the transcript.
// ok is false when the windows do not overlap and the caller should replace.
func mergeHistoryWindow(current, incoming []message) ([]message, bool) {
	currentPersistent := persistentMessages(current)
	if len(incoming) == 0 {
		return current, true
	}
	if len(currentPersistent) == 0 {
		return incoming, true
	}
	if historyIsSuffix(currentPersistent, incoming) {
		return current, true
	}
	if overlap := historyOverlapIndex(currentPersistent, incoming); overlap >= 0 {
		kept := make([]message, 0, overlap+len(incoming))
		seen := 0
		for _, entry := range current {
			if !isPersistent(entry) {
				continue
			}
			if seen == overlap {
				break
			}
			kept = append(kept, entry)
			seen++
		}
		return append(kept, incoming...), true
	}
	return nil, false
}

func historyIsSuffix(current, incoming []message) bool {
	if len(incoming) > len(current) {
		return false
	}
	offset := len(current) - len(incoming)
	for i, entry := range incoming {
		if !samePersistent(current[offset+i], entry) {
			return false
		}
	}
	return true
}

func historyOverlapIndex(current, incoming []message) int {
	for start := 0; start < len(current); start++ {
		n := len(current) - start
		if n > len(incoming) {
			n = len(incoming)
		}
		match := true
		for i := 0; i < n; i++ {
			if !samePersistent(current[start+i], incoming[i]) {
				match = false
				break
			}
		}
		if match && n > 0 {
			return start
		}
	}
	return -1
}

func dropOverlappingPrefix(older, current []message) []message {
	if len(older) == 0 || len(current) == 0 {
		return older
	}
	head := current[0]
	for i := len(older) - 1; i >= 0; i-- {
		if samePersistent(older[i], head) {
			return older[:i]
		}
	}
	return older
}

// transcriptLineCount is the viewport's line budget for a rendered string,
// matching applyTranscriptPadding: one line even when the string is empty.
func transcriptLineCount(text string) int {
	if text == "" {
		return 0
	}
	return strings.Count(text, "\n") + 1
}

func (m *model) saveConversationView() {
	if m.displayedAgentID == "" {
		return
	}
	if m.conversationViews == nil {
		m.conversationViews = make(map[string]conversationView)
	}
	m.conversationViews[m.displayedAgentID] = conversationView{
		messages: cloneMessages(m.messages),
		memo:     cloneRenderedMessages(m.renderedMessages),
		omitted:  m.historyOmitted,
	}
}

func (m *model) restoreConversationView(agentID string) bool {
	view, ok := m.conversationViews[agentID]
	if !ok || len(view.messages) == 0 && len(view.memo) == 0 {
		return false
	}
	m.messages = cloneMessages(view.messages)
	m.renderedMessages = cloneRenderedMessages(view.memo)
	m.historyOmitted = view.omitted
	m.summaryJumpActive = false
	m.displayedAgentID = agentID
	m.activeAgentID = agentID
	return true
}

func (m *model) prependConversationHistory(page conversationPayload) {
	m.historyLoading = false
	rows := page.Messages
	if page.HistoryTotal > 0 {
		// A replacement may have loaded this range while the get was in
		// flight. Join only contiguous raw rows, not matching message text.
		missing := m.historyOmitted - page.HistoryOmitted
		if missing <= 0 || missing > len(rows) {
			return
		}
		rows = rows[:missing]
	}
	incoming := fromAPI(rows)
	if page.HistoryTotal <= 0 {
		incoming = dropOverlappingPrefix(incoming, persistentMessages(m.messages))
	}
	if len(incoming) == 0 {
		if page.HistoryTotal > 0 || page.HasMore || page.HistoryOmitted > 0 {
			m.historyOmitted = page.HistoryOmitted
		}
		m.saveConversationView()
		return
	}
	m.historyFillBlocked = false
	beforeLines := transcriptLineCount(m.transcript)
	m.renderedMessages = append(make([]renderedMessage, len(incoming)), m.renderedMessages...)
	m.messages = append(incoming, m.messages...)
	m.historyOmitted = page.HistoryOmitted
	m.layoutConversation()
	m.refreshConversation()
	delta := transcriptLineCount(m.transcript) - beforeLines
	if delta > 0 && !m.pinnedToBottom {
		m.conversation.SetYOffset(m.conversation.YOffset + delta)
	}
	m.saveConversationView()
}

// maybeFillHistoryViewport pages by rendered rows, not message count. Hidden
// reasoning and collapsed tools can leave a full history page visually short.
// Run after layout so composer and dock changes use the actual viewport budget.
func (m *model) maybeFillHistoryViewport() tea.Cmd {
	if m.inline || m.backendStopped || m.retrieving || m.creatingAgent || m.historyLoading || m.historyFillBlocked ||
		m.historyOmitted <= 0 || m.activeAgentID == "" || m.displayedAgentID != m.activeAgentID ||
		m.width <= 0 || m.height <= 0 || m.conversation.Height <= 0 ||
		transcriptLineCount(m.transcript) >= m.conversation.Height {
		return nil
	}
	// before=0 means newest page to the server, not older history.
	before := countPersistent(m.messages)
	if before == 0 {
		return nil
	}
	m.historyLoading = true
	// A failed or non-progressing page must not retry on every animation tick.
	// Successful prepends and fresh snapshots re-enable filling; manual paging
	// remains available regardless of this guard.
	m.historyFillBlocked = true
	m.saveConversationView()
	return requestCmd(m.backend, "conversation.get", conversationGetParams(m.activeAgentID, before))
}

func (m *model) maybeFetchOlderHistory() tea.Cmd {
	if m.inline || m.historyLoading || m.historyOmitted <= 0 || m.activeAgentID == "" {
		return nil
	}
	if m.conversation.YOffset > 0 {
		return nil
	}
	m.historyLoading = true
	m.saveConversationView()
	return requestCmd(m.backend, "conversation.get", conversationGetParams(m.activeAgentID, countPersistent(m.messages)))
}

func newestWindowOverlap(current, incoming []message) bool {
	pers := persistentMessages(current)
	if len(pers) <= len(incoming) || len(incoming) == 0 {
		return false
	}
	if historyIsSuffix(pers, incoming) {
		return true
	}
	return historyOverlapIndex(pers, incoming) > 0
}
