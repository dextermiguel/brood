package main

import (
	"strconv"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

type manualApprovalPayload struct {
	CallID      string `json:"call_id"`
	Reason      string `json:"reason,omitempty"`
	Tool        string `json:"tool"`
	Description string `json:"description"`
	Source      string `json:"source"`
}

func (m *model) setPendingManualApprovals(pending []manualApprovalPayload) {
	m.pendingManualApprovals = append([]manualApprovalPayload(nil), pending...)
	if len(m.pendingManualApprovals) == 0 {
		m.closeManualPanel()
		return
	}
	if m.manualPanelBlocked() {
		m.manualPanelOpen = false
		return
	}
	m.openManualPanel()
}

func (m *model) queueManualApproval(payload manualApprovalPayload) {
	if payload.CallID == "" {
		return
	}
	for _, existing := range m.pendingManualApprovals {
		if existing.CallID == payload.CallID {
			return
		}
	}
	m.pendingManualApprovals = append(m.pendingManualApprovals, payload)
	if !m.manualPanelBlocked() {
		m.openManualPanel()
	}
}

func (m *model) dropManualApproval(callID string) {
	next := m.pendingManualApprovals[:0]
	for _, payload := range m.pendingManualApprovals {
		if payload.CallID != callID {
			next = append(next, payload)
		}
	}
	m.pendingManualApprovals = next
	if len(m.pendingManualApprovals) == 0 {
		m.closeManualPanel()
		return
	}
	m.manualSourceOffset = 0
}

func (m *model) openManualPanel() {
	if len(m.pendingManualApprovals) == 0 {
		return
	}
	m.manualPanelOpen = true
	m.manualSourceOffset = 0
	m.status = "Manual approval required — enter allow · n deny"
	m.layoutConversation()
}

func (m *model) closeManualPanel() {
	m.manualPanelOpen = false
	m.manualSourceOffset = 0
	if strings.HasPrefix(m.status, "Manual approval") {
		m.status = "Connected"
	}
	m.layoutConversation()
}

func (m model) manualPanelBlocked() bool {
	return m.questionPanelActive() || m.secretPanelActive() || m.showAgentSearch || m.showAgentList ||
		m.showLogin || m.showSettings || m.showHelp || m.showModelList || m.showClaudeSessionChoice
}

func (m model) manualPanelActive() bool {
	return m.manualPanelOpen && len(m.pendingManualApprovals) > 0
}

func (m model) currentManualApproval() (manualApprovalPayload, bool) {
	if len(m.pendingManualApprovals) == 0 {
		return manualApprovalPayload{}, false
	}
	return m.pendingManualApprovals[0], true
}

func (m model) handleManualApprovalKey(msg tea.KeyMsg) (model, tea.Cmd) {
	payload, ok := m.currentManualApproval()
	if !ok {
		m.manualPanelOpen = false
		return m, nil
	}
	switch msg.Type {
	case tea.KeyUp:
		m.manualSourceOffset = max(0, m.manualSourceOffset-1)
	case tea.KeyDown:
		m.manualSourceOffset++
	case tea.KeyPgUp:
		m.manualSourceOffset = max(0, m.manualSourceOffset-m.manualSourcePage())
	case tea.KeyPgDown:
		m.manualSourceOffset += m.manualSourcePage()
	case tea.KeyEnter:
		return m.resolveManualApproval(payload, "allow")
	case tea.KeyEsc:
		return m.resolveManualApproval(payload, "deny")
	case tea.KeyRunes:
		switch string(msg.Runes) {
		case "y":
			return m.resolveManualApproval(payload, "allow")
		case "n":
			return m.resolveManualApproval(payload, "deny")
		}
	}
	return m, nil
}

func (m model) resolveManualApproval(payload manualApprovalPayload, decision string) (model, tea.Cmd) {
	m.dropManualApproval(payload.CallID)
	m.status = "Sending " + decision + "…"
	return m, requestCmd(m.backend, "conversation.manual_approval", map[string]any{
		"agent_id": m.activeAgentID,
		"call_id":  payload.CallID,
		"decision": decision,
	})
}

func (m model) manualSourcePage() int {
	rows := m.manualPanelRows()
	if rows <= 3 {
		return 1
	}
	return rows - 3
}

func (m model) manualPanelLines(width int) []string {
	payload, ok := m.currentManualApproval()
	if !ok {
		return nil
	}
	width = max(1, width)
	lines := []string{}
	add := func(text string) {
		lines = append(lines, strings.Split(text, "\n")...)
	}
	description := strings.TrimSpace(payload.Description)
	if description == "" {
		description = "REPL evaluation"
	}
	add(wrapPlain(userStyle.Render("Review "+description), width))
	if payload.Reason == "outside_workdir" {
		add(wrapPlain(userStyle.Render("Outside working directory"), width))
		add(wrapPlain(hintStyle.Render("Allow approves this evaluation only, not persistent outside-directory access."), width))
	}
	if len(m.pendingManualApprovals) > 1 {
		add(wrapPlain(hintStyle.Render("1 of "+strconv.Itoa(len(m.pendingManualApprovals))+" waiting"), width))
	}
	lines = append(lines, "")
	source := strings.ReplaceAll(payload.Source, "\r\n", "\n")
	if source == "" {
		source = "(no source)"
	}
	for _, line := range strings.Split(source, "\n") {
		add(wrapPlain(line, width))
	}
	return lines
}

func (m model) manualPanelRows() int {
	if !m.manualPanelActive() {
		return 0
	}
	lines := m.manualPanelLines(m.listWidth())
	intrinsic := len(lines) + 1
	if m.height <= 0 {
		return intrinsic
	}
	top := topBarHeight
	if m.inline {
		top = 0
	}
	available := m.contentHeight() - top - 2 - m.statusRows() - 1
	return min(intrinsic, max(4, available))
}

func (m model) manualPanelView() string {
	if _, ok := m.currentManualApproval(); !ok {
		return ""
	}
	width := m.listWidth()
	lines := m.manualPanelLines(width)
	body := m.manualPanelRows() - 1
	offset := m.manualSourceOffset
	if body > 0 && len(lines) > body {
		maxOffset := max(0, len(lines)-body)
		if offset > maxOffset {
			offset = maxOffset
		}
		lines = lines[offset : offset+body]
	}
	progress := ""
	if len(m.pendingManualApprovals) > 1 {
		progress = "1/" + strconv.Itoa(len(m.pendingManualApprovals))
	}
	hints := "enter/y allow · n/esc deny · ↑/↓ scroll"
	hintLine := rightAnchoredPendingLine(hintStyle.Render(hints), progress, width)
	return strings.Join(append(lines, hintLine), "\n")
}
