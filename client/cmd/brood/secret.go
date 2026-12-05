package main

import (
	"fmt"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
)

// secretPayload is the agent-blind Brood.ask_secret contract. It never
// carries a value — only the name and the prompt shown on the masked form.
type secretPayload struct {
	Name   string `json:"name"`
	Prompt string `json:"prompt"`
	Hint   string `json:"hint"`
}

const secretPendingHint = "Secret pending — /answer opens the form"
const secretComposerHint = "A secret form is waiting — /answer reopens it"

// setPendingSecret records the active conversation's pending secret request
// and opens the masked form unless another modal owns the screen.
func (m *model) setPendingSecret(payload *secretPayload) {
	if payload == nil || strings.TrimSpace(payload.Name) == "" {
		m.clearPendingSecret()
		return
	}
	same := m.pendingSecret != nil && m.pendingSecret.Name == payload.Name &&
		m.pendingSecret.Prompt == payload.Prompt && m.pendingSecret.Hint == payload.Hint
	if same {
		m.pendingSecret = payload
		return
	}
	m.pendingSecret = payload
	m.secretValue = ""
	if m.secretPanelBlocked() {
		m.secretPanelOpen = false
		m.status = secretPendingHint
		return
	}
	m.openSecretPanel()
}

func (m *model) clearPendingSecret() {
	had := m.pendingSecret != nil
	m.pendingSecret = nil
	m.secretPanelOpen = false
	m.secretValue = ""
	m.secretSaving = false
	if had && (m.status == secretPendingHint || m.status == secretComposerHint ||
		strings.HasPrefix(m.status, "Enter ") || strings.HasPrefix(m.status, "Storing ")) {
		m.status = ""
	}
}

func (m *model) openSecretPanel() {
	if m.pendingSecret == nil || m.secretPanelBlocked() {
		return
	}
	m.secretPanelOpen = true
	m.questionPanelOpen = false
	m.status = fmt.Sprintf("Enter %s — value stays on this machine", m.pendingSecret.Name)
}

func (m model) secretPanelBlocked() bool {
	return m.questionPanelActive() || m.manualPanelActive() || m.showAgentSearch || m.showAgentList || m.showLogin ||
		m.showSettings || m.showHelp || m.showModelList || m.showClaudeSessionChoice || m.showRewind
}

func (m model) secretPanelActive() bool {
	return m.secretPanelOpen && m.pendingSecret != nil
}

func (m model) inputPanelActive() bool {
	return m.questionPanelActive() || m.secretPanelActive() || m.manualPanelActive()
}

func (m model) inputPanelRows() int {
	if m.manualPanelActive() {
		return m.manualPanelRows()
	}
	if m.questionPanelActive() {
		return m.questionPanelRows()
	}
	if m.secretPanelActive() {
		return m.secretPanelRows()
	}
	return 0
}

func (m model) handleSecretKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.pendingSecret == nil {
		m.secretPanelOpen = false
		return m, nil
	}
	switch msg.Type {
	case tea.KeyEsc:
		m.secretPanelOpen = false
		m.status = secretPendingHint
		m.layoutConversation()
	case tea.KeyCtrlD:
		return m.declineSecret()
	case tea.KeyCtrlU:
		m.secretValue = ""
	case tea.KeyEnter:
		return m.submitSecret()
	case tea.KeyBackspace, tea.KeyCtrlH:
		if runes := []rune(m.secretValue); len(runes) > 0 {
			m.secretValue = string(runes[:len(runes)-1])
		}
	case tea.KeyRunes:
		m.secretValue += string(msg.Runes)
	}
	return m, nil
}

func (m model) submitSecret() (model, tea.Cmd) {
	key := strings.TrimSpace(m.secretValue)
	if key == "" {
		m.status = "The secret cannot be empty"
		return m, nil
	}
	name := m.pendingSecret.Name
	m.secretValue = ""
	m.secretSaving = true
	m.secretPanelOpen = false
	m.pendingSecret = nil
	m.status = "Storing " + name + "…"
	m.layoutConversation()
	return m, requestCmd(m.backend, "secret.submit", map[string]any{
		"agent_id": m.activeAgentID,
		"name":     name,
		"value":    key,
	})
}

func (m model) declineSecret() (model, tea.Cmd) {
	if m.pendingSecret == nil {
		m.secretPanelOpen = false
		return m, nil
	}
	name := m.pendingSecret.Name
	m.secretValue = ""
	m.secretPanelOpen = false
	m.pendingSecret = nil
	m.status = "Declining " + name + "…"
	m.layoutConversation()
	return m, requestCmd(m.backend, "secret.cancel", map[string]string{
		"agent_id": m.activeAgentID,
	})
}

func (m model) secretPanelRows() int {
	if !m.secretPanelActive() {
		return 0
	}
	lines := m.secretPanelLines(m.listWidth())
	intrinsic := len(lines) + 1
	if m.height <= 0 {
		return intrinsic
	}
	top := topBarHeight
	if m.inline {
		top = 0
	}
	available := m.contentHeight() - top - 2 - m.statusRows()
	if available < 4 {
		return max(4, min(intrinsic, max(1, m.contentHeight()-2)))
	}
	return min(intrinsic, available)
}

func (m model) secretPanelLines(width int) []string {
	if m.pendingSecret == nil {
		return nil
	}
	if width <= 0 {
		width = 80
	}
	title := "🔑 " + m.pendingSecret.Name
	prompt := strings.TrimSpace(m.pendingSecret.Prompt)
	hint := strings.TrimSpace(m.pendingSecret.Hint)
	masked := strings.Repeat("•", len([]rune(m.secretValue)))
	if masked == "" {
		masked = "paste your key"
	}
	lines := []string{title}
	if prompt != "" && prompt != title {
		lines = append(lines, prompt)
	}
	if hint != "" {
		lines = append(lines, hint)
	}
	lines = append(lines, "", "  "+masked+"▌", "", "The value is stored locally and never shown to the agent.")
	wrapped := make([]string, 0, len(lines))
	for _, line := range lines {
		wrapped = append(wrapped, strings.Split(wrapPlain(line, width), "\n")...)
	}
	return wrapped
}

func (m model) secretPanelView() string {
	if m.pendingSecret == nil {
		return ""
	}
	width := m.listWidth()
	lines := m.secretPanelLines(width)
	body := m.secretPanelRows() - 1
	if body > 0 && len(lines) > body {
		lines = lines[:body]
	}
	hints := "enter store · esc later · ctrl+d decline · ctrl+u clear"
	rendered := make([]string, 0, len(lines)+1)
	for _, line := range lines {
		if strings.Contains(line, "▌") {
			rendered = append(rendered, userStyle.Render(line))
		} else if strings.HasPrefix(strings.TrimSpace(line), "🔑") {
			rendered = append(rendered, lipgloss.NewStyle().Bold(true).Render(line))
		} else {
			rendered = append(rendered, hintStyle.Render(line))
		}
	}
	return strings.Join(rendered, "\n") + "\n" + hintStyle.Render(hints)
}
