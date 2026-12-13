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
	// subagentWorking is true when a descendant worker is running or compacting;
	// an otherwise idle row then shows the amber delegated spinner.
	subagentWorking bool
	label           string // name or id fallback
	suffix          string // " · working · 2 queued · 1 jobs" style plain text
	unread          int
	template        string // template id when launched from a template, "" otherwise
	model           string // model (and effort) label, "" hides the column
	detail          string // custom description or preview, "" hides the column
	worktree        string // linked worktree branch, shown next to activity
	activity        string // right-anchored recency stamp, "" hides the column
	flash           bool   // ctrl+o copy flash: render the row reverse-video
}

// agentListColumns holds the max visual widths of the right-hand metadata
// columns across all rows in one list frame so template, model, worktree, and
// activity align vertically when the terminal has room.
type agentListColumns struct {
	labelWidth    int
	templateWidth int
	modelWidth    int
	worktreeWidth int
	activityWidth int
}

type agentListLayout struct {
	aligned         bool
	includeTemplate bool
	includeModel    bool
	includeWorktree bool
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

	delegated := m.activeSubagentAncestors()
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
		detail := agentDetailLabel(agent)
		row := agentRowData{
			selected: entry.index == m.selectedAgent,
			status:   agent.Status,
			spinner:  spinnerFrames[m.spinnerFrame%len(spinnerFrames)],
			label:    label,
			suffix:   suffix,
			unread:   m.unreadCount(agent),
			template: strings.TrimSpace(agent.Template),
			model:    agentModelLabel(agent),
			detail:   detail,
			worktree: worktreeLabel(agent),
			activity: agentActivityLabel(agent, now),

			subagentWorking: delegated[agent.ID],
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

func agentModelLabel(agent agentSummary) string {
	model := strings.TrimSpace(agent.Model)
	if model == "" {
		return ""
	}
	if effort := strings.TrimSpace(agent.Effort); effort != "" {
		return model + " · " + effort
	}
	return model
}

func agentTemplateTag(template string) string {
	if template == "" {
		return ""
	}
	return "[" + template + "]"
}

func agentDetailLabel(agent agentSummary) string {
	if agent.Description != "" && !agent.DescriptionFromTemplate {
		return agent.Description
	}
	return agent.Preview
}

func measureAgentListColumns(lines []agentListLine) agentListColumns {
	var cols agentListColumns
	for _, line := range lines {
		if line.kind != agentLineRow {
			continue
		}
		row := line.row
		// 2 cells for selection marker + 2 cells for status icon + label/suffix width.
		labelWidth := 4 + xansi.StringWidth(row.label+row.suffix)
		cols.labelWidth = max(cols.labelWidth, labelWidth)
		cols.templateWidth = max(cols.templateWidth, xansi.StringWidth(agentTemplateTag(row.template)))
		cols.modelWidth = max(cols.modelWidth, xansi.StringWidth(row.model))
		cols.worktreeWidth = max(cols.worktreeWidth, xansi.StringWidth(row.worktree))
		cols.activityWidth = max(cols.activityWidth, xansi.StringWidth(row.activity))
	}
	return cols
}

func alignedRightMetaWidth(cols agentListColumns, includeTemplate, includeModel, includeWorktree bool) int {
	total := 0
	add := func(w int) {
		if w <= 0 {
			return
		}
		if total > 0 {
			total += 2
		}
		total += w
	}
	if includeTemplate {
		add(cols.templateWidth)
	}
	if includeModel {
		add(cols.modelWidth)
	}
	if includeWorktree {
		add(cols.worktreeWidth)
	}
	add(cols.activityWidth)
	return total
}

func chooseAgentListLayout(cols agentListColumns, width int) agentListLayout {
	// Reserve room on the left so labels stay legible, and choose the column
	// subset once per list frame so neighboring rows never drift out of line.
	reservedLeft := max(22, width*2/5)
	if cols.labelWidth > 0 {
		reservedLeft = min(reservedLeft, max(16, cols.labelWidth))
	}
	maxRight := width - reservedLeft - 2
	hasAlignedCols := cols.templateWidth > 0 || cols.modelWidth > 0 || cols.worktreeWidth > 0

	if hasAlignedCols {
		candidates := []agentListLayout{
			{aligned: true, includeTemplate: true, includeModel: true, includeWorktree: true},
			{aligned: true, includeTemplate: false, includeModel: true, includeWorktree: true},
			{aligned: true, includeTemplate: false, includeModel: false, includeWorktree: true},
			{aligned: true, includeTemplate: false, includeModel: true, includeWorktree: false},
			{aligned: true, includeTemplate: false, includeModel: false, includeWorktree: false},
		}
		for _, c := range candidates {
			rw := alignedRightMetaWidth(cols, c.includeTemplate, c.includeModel, c.includeWorktree)
			if rw > 0 && rw <= maxRight {
				return c
			}
		}
	}
	return agentListLayout{aligned: false, includeWorktree: true}
}

func padRightWidth(text string, target int) string {
	w := xansi.StringWidth(text)
	if w >= target {
		return text
	}
	return text + strings.Repeat(" ", target-w)
}

func padLeftWidth(text string, target int) string {
	w := xansi.StringWidth(text)
	if w >= target {
		return text
	}
	return strings.Repeat(" ", target-w) + text
}

func renderRightMeta(row agentRowData, cols agentListColumns, aligned bool, includeTemplate, includeModel, includeWorktree bool) (string, int) {
	type part struct {
		rendered string
		width    int
	}
	var parts []part
	addPart := func(raw string, colWidth int, rightAlign bool, st lipgloss.Style) {
		if aligned && colWidth > 0 {
			cell := padRightWidth(raw, colWidth)
			if rightAlign {
				cell = padLeftWidth(raw, colWidth)
			}
			parts = append(parts, part{rendered: st.Render(cell), width: colWidth})
			return
		}
		if raw == "" {
			return
		}
		parts = append(parts, part{rendered: st.Render(raw), width: xansi.StringWidth(raw)})
	}

	if includeTemplate {
		addPart(agentTemplateTag(row.template), cols.templateWidth, false, offsetStyle)
	}
	if includeModel {
		addPart(row.model, cols.modelWidth, false, hintStyle)
	}
	if includeWorktree {
		addPart(row.worktree, cols.worktreeWidth, false, offsetStyle)
	}
	if row.activity != "" || (aligned && cols.activityWidth > 0) {
		addPart(row.activity, cols.activityWidth, true, offsetStyle)
	}
	if len(parts) == 0 {
		return "", 0
	}
	var b strings.Builder
	total := 0
	for i, p := range parts {
		if i > 0 {
			b.WriteString("  ")
			total += 2
		}
		b.WriteString(p.rendered)
		total += p.width
	}
	return b.String(), total
}

// renderAgentRow styles one derived row: marker/label emphasis, status icon,
// unread badge, dimmed detail, and right-anchored metadata (template, model,
// worktree, activity).
func renderAgentRow(row agentRowData, width int) string {
	cols := measureAgentListColumns([]agentListLine{{kind: agentLineRow, row: row}})
	return renderAgentRowWithLayout(row, width, cols, chooseAgentListLayout(cols, width))
}

func renderAgentRowWithLayout(row agentRowData, width int, cols agentListColumns, layout agentListLayout) string {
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
	case row.status == "running" || row.status == "compacting":
		icon = agentWorkingStyle.Render(row.spinner) + " "
	case row.status == "error" || row.status == "failed" || row.status == "blocked":
		icon = toolFailureStyle.Render("!") + " "
	case row.subagentWorking:
		// Lowest-priority signal: an idle row whose workers are busy. It never
		// masks the row's own run, failure, or unread state.
		icon = agentDelegatedStyle.Render(row.spinner) + " "
	}
	left := style.Render(marker) + icon + style.Render(row.label+row.suffix)
	if row.detail != "" {
		left += offsetStyle.Render(" · " + row.detail)
	}

	right, rightWidth := renderRightMeta(row, cols, layout.aligned, layout.includeTemplate, layout.includeModel, layout.includeWorktree)
	if rightWidth == 0 || rightWidth >= width-1 {
		return agentRowFlash(row, xansi.Truncate(left, width, "…"))
	}
	available := max(1, width-rightWidth-1)
	left = xansi.Truncate(left, available, "…")
	gap := max(1, width-lipgloss.Width(left)-rightWidth)
	return agentRowFlash(row, left+strings.Repeat(" ", gap)+right)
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
	cols := measureAgentListColumns(d.lines)
	layout := chooseAgentListLayout(cols, d.width)
	rows := make([]string, 0, len(d.lines))
	for _, line := range d.lines {
		switch line.kind {
		case agentLineHint:
			rows = append(rows, hintStyle.Render(line.text))
		case agentLineRow:
			rows = append(rows, renderAgentRowWithLayout(line.row, d.width, cols, layout))
		}
	}
	return rows
}

func (m model) agentListView() string {
	d := m.agentListData(time.Now())
	return m.overlayFrame(renderAgentList(d), d.selectedRow, d.footerHint, "agents", d.badge, d.warnings...)
}
