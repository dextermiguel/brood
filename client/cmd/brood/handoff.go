package main

import (
	"fmt"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func (m model) startManualCompact(focus string) (model, tea.Cmd, bool) {
	if m.activeAgentID == "" {
		m.status = "No conversation to compact"
		return m, nil, true
	}
	if m.activeCompacting() {
		m.status = "Compaction already in progress"
		return m, nil, true
	}
	params := map[string]string{"agent_id": m.activeAgentID}
	if focus != "" {
		params["focus"] = focus
	}
	request := requestCmd(m.backend, "conversation.compact", params)
	// Running turns defer compaction to a safe boundary. A cancelled turn
	// may never reach it, so only conversation.compacting arms the spinner.
	if m.isGenerating() {
		m.status = "Compaction requested for next tool boundary"
		return m, request, true
	}
	newlyArmed := m.startCompacting(m.activeAgentID)
	m.compactBeforeTokens = m.effectiveContextUsed()
	m.status = "Compacting…"
	if newlyArmed {
		m.layoutConversation()
	}
	return m, tea.Batch(request, m.startSpinner()), true
}

func (m model) activeCompacting() bool {
	return m.compacting && (m.compactingAgentID == "" || m.compactingAgentID == m.activeAgentID)
}

func (m model) compactingBelongsTo(agentID string) bool {
	if !m.compacting {
		return false
	}
	return m.compactingAgentID == "" || agentID == "" || m.compactingAgentID == agentID
}

func (m *model) startCompacting(agentID string) bool {
	newlyArmed := !m.compacting || m.compactingAgentID != agentID
	m.compacting = true
	m.compactingAgentID = agentID
	if newlyArmed || m.compactingStarted.IsZero() {
		m.compactingStarted = time.Now()
	}
	return newlyArmed
}

func (m *model) clearCompacting() {
	m.compacting = false
	m.compactingAgentID = ""
	m.compactingStarted = time.Time{}
	m.compactBeforeTokens = 0
}

func (m model) effectiveContextUsed() int {
	if m.contextUsedKnown {
		return m.contextUsed
	}
	return m.inputTokens
}

func handoffTick(token string) tea.Cmd {
	return tea.Tick(time.Second, func(at time.Time) tea.Msg { return handoffTickMsg{token: token, at: at} })
}

func (m *model) onHandoffRequested(envelope protocolMessage) {
	// A background agent must never seize the terminal's active conversation.
	if envelope.AgentID == "" || envelope.AgentID != m.activeAgentID || envelope.Token == "" || envelope.TargetAgentID == "" {
		return
	}
	seconds := envelope.CountdownSeconds
	if seconds < 0 {
		seconds = 0
	}
	m.handoffToken = envelope.Token
	m.handoffTargetAgentID = envelope.TargetAgentID
	m.handoffDeadline = time.Now().Add(time.Duration(seconds) * time.Second)
	m.handoffCommitSent = false
	m.setHandoffStatus(seconds)
}

func (m *model) setHandoffStatus(seconds int) {
	m.status = fmt.Sprintf("Handoff to %s in %ds · esc cancels", m.handoffTargetAgentID, seconds)
}

func (m model) handleHandoffTick(msg handoffTickMsg) (model, tea.Cmd) {
	if m.handoffToken == "" || msg.token != m.handoffToken || m.handoffCommitSent {
		return m, nil
	}
	remainingDuration := time.Until(m.handoffDeadline)
	if !msg.at.IsZero() {
		remainingDuration = m.handoffDeadline.Sub(msg.at)
	}
	remaining := int((remainingDuration + time.Second - 1) / time.Second)
	if remaining <= 0 {
		m.handoffCommitSent = true
		m.status = "Completing handoff…"
		return m, requestCmd(m.backend, "conversation.handoff.commit", map[string]string{"agent_id": m.activeAgentID, "token": m.handoffToken})
	}
	m.setHandoffStatus(remaining)
	return m, handoffTick(m.handoffToken)
}

func (m *model) onHandoffCommitted(envelope protocolMessage) {
	if envelope.AgentID == "" || envelope.AgentID != m.activeAgentID {
		return
	}
	if m.handoffToken != "" && envelope.Token != "" && envelope.Token != m.handoffToken {
		return
	}
	target := envelope.TargetAgentID
	if target == "" {
		target = m.handoffTargetAgentID
	}
	if target == "" {
		return
	}
	m.redirectAgentID = target
	m.clearHandoff("Switching agent…")
}

func (m *model) clearHandoff(status string) {
	m.handoffToken = ""
	m.handoffTargetAgentID = ""
	m.handoffDeadline = time.Time{}
	m.handoffCommitSent = false
	m.status = status
}
