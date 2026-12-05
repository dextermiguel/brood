package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/textarea"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// backgroundJobItem mirrors BackgroundJobs.list_all/0 from processes.list.
type backgroundJobItem struct {
	ID         string `json:"id"`
	AgentID    string `json:"agent_id"`
	AgentName  string `json:"agent_name,omitempty"`
	Label      string `json:"label"`
	Status     string `json:"status"`
	StartedAt  string `json:"started_at"`
	UpdatedAt  string `json:"updated_at"`
	FinishedAt string `json:"finished_at,omitempty"`
	Error      string `json:"error,omitempty"`
}

// scheduleItem mirrors Scheduler.list(:all) from schedules.list.
type scheduleItem struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	AgentID     string `json:"agent_id"`
	AgentName   string `json:"agent_name,omitempty"`
	Kind        string `json:"kind"`
	IntervalMs  int64  `json:"interval_ms"`
	Message     string `json:"message,omitempty"`
	MaxRuns     *int   `json:"max_runs,omitempty"`
	Runs        int    `json:"runs"`
	Command     string `json:"command,omitempty"`
	On          string `json:"on,omitempty"`
	Once        bool   `json:"once,omitempty"`
	CD          string `json:"cd,omitempty"`
	CreatedAtMs int64  `json:"created_at_ms,omitempty"`
	FireAtMs    int64  `json:"fire_at_ms,omitempty"`
}

func (m model) hasDockActivity() bool {
	return m.backgroundJobCount() > 0 || m.watchCount() > 0 || m.runningAgentCount() > 0
}

func (m model) visibleSchedules() []scheduleItem {
	if len(m.agents) == 0 || m.showAllAgents {
		return m.schedules
	}
	known := make(map[string]agentSummary, len(m.agents))
	for _, agent := range m.agents {
		known[agent.ID] = agent
	}
	visible := make([]scheduleItem, 0, len(m.schedules))
	for _, sched := range m.schedules {
		if agent, ok := known[sched.AgentID]; ok && !m.agentInScope(agent) {
			continue
		}
		visible = append(visible, sched)
	}
	return visible
}

func (m model) openJobsOverlay() (model, tea.Cmd) {
	m.dockMode = dockDrawerOpen
	m.jobsLoading = true
	m.composer.Blur()
	m.clampJobsSelection()
	m.layoutConversation()
	return m, m.refreshJobsCmd()
}

func (m model) closeJobsDrawer() (model, tea.Cmd) {
	m.dockMode = dockClosed
	m.composer.Focus()
	m.layoutConversation()
	return m, textarea.Blink
}

func (m model) refreshJobsCmd() tea.Cmd {
	return tea.Batch(
		requestCmd(m.backend, "processes.list", nil),
		requestCmd(m.backend, "schedules.list", nil),
	)
}

func (m *model) clampJobsSelection() {
	total := len(m.jobsList) + len(m.visibleSchedules())
	if total == 0 {
		m.jobsSelected = 0
		return
	}
	if m.jobsSelected < 0 {
		m.jobsSelected = 0
	}
	if m.jobsSelected >= total {
		m.jobsSelected = total - 1
	}
}

func (m *model) applyProcessesList(raw json.RawMessage) {
	m.jobsLoading = false
	var payload struct {
		Jobs      []backgroundJobItem `json:"jobs"`
		Processes []backgroundJobItem `json:"processes"`
	}
	if err := jsonUnmarshal(raw, &payload); err != nil {
		return
	}
	if payload.Jobs != nil {
		m.jobsList = payload.Jobs
	} else if payload.Processes != nil {
		m.jobsList = payload.Processes
	} else {
		m.jobsList = nil
	}
	m.clampJobsSelection()
}

func (m *model) applySchedulesList(raw json.RawMessage) {
	m.jobsLoading = false
	var payload struct {
		Schedules []scheduleItem `json:"schedules"`
	}
	if err := jsonUnmarshal(raw, &payload); err != nil {
		return
	}
	m.schedules = payload.Schedules
	m.clampJobsSelection()
}

func (m model) jobsAgentDisplayName(agentID, fallback string) string {
	if fallback != "" {
		return fallback
	}
	if name := m.agentDisplayName(agentID); name != "" {
		return name
	}
	if agentID != "" {
		return agentID
	}
	return "daemon"
}

func formatElapsedSinceISO(iso string, now time.Time) string {
	if iso == "" {
		return ""
	}
	t, err := time.Parse(time.RFC3339, iso)
	if err != nil {
		t, err = time.Parse(time.RFC3339Nano, iso)
		if err != nil {
			return ""
		}
	}
	d := now.Sub(t)
	if d < 0 {
		d = 0
	}
	if d < time.Minute {
		return fmt.Sprintf("%ds", int(d.Seconds()))
	}
	if d < time.Hour {
		return fmt.Sprintf("%dm%ds", int(d.Minutes()), int(d.Seconds())%60)
	}
	return fmt.Sprintf("%dh%dm", int(d.Hours()), int(d.Minutes())%60)
}

