package main

import (
	"fmt"
	"strings"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// Agent list line kinds: structure only, no styling. Mirrors settingsLine.
const (
	agentLineRow = iota
	agentLineHint
)

// agentRowData is one renderable agent row, fully derived: everything the
// renderer needs to style a row without consulting the model again.
type agentRowData struct {
	selected bool
	status   string // raw status: "running", "idle", "inactive", ...
	spinner  string // current spinner frame for running rows
	label    string // name or id fallback
	suffix   string // " · working · 2 queued · 1 jobs" style plain text
	unread   int
	detail   string // description or preview, "" hides the column
	worktree string // linked worktree branch, shown next to activity
	activity string // right-anchored recency stamp, "" hides the column
	flash    bool   // ctrl+o copy flash: render the row reverse-video
}

// agentListHint joins the roster legend from its entries so both the roomy and
// the condensed variant advertise exactly the same set of keys.
func agentListHint(archiveToggle, subagentToggle, projectToggle, navigate, copy, delete, create, stop string) string {
	return strings.Join([]string{
		navigate, "→ open", create, stop, delete, copy, archiveToggle, subagentToggle, projectToggle,
	}, " · ")
}

// agentListLine is one conversation row or an empty-state hint.
type agentListLine struct {
	kind int
	text string       // headers and hints
	row  agentRowData // rows only
}

// agentListData is the pure description of the agent list overlay.
type agentListData struct {
	width       int
	selectedRow int
	lines       []agentListLine
	footerHint  string
	badge       string
	warnings    []string
}

// agentListData derives the whole overlay in one place so layout (selectedRow)
// and rendering can never disagree about which lines exist.
func (m model) agentListData(now time.Time) agentListData {
	d := agentListData{
		width: m.listWidth(),
		badge: m.agentRuntimeSummary(),
	}
	if m.agentLimit > 0 && m.liveAgentCount >= m.agentLimit {
		d.warnings = append(d.warnings, fmt.Sprintf(
			"Agent limit reached (%d/%d active). Set BROOD_MAX_AGENTS and restart Brood Agent to allow more.",
			m.liveAgentCount, m.agentLimit))
	}
	archiveToggle := "a show archived"
	if m.showArchivedAgents {
		archiveToggle = "a hide archived"
	}
	subagentToggle := "w show workers"
	if m.showSubagents {
		subagentToggle = "w hide workers"
	}
	// The legend has to name every key, including the swarm-wide stop, at any
	// terminal width: drop the wordiest labels rather than let truncation eat
	// whole entries off the end.
	projectToggle := "p all projects"
	if m.showAllAgents {
		projectToggle = "p this project"
	}
	// Every entry has to survive at any width, so the legend degrades label by
	// label rather than letting truncation eat whole keys off the end.
	shortArchive := "a archive"
	if m.showArchivedAgents {
		shortArchive = "a hide arc"
	}
	shortSubagent := "w workers"
	if m.showSubagents {
		shortSubagent = "w hide w"
	}
	shortProject := "p all"
	if m.showAllAgents {
		shortProject = "p proj"
	}
	for _, candidate := range []string{
		agentListHint(archiveToggle, subagentToggle, projectToggle, "↑/↓ select", "ctrl+o copy id", "x delete", "n new", "s stop all"),
		agentListHint(archiveToggle, subagentToggle, projectToggle, "↑/↓", "ctrl+o copy", "x delete", "n new", "s stop all"),
		agentListHint(archiveToggle, subagentToggle, projectToggle, "↑/↓", "ctrl+o id", "x del", "n", "s stop"),
		agentListHint(shortArchive, shortSubagent, shortProject, "↑/↓", "ctrl+o id", "x del", "n", "s stop"),
		agentListHint(shortArchive, shortSubagent, shortProject, "↑/↓", "ctrl+o", "x", "n", "s stop"),
	} {
		d.footerHint = candidate
		if xansi.StringWidth(candidate) <= d.width {
			break
		}
	}

	for _, entry := range m.agentListEntriesAt(now) {
		agent := m.agents[entry.index]
		// Status is conveyed by the leading icon only. Idle and inactive are
		// intentionally unmarked so settled conversations stay visually quiet.
		suffix := ""
		if agent.QueueCount > 0 {
			suffix += fmt.Sprintf(" · %d queued", agent.QueueCount)
		}
		if !m.backendStopped && agent.BackgroundJobCount > 0 {
			suffix += fmt.Sprintf(" · %d jobs", agent.BackgroundJobCount)
		}
		label := agent.Name
		if label == "" {
			label = agent.ID
		}
		switch {
		case entry.nested:
			label = entry.treePrefix + label
		case agent.Subagent:
			parentName := m.agentNameOrID(agent.ParentID)
			if parentName != "" {
				label = "↳ " + label + " (" + parentName + ")"
			} else {
				label = "↳ " + label
			}
		}
		if agent.ChannelOwner == "telegram" {
			suffix += " · telegram"
		}
		detail := agent.Preview
		if agent.Description != "" {
			detail = agent.Description
		}
		row := agentRowData{
			selected: entry.index == m.selectedAgent,
			status:   agent.Status,
			spinner:  spinnerFrames[m.spinnerFrame%len(spinnerFrames)],
			label:    label,
			suffix:   suffix,
			unread:   m.unreadCount(agent),
			detail:   detail,
			worktree: worktreeLabel(agent),
			activity: agentActivityLabel(agent, now),
		}
		if row.selected {
			d.selectedRow = len(d.lines)
			row.flash = m.copyFlashSurface == copyFlashAgentRow
		}
		d.lines = append(d.lines, agentListLine{kind: agentLineRow, row: row})
	}
	if len(m.agents) == 0 {
		d.lines = append(d.lines, agentListLine{kind: agentLineHint, text: "No agents yet."})
	} else if len(d.lines) == 0 {
		d.lines = append(d.lines, agentListLine{kind: agentLineHint, text: "No active agents. Press a to show archived agents."})
	}
	// Mesh peers are appended last, as hints: they tell the user which remote
	// agents exist and the exact "<node>/<name>" address to message, without
	// ever becoming selectable rows or moving d.selectedRow.
	d.lines = append(d.lines, m.mesh.rosterLines()...)
	return d
}

// renderAgentRow styles one derived row: marker/label emphasis, status icon,
// unread badge, dimmed detail, and the right-anchored activity column.
func renderAgentRow(row agentRowData, width int) string {
	marker, style := "  ", hintStyle
	if row.unread > 0 {
		style = agentUnreadStyle
	}
	if row.selected {
		marker, style = "❯ ", userStyle
	}
	icon := "  "
	switch {
	case row.unread > 0:
		icon = agentUnreadStyle.Render("●") + " "
	case row.status == "running":
		icon = agentWorkingStyle.Render(row.spinner) + " "
	case row.status == "error" || row.status == "failed" || row.status == "blocked":
		icon = toolFailureStyle.Render("!") + " "
	}
	left := style.Render(marker) + icon + style.Render(row.label+row.suffix)
	if row.detail != "" {
		left += hintStyle.Render(" · " + row.detail)
	}
	rightText := agentListRightLabel(row.worktree, row.activity)
	if rightText == "" {
		return agentRowFlash(row, xansi.Truncate(left, width, "…"))
	}
	// Worktree sits just left of the recency stamp so a long list stays
	// scannable without extra group headers.
	right := hintStyle.Render(rightText)
	available := max(1, width-lipgloss.Width(right)-1)
	left = xansi.Truncate(left, available, "…")
	gap := max(1, width-lipgloss.Width(left)-lipgloss.Width(right))
	return agentRowFlash(row, left+strings.Repeat(" ", gap)+right)
}

// agentListRightLabel is the roster's right-hand meta: worktree first, then
// the recency stamp, so both stay on one scannable column.
func agentListRightLabel(worktree, activity string) string {
	switch {
	case worktree != "" && activity != "":
		return worktree + "  " + activity
	case worktree != "":
		return worktree
	default:
		return activity
	}
}

// agentRowFlash inverts a finished row while its ctrl+o copy flash is live.
func agentRowFlash(row agentRowData, rendered string) string {
	if row.flash {
		return flashReverse(rendered)
	}
	return rendered
}

// renderAgentList maps the view-model to styled overlay rows; no derivation.
func renderAgentList(d agentListData) []string {
	rows := make([]string, 0, len(d.lines))
	for _, line := range d.lines {
		switch line.kind {
		case agentLineHint:
			rows = append(rows, hintStyle.Render(line.text))
		case agentLineRow:
			rows = append(rows, renderAgentRow(line.row, d.width))
		}
	}
	return rows
}

func (m model) agentListView() string {
	d := m.agentListData(time.Now())
	return m.overlayFrame(renderAgentList(d), d.selectedRow, d.footerHint, "agents", d.badge, d.warnings...)
}
