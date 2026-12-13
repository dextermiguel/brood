package main

import (
	"fmt"
	"strings"
	"time"
	"unicode/utf8"
)

func (m *model) onReasoningPart(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	m.reasoning = true
	// The previous summary closed; it is stored history now.
	m.clearLiveTag(liveReasoning)
	m.messages = append(m.messages, message{role: "Reasoning", live: liveReasoning})
	m.refreshFollowingBottom()
}

func (m *model) onReasoningDelta(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	m.reasoning = true
	m.incomingChars += utf8.RuneCountInString(envelope.Text)
	index := m.liveRowIndex(liveReasoning)
	if index < 0 {
		m.messages = append(m.messages, message{role: "Reasoning", live: liveReasoning})
		index = len(m.messages) - 1
	}
	m.messages[index].body += envelope.Text
	if thought := latestThought(m.messages[index].body); thought != "" {
		m.currentThought = thought
	}
	m.refreshFollowingBottom()
}

// acceptsLiveTurn reports whether stream events still belong to the open run.
// Cancel clears loading before the killed process's late deltas and completion
// arrive; applying those would clone the last assistant row or resurrect a
// tool card the user just stopped.
func (m model) acceptsLiveTurn() bool {
	return !m.turnCancelled
}

// settleCancelledTurn freezes the on-screen turn the user interrupted: in-flight
// tool cards become cancelled tombstones (never removed) and live buffers stop
// being live, so a later idle snapshot cannot treat them as a new tail.
func (m *model) settleCancelledTurn() {
	for index := range m.messages {
		switch m.messages[index].role {
		case "ToolRunning", "ToolStreaming":
			m.messages[index].role = "ToolCancelled"
			m.messages[index].live = ""
			if m.messages[index].toolDescription == "" {
				m.messages[index].toolDescription = "cancelled"
			}
		}
	}
	m.clearLiveTag(liveDraft)
	m.clearLiveTag(liveReasoning)
	m.clearLiveTag(liveTool)
}

// liveRowIndex finds the row tagged for kind. Every live buffer is tagged on
// creation, so finding it is a single direct lookup without role fallbacks.
func (m *model) liveRowIndex(kind string) int {
	for index := len(m.messages) - 1; index >= 0; index-- {
		if m.messages[index].live == kind {
			return index
		}
	}
	return -1
}

func (m model) hasAssistantMessage(body string) bool {
	for index := len(m.messages) - 1; index >= 0; index-- {
		if m.messages[index].role == "Brood" && m.messages[index].body == body {
			return true
		}
	}
	return false
}

// clearLiveTag releases the rows for a buffer that has settled: their content
// is durable history now, and a later turn must open its own row.
func (m *model) clearLiveTag(kind string) {
	for index := range m.messages {
		if m.messages[index].live == kind {
			m.messages[index].live = ""
		}
	}
}

func (m *model) onAssistantDelta(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	index := m.liveRowIndex(liveDraft)
	// Older daemons can forward a provider's whitespace-only tool round as a
	// text delta. Do not let that open a visible empty assistant row. Whitespace
	// inside an already-open prose segment remains meaningful and is preserved.
	if index < 0 && strings.TrimSpace(envelope.Text) == "" {
		return
	}
	m.receiving = true
	m.incomingChars += utf8.RuneCountInString(envelope.Text)
	if index < 0 {
		m.messages = append(m.messages, message{role: "Brood", live: liveDraft})
		index = len(m.messages) - 1
	}
	m.messages[index].body += envelope.Text
	m.refreshFollowingBottom()
}

// message.completed settles the prose streamed so far: the server has just
// committed it to the transcript at this position, ahead of the tool call that
// follows. Releasing the live tag makes the next delta open its own row, so the
// live transcript has the same shape as the one a reattach replays. Without it
// the client kept appending later prose to the same row and the two views
// disagreed about how many assistant messages the turn contained.
func (m *model) onMessageCompleted(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	if index := m.liveRowIndex(liveDraft); index >= 0 && envelope.Text != "" {
		m.messages[index].body = envelope.Text
	}
	m.clearLiveTag(liveDraft)
	m.refreshFollowingBottom()
}

func (m *model) onAssistantCompleted(envelope protocolMessage) {
	m.runMode = ""
	m.setAgentRuntimeStatus(envelope.AgentID, "idle")
	if envelope.Metadata != nil {
		// The accounting rides the event as a sibling of metadata; fold it in
		// so applyMetadata resolves the context bar from the server numbers.
		if envelope.Context != nil {
			envelope.Metadata.Context = envelope.Context
		}
		m.applyLiveMetadata(*envelope.Metadata)
	}
	stats := turnStatsLine(envelope.Metadata)
	if !m.acceptsLiveTurn() {
		// A killed run can still emit a final message. The cancel path already
		// persisted the draft the user watched; appending here clones it.
		m.loading = false
		m.generationStarted = time.Time{}
		return
	}
	responseIndex := m.liveRowIndex(liveDraft)
	if envelope.Message != nil && strings.TrimSpace(envelope.Message.Text) != "" {
		text := envelope.Message.Text
		if responseIndex >= 0 {
			m.messages[responseIndex].body = text
		} else if !m.hasAssistantMessage(text) {
			m.messages = append(m.messages, message{role: "Brood", body: text})
			responseIndex = len(m.messages) - 1
		}
	}
	if stats != "" && responseIndex >= 0 {
		m.messages[responseIndex].responseStats = stats
	}
	// A tool-only or question-halted run legitimately has no assistant payload.
	// It still settles the live turn, but must not manufacture an empty row.
	m.clearLiveTag(liveDraft)
	m.clearLiveTag(liveReasoning)
	m.loading = false
	m.generationStarted = time.Time{}
	m.status = "Connected"
	m.layoutConversation()
	m.refreshFollowingBottom()
	// The turn finalized in the conversation this terminal is attached to, so
	// it is read by definition — including when the completion carries no
	// message payload and when the agent-list overlay covers the transcript.
	m.markAttachedConversationRead(envelope.AgentID)
}