func formatScheduleInterval(ms int64) string {
	if ms <= 0 {
		return ""
	}
	d := time.Duration(ms) * time.Millisecond
	if d < time.Minute {
		return fmt.Sprintf("%ds", int(d.Seconds()))
	}
	if d < time.Hour && ms%60000 == 0 {
		return fmt.Sprintf("%dm", int(d.Minutes()))
	}
	if d >= time.Hour && ms%3600000 == 0 {
		return fmt.Sprintf("%dh", int(d.Hours()))
	}
	return d.String()
}

func (m model) handleJobsKey(msg tea.KeyMsg) (model, tea.Cmd) {
	schedules := m.visibleSchedules()
	total := len(m.jobsList) + len(schedules)
	switch msg.String() {
	case "esc", "q", "ctrl+b":
		return m.closeJobsDrawer()
	case "r":
		m.jobsLoading = true
		return m, m.refreshJobsCmd()
	case "up":
		if m.jobsSelected == 0 {
			return m.closeJobsDrawer()
		}
		if total > 0 && m.jobsSelected > 0 {
			m.jobsSelected--
		}
		return m, nil
	case "k":
		if total > 0 && m.jobsSelected > 0 {
			m.jobsSelected--
		}
		return m, nil
	case "down", "j":
		if total > 0 && m.jobsSelected < total-1 {
			m.jobsSelected++
		}
		return m, nil
	case "x", "d":
		if total == 0 {
			return m, nil
		}
		if m.jobsSelected < len(m.jobsList) {
			job := m.jobsList[m.jobsSelected]
			m.jobsList = append(m.jobsList[:m.jobsSelected], m.jobsList[m.jobsSelected+1:]...)
			m.clampJobsSelection()
			m.layoutConversation()
			label := job.Label
			if label == "" {
				label = job.ID
			}
			m.status = "Cancelled " + label
			return m, requestCmd(m.backend, "processes.stop", map[string]string{
				"agent_id": job.AgentID,
				"job_id":   job.ID,
			})
		}
		idx := m.jobsSelected - len(m.jobsList)
		if idx >= 0 && idx < len(schedules) {
			sched := schedules[idx]
			for i, s := range m.schedules {
				if (sched.ID != "" && s.ID == sched.ID) || (s.Name == sched.Name && s.AgentID == sched.AgentID) {
					m.schedules = append(m.schedules[:i], m.schedules[i+1:]...)
					break
				}
			}
			m.clampJobsSelection()
			m.layoutConversation()
			name := sched.Name
			if name == "" {
				name = sched.ID
			}
			m.status = "Cancelled " + name
			return m, requestCmd(m.backend, "schedules.cancel", map[string]string{
				"agent_id": sched.AgentID,
				"name":     sched.Name,
			})
		}
		return m, nil
	case "enter":
		if total == 0 {
			return m, nil
		}
		var agentID string
		if m.jobsSelected < len(m.jobsList) {
			agentID = m.jobsList[m.jobsSelected].AgentID
		} else {
			idx := m.jobsSelected - len(m.jobsList)
			if idx >= 0 && idx < len(schedules) {
				agentID = schedules[idx].AgentID
			}
		}
		m.dockMode = dockClosed
		m.composer.Focus()
		m.layoutConversation()
		if agentID == "" {
			return m, textarea.Blink
		}
		for i, agent := range m.agents {
			if agent.ID == agentID {
				return m.loadAgent(i, true)
			}
		}
		m.openPendingAgent(agentID, "Loading agent…")
		return m, requestCmd(m.backend, "conversation.get", conversationGetParams(agentID, 0))
	}
	return m, nil
}

const jobsDrawerMaxRows = 12

func (m model) jobsDrawerRows() int {
	schedules := m.visibleSchedules()
	bodyRows := 1 // empty or loading message
	if len(m.jobsList) > 0 || len(schedules) > 0 {
		bodyRows = 0
		if len(m.jobsList) > 0 {
			bodyRows += 1 + len(m.jobsList)
		}
		if len(schedules) > 0 {
			bodyRows += 1 + len(schedules)
		}
	}
	desired := composerBoxRows + bodyRows
	desired = max(composerBoxRows+1, min(jobsDrawerMaxRows, desired))
	if m.height <= 0 {
		return desired
	}
	available := max(composerBoxRows+1, m.height-m.fixedChromeRows()-composerStatusGap-1)
	return min(desired, available)
}

func renderJobsDrawerTop(width int) string {
	titleText := "Processes & Watches"
	if maxTitle := max(1, width-5); lipgloss.Width(titleText) > maxTitle {
		titleText = xansi.Truncate(titleText, maxTitle, "…")
	}
	label := " " + bodyStyle.Render(titleText) + " "
	rest := max(0, width-3-lipgloss.Width(label))
	return divider.Render("╭─") + label + divider.Render(strings.Repeat("─", rest)+"╮")
}


