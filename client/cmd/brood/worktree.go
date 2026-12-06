package main

import (
	"fmt"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

type pullRequestInfo struct {
	Number int    `json:"number"`
	Title  string `json:"title"`
	URL    string `json:"url"`
	State  string `json:"state"`
	Branch string `json:"branch"`
}

type worktreeInfo struct {
	Path    string           `json:"path"`
	Branch  string           `json:"branch"`
	Head    string           `json:"head"`
	Managed bool             `json:"managed"`
	Primary bool             `json:"primary"`
	Created bool             `json:"created"`
	PR      *pullRequestInfo `json:"pr"`
}

type worktreeConfirm struct {
	Branch   string
	Existing bool
}

func (m model) openWorktreePicker() (model, tea.Cmd) {
	m.showWorktreeList = true
	m.worktreeConfirm = nil
	m.worktreeSelected = 0
	m.worktreeLoading = true
	m.status = "Loading worktrees…"
	return m, requestCmd(m.backend, "worktree.list", nil)
}

func (m model) closeWorktreeUI() model {
	m.showWorktreeList = false
	m.worktreeConfirm = nil
	m.worktreeLoading = false
	return m
}

func (m model) confirmNewWorktree(branch string) model {
	branch = strings.TrimSpace(branch)
	if branch == "" {
		m.status = "Use /worktree <branch> to create a worktree"
		return m
	}
	existing := false
	for _, tree := range m.worktrees {
		if tree.Branch == branch && !tree.Primary {
			existing = true
			break
		}
	}
	m.showWorktreeList = true
	m.worktreeConfirm = &worktreeConfirm{Branch: branch, Existing: existing}
	return m
}

func worktreeChoiceLabel(tree worktreeInfo) string {
	label := tree.Branch
	if label == "" {
		label = tree.Path
	}
	if tree.PR != nil && tree.PR.Number > 0 {
		label += fmt.Sprintf(" · #%d", tree.PR.Number)
	}
	if tree.Managed {
		label += " · managed"
	}
	return label
}

func (m model) worktreeChoices() []worktreeInfo {
	choices := make([]worktreeInfo, 0, len(m.worktrees))
	for _, tree := range m.worktrees {
		if tree.Primary {
			continue
		}
		choices = append(choices, tree)
	}
	return choices
}

func (m model) handleWorktreeKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.worktreeConfirm != nil {
		switch msg.String() {
		case "esc", "n":
			m.worktreeConfirm = nil
			if len(m.worktreeChoices()) == 0 {
				m = m.closeWorktreeUI()
			}
			m.status = "Worktree cancelled"
			return m, nil
		case "enter", "y":
			branch := m.worktreeConfirm.Branch
			inheritBlankOrchestrator := m.activeAgentID == "" && m.orchestrator
			m = m.closeWorktreeUI()
			m.creatingAgent = true
			m.status = "Creating worktree…"
			m.openPendingAgent("", "Opening worktree…")
			params := map[string]any{"branch": branch}
			if inheritBlankOrchestrator {
				m.orchestrator = true
				params["orchestrator"] = true
			}
			return m, tea.Batch(
				requestCmd(m.backend, "worktree.create", params),
				m.startSpinner(),
			)
		}
		return m, nil
	}

	choices := m.worktreeChoices()
	switch msg.String() {
	case "esc":
		return m.closeWorktreeUI(), nil
	case "up", "k":
		if m.worktreeSelected > 0 {
			m.worktreeSelected--
		}
	case "down", "j":
		// +1 is the "new worktree" row
		if m.worktreeSelected < len(choices) {
			m.worktreeSelected++
		}
	case "enter":
		if m.worktreeSelected >= len(choices) {
			m.status = "Type /worktree <branch> to name the new worktree"
			return m, nil
		}
		return m.confirmNewWorktree(choices[m.worktreeSelected].Branch), nil
	}
	return m, nil
}

func (m model) worktreeView() string {
	if m.worktreeConfirm != nil {
		return m.worktreeConfirmView()
	}
	choices := m.worktreeChoices()
	rows := make([]string, 0, len(choices)+3)
	if m.worktreeLoading && len(m.worktrees) == 0 {
		rows = append(rows, "Loading worktrees…")
	}
	for _, tree := range choices {
		rows = append(rows, worktreeChoiceLabel(tree))
	}
	rows = append(rows, "new worktree…")
	selected := m.worktreeSelected
	if selected > len(choices) {
		selected = len(choices)
	}
	hint := "↑/↓ choose · enter confirm · esc cancel"
	if len(choices) == 0 {
		hint = "type /worktree <branch> to create · esc cancel"
	}
	return m.overlayFrame(rows, selected, hint, "Worktree", m.displayedGitBranch())
}

func (m model) worktreeConfirmView() string {
	confirm := m.worktreeConfirm
	var body string
	if confirm.Existing {
		body = fmt.Sprintf("Start a new conversation on the existing %s worktree?", confirm.Branch)
	} else {
		body = fmt.Sprintf("This will create a new worktree for %s and start a new conversation there.", confirm.Branch)
	}
	rows := []string{wrapPlain(body, max(1, m.listWidth()))}
	return m.overlayFrame(rows, 0, "enter/y confirm · esc/n cancel", "Worktree", confirm.Branch)
}