// markAttachedConversationRead moves the durable read marker for the
// conversation the terminal is attached to and clears the roster copy at the
// same time. The server sets unread on every finalized turn so a detached
// terminal still gets a badge; without this acknowledgement the conversation
// the user watched finish stays unread on disk, and the next agents.list
// reconciliation (or the next terminal boot) badges the agent the user is
// sitting in. Zeroing the local copy keeps that reconciliation from
// resurrecting the badge while the acknowledgement is still in flight.
func (m *model) markAttachedConversationRead(agentID string) {
	if m.activeAgentID == "" || (agentID != "" && agentID != m.activeAgentID) {
		return
	}
	m.markReadAgentID = m.activeAgentID
	m.acknowledgedReadAgentID = m.activeAgentID
	m.clearRosterUnread(m.activeAgentID)
}

// clearRosterUnread drops an agent's optimistic unread flag in the roster.
func (m *model) clearRosterUnread(agentID string) {
	if agentID == "" {
		return
	}
	for index := range m.agents {
		if m.agents[index].ID == agentID {
			m.agents[index].Unread = 0
			return
		}
	}
}

// reconcileRosterUnread applies the local read state to a roster snapshot the
// server produced. The attached conversation is never unread, and neither is a
// conversation whose read this terminal already acknowledged: a snapshot
// computed before the acknowledgement landed would otherwise badge an agent the
// user watched finish the moment they switch away from it.
func (m *model) reconcileRosterUnread() {
	m.clearRosterUnread(m.activeAgentID)
	m.clearRosterUnread(m.acknowledgedReadAgentID)
}

// onRunStarted marks a live generation regardless of who started it. Runs the
// server begins on its own (inbox drains at settle, goal loops, inter-agent
// sends) would otherwise leave the terminal thinking the agent is idle — Esc
// could not cancel them and Enter would take the idle send path mid-run.
// setAgentRuntimeStatus keeps the roster/footer summary live from the same
// stream events that drive a conversation. Agents.list remains the durable
// reconciliation path, but waiting for it makes background runs look idle.
func (m *model) setAgentRuntimeStatus(agentID, status string) {
	for index := range m.agents {
		if m.agents[index].ID == agentID {
			m.agents[index].Status = status
			return
		}
	}
}

// clearAgentCompactingStatus settles a roster row after compaction ends. It
// only touches "compacting" so a run that already started stays "running".
func (m *model) clearAgentCompactingStatus(agentID string) {
	for index := range m.agents {
		if m.agents[index].ID == agentID && m.agents[index].Status == "compacting" {
			m.agents[index].Status = "idle"
			return
		}
	}
}

func (m *model) onRunStarted(envelope protocolMessage) {
	m.clearResponseStats()
	m.setAgentRuntimeStatus(envelope.AgentID, "running")
	m.loading = true
	m.runMode = envelope.RunMode
	m.turnCancelled = false
	if m.generationStarted.IsZero() {
		m.generationStarted = time.Now()
	}
	m.receiving = false
	m.reasoning = false
	m.currentThought = ""
	m.toolActivity = ""
	m.incomingChars = 0
	m.refreshFollowingBottom()
}

func (m *model) onAssistantCancelled(envelope protocolMessage) {
	m.runMode = ""
	m.setAgentRuntimeStatus(envelope.AgentID, "idle")
	m.loading = false
	m.generationStarted = time.Time{}
	m.turnCancelled = true
	// The live turn is what the user just interrupted. Mark in-flight tool
	// cards cancelled in place (do not drop them) and release the draft so a
	// later snapshot or a late completion cannot clone the last assistant row.
	m.settleCancelledTurn()
	// The server returns undelivered steered messages to the inbox on cancel;
	// mirror that so the rows read as queued again. The cancel response's
	// snapshot remains authoritative.
	for index := range m.steerInbox {
		m.steerInbox[index].role = queuedRole(m.steerInbox[index].role)
	}
	m.queuedInbox = append(m.steerInbox, m.queuedInbox...)
	m.queuedMessages = len(m.queuedInbox)
	m.steerInbox = nil
	m.steerCount = 0
	m.status = "Stopped"
	m.layoutConversation()
	// A cancelled turn is still a finalized turn the user watched; keep the
	// durable marker on the attached conversation.
	m.markAttachedConversationRead(envelope.AgentID)
}

func (m *model) onAssistantFailed(envelope protocolMessage) {
	m.runMode = ""
	m.setAgentRuntimeStatus(envelope.AgentID, "idle")
	m.loading = false
	m.generationStarted = time.Time{}
	m.status = envelope.Error
	m.layoutConversation()
	m.markAttachedConversationRead(envelope.AgentID)
}

// onMemoryUpdated renders the legacy live-only memory.updated event. Current
// daemons persist curator notes as durable system rows (kind "memory") that
// arrive via message.created; this handler remains so a newer terminal
// attached to an older daemon still shows memory movement.
func (m *model) onMemoryUpdated(envelope protocolMessage) {
	summary := strings.TrimSpace(envelope.Text)
	if summary == "" {
		summary = "curated SOUL.md"
	}
	m.messages = append(m.messages, message{
		role: "Memory",
		body: fmt.Sprintf("memory updated · +%d −%d · %s", envelope.Added, envelope.Removed, summary),
	})
	m.layoutConversation()
	m.refreshFollowingBottom()
}