func (m model) jobsDrawerView(maxRows int) string {
	now := time.Now()
	width := max(24, m.contentWidth())
	inner := composerInnerWidth(width)
	maxRows = max(composerBoxRows+1, maxRows)
	schedules := m.visibleSchedules()

	rows := make([]string, 0, len(m.jobsList)+len(schedules)+4)
	selectedRow := 0

	if len(m.jobsList) == 0 && len(schedules) == 0 {
		msg := "No active background jobs or scheduled watches."
		if m.jobsLoading {
			msg = "Loading background jobs and scheduled watches…"
		}
		rows = append(rows, hintStyle.Render(xansi.Truncate(msg, inner, "…")))
	} else {
		if len(m.jobsList) > 0 {
			rows = append(rows, offsetStyle.Render(xansi.Truncate(fmt.Sprintf("Background Jobs (%d)", len(m.jobsList)), inner, "…")))
			for i, job := range m.jobsList {
				selected := i == m.jobsSelected
				if selected {
					selectedRow = len(rows)
				}
				rows = append(rows, m.renderJobRow(job, selected, inner, now))
			}
		}
		if len(schedules) > 0 {
			rows = append(rows, offsetStyle.Render(xansi.Truncate(fmt.Sprintf("Scheduled Watches & Timers (%d)", len(schedules)), inner, "…")))
			for i, sched := range schedules {
				globalIdx := len(m.jobsList) + i
				selected := globalIdx == m.jobsSelected
				if selected {
					selectedRow = len(rows)
				}
				rows = append(rows, m.renderScheduleRow(sched, selected, inner))
			}
		}
	}

	bodyBudget := max(1, maxRows-composerBoxRows)
	start := 0
	if len(rows) > bodyBudget {
		if selectedRow >= bodyBudget {
			start = selectedRow - bodyBudget + 1
		}
		if start+bodyBudget > len(rows) {
			start = len(rows) - bodyBudget
		}
		if start < 0 {
			start = 0
		}
		rows = rows[start : start+bodyBudget]
	}

	gutter := strings.Repeat(" ", composerBoxGutter)
	bar := divider.Render("│")
	lines := make([]string, 0, maxRows)
	lines = append(lines, renderJobsDrawerTop(width))
	for _, r := range rows {
		lines = append(lines, bar+gutter+fitLine(r, inner)+gutter+bar)
	}
	for len(lines) < maxRows-1 {
		lines = append(lines, bar+gutter+strings.Repeat(" ", inner)+gutter+bar)
	}
	lines = append(lines, renderComposerBoxBottom(width, ""))
	return strings.Join(lines, "\n")
}

func (m model) renderJobRow(job backgroundJobItem, selected bool, inner int, now time.Time) string {
	prefix := "  "
	if selected {
		prefix = "❯ "
	}
	agent := m.jobsAgentDisplayName(job.AgentID, job.AgentName)
	label := job.Label
	if label == "" {
		label = job.ID
	}
	status := job.Status
	if status == "" {
		status = "running"
	}
	elapsed := formatElapsedSinceISO(job.StartedAt, now)
	metaParts := []string{agent, status}
	if elapsed != "" {
		metaParts = append(metaParts, elapsed)
	}
	meta := strings.Join(metaParts, " · ")
	if selected {
		plain := fmt.Sprintf("%s%s  %s", prefix, label, meta)
		line := fitLine(xansi.Truncate(plain, max(1, inner), "…"), inner)
		return userMessageStyle.Bold(true).Render(line)
	}
	return xansi.Truncate(bodyStyle.Render(prefix+label)+hintStyle.Render("  "+meta), max(1, inner), "…")
}

func (m model) renderScheduleRow(sched scheduleItem, selected bool, inner int) string {
	prefix := "  "
	if selected {
		prefix = "❯ "
	}
	agent := m.jobsAgentDisplayName(sched.AgentID, sched.AgentName)
	name := sched.Name
	if name == "" {
		name = sched.ID
	}
	kind := sched.Kind
	if kind == "" {
		kind = "watch"
	}
	detailParts := []string{agent, kind}
	if iv := formatScheduleInterval(sched.IntervalMs); iv != "" {
		detailParts = append(detailParts, "every "+iv)
	}
	if sched.Runs > 0 {
		detailParts = append(detailParts, fmt.Sprintf("%d runs", sched.Runs))
	}
	summary := sched.Command
	if summary == "" {
		summary = sched.Message
	}
	if summary != "" {
		detailParts = append(detailParts, summary)
	}
	meta := strings.Join(detailParts, " · ")
	if selected {
		plain := fmt.Sprintf("%s%s  %s", prefix, name, meta)
		line := fitLine(xansi.Truncate(plain, max(1, inner), "…"), inner)
		return userMessageStyle.Bold(true).Render(line)
	}
	return xansi.Truncate(bodyStyle.Render(prefix+name)+hintStyle.Render("  "+meta), max(1, inner), "…")
}
