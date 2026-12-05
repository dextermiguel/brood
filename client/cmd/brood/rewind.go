package main

import (
	"fmt"
	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
	"strings"
)

type rewindChoice struct {
	index   int
	preview string
}

func userRewindChoices(messages []message) []rewindChoice {
	var out []rewindChoice
	for index, entry := range messages {
		if entry.role != "You" {
			continue
		}
		preview := strings.Join(strings.Fields(entry.body), " ")
		if preview == "" {
			preview = "(empty)"
		}
		out = append(out, rewindChoice{index: index, preview: preview})
	}
	// Newest first.
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out
}

func (m *model) openRewindPicker() bool {
	choices := userRewindChoices(m.messages)
	if len(choices) == 0 {
		m.status = "Nothing to rewind"
		return false
	}
	m.rewindChoices = choices
	m.rewindSelected = 0
	m.showRewind = true
	return true
}

func (m *model) closeRewindPicker() {
	m.showRewind = false
	m.rewindChoices = nil
	m.rewindSelected = 0
}

func (m model) rewindThrough(choice rewindChoice) int {
	persistent := 0
	for index, entry := range m.messages {
		if !isPersistent(entry) {
			continue
		}
		persistent++
		if index == choice.index {
			break
		}
	}
	return m.historyOmitted + persistent - 1
}

func (m model) handleRewindKey(msg tea.KeyMsg) (model, tea.Cmd) {
	switch msg.String() {
	case "esc":
		m.closeRewindPicker()
		return m, nil
	case "up":
		if m.rewindSelected > 0 {
			m.rewindSelected--
		}
		return m, nil
	case "down":
		if m.rewindSelected+1 < len(m.rewindChoices) {
			m.rewindSelected++
		}
		return m, nil
	case "enter":
		if m.rewindSelected < 0 || m.rewindSelected >= len(m.rewindChoices) {
			return m, nil
		}
		choice := m.rewindChoices[m.rewindSelected]
		through := m.rewindThrough(choice)
		m.closeRewindPicker()
		m.status = "Forking…"
		return m, requestCmd(m.backend, "conversation.fork", map[string]any{
			"agent_id": m.activeAgentID,
			"through":  through,
		})
	}
	return m, nil
}

func (m model) rewindView() string {
	rows := make([]string, 0, len(m.rewindChoices))
	for i, choice := range m.rewindChoices {
		prefix := "  "
		if i == m.rewindSelected {
			prefix = "❯ "
		}
		line := prefix + oneLinePreview(choice.preview, max(1, m.contentWidth()-2))
		if i == m.rewindSelected {
			line = commandStyle.Render(line)
		} else {
			line = hintStyle.Render(line)
		}
		rows = append(rows, xansi.Truncate(line, m.contentWidth(), "…"))
	}
	if len(rows) == 0 {
		rows = []string{hintStyle.Render("Nothing to rewind")}
	}
	return m.overlayFrame(rows, m.rewindSelected, "enter fork · esc cancel", "Rewind", fmt.Sprintf("%d turns", len(m.rewindChoices)))
}
