package main

import (
	"fmt"
	"strings"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// topBarHeight is the constant height of the chrome above the transcript: the
// bar itself plus one blank separator row so the first message never sits
// flush against it. The chrome rows are always rendered — detail slots left
// blank stay blank — so geometry never depends on transient state.
const topBarHeight = 2

// gitBranchGlyph marks the current branch on the top bar. It is a single
// Unicode cell on every terminal we support, unlike powerline private-use
// glyphs that disappear as tofu.
const gitBranchGlyph = "⎇"

// topBarData is the pure description of the one-row bar above the transcript:
// Brood Agent branding, the working directory, and the git branch on the
// left; the open agent's name and status on the right. Toasts are a separate
// overlay (toast.go), not chrome. Runtime model/token details live on the
// footer; they stay on this struct so the status line can reuse details().
type topBarData struct {
	brand         string
	workingDir    string
	gitBranch     string
	agentName     string
	agentStatus   string
	runningAgents int
	spinner       string
	// subagentWorking: the open agent has a running or compacting descendant,
	// so an idle status shows the amber delegated spinner.
	subagentWorking bool
	model           string
	context         string // "25k / 200k" or "context unknown"
	contextPercent  string // "12.5%" or ""
	// compactImminent mirrors the server's compact_imminent flag.
	compactImminent bool
	effort          string
	fast            bool
	width           int
}

func (m model) topBarData() topBarData {
	d := topBarData{
		width:      m.contentWidth(),
		brand:      "Brood Agent",
		workingDir: compactHomePath(m.workingDir),
		gitBranch:  m.displayedGitBranch(),
	}
	if m.activeAgentID != "" {
		if name := m.agentDisplayName(m.activeAgentID); name != "" {
			d.agentName = name
		}
	}
	// Runtime details describe the conversation on screen; before one is
	// retrieved (or while the BEAM is down) the slots stay blank. Toasts
	// still fire from overlayToasts so disconnect/retrieve notices have a
	// home. Connecting… is a lifecycle label for the right cluster (the
	// same slot as idle / N working), not a toast. The agent status and
	// fleet count belong on the right whenever the backend is up.
	d.spinner = spinnerFrames[m.spinnerFrame%len(spinnerFrames)]
	if m.beamStatus() == "" {
		d.runningAgents = m.runningAgentCount()
		d.agentStatus = m.activeAgentStatusLabel()
		if m.activeAgentID != "" {
			d.subagentWorking = m.activeSubagentAncestors()[m.activeAgentID]
		}
	}
	if m.displayedAgentID == "" || m.beamStatus() != "" {
		return d
	}
	// Same form as /model and the status line. A bare model id is ambiguous
	// across transports (claude-sonnet-5 is both Anthropic and Claude Code).
	if m.provider != "" && m.model != "" {
		d.model = modelKey(m.provider, m.model)
	} else {
		d.model = m.model
	}
	// Render from the server's own accounting (used / used_pct), not a client
	// recompute: this shows the transcript estimate before the first
	// provider-measured turn instead of 0, matching web and Telegram exactly.
	used, limit := m.displayContextUsedAndLimit()
	d.context = formatContextUsage(used, limit)
	d.contextPercent = m.displayContextPercent()
	d.compactImminent = m.contextCompactImminent
	d.effort = m.effort
	// "normal" is the default and carries no information; only flag fast runs.
	d.fast = m.fastMode || m.serviceTier == "priority"
	return d
}

// connectingStatusLabel is the in-progress handshake copy. It occupies the
// idle / working slot so Connecting… is never a toast, and never twice.
const connectingStatusLabel = "Connecting…"

// connectingStatus is true while this terminal is waiting on a new
// conversation: a lazy agents.create, or the blank boot handshake before
// any agent or transcript exists. An already-open conversation that still
// has the boot sentinel in m.status is idle/running, not connecting.
func (m model) connectingStatus() bool {
	if m.creatingAgent {
		return true
	}
	return m.status == connectingStatusLabel && m.loading && m.activeAgentID == "" && m.displayedAgentID == "" && len(m.messages) == 0 && !m.isGenerating()
}

// activeAgentStatusLabel is the word next to the open agent's name: working,
// idle, inactive, or Connecting…. "working" is the display form of status
// "running" — same vocabulary as the agent list and formatAgentRuntime.
// Empty before a conversation is selected or while the BEAM is down, so the
// right cluster does not invent a status.
func (m model) activeAgentStatusLabel() string {
	if m.connectingStatus() {
		return connectingStatusLabel
	}
	if m.activeAgentID == "" {
		return ""
	}
	// Live local state outranks a roster snapshot that may still say idle.
	if m.activeCompacting() {
		return "compacting"
	}
	if m.isGenerating() {
		return "working"
	}
	for _, agent := range m.agents {
		if agent.ID == m.activeAgentID {
			if agent.Status != "" {
				return displayAgentStatus(agent.Status)
			}
			break
		}
	}
	if m.isGenerating() {
		return "working"
	}
	return "idle"
}

// displayAgentStatus maps wire status onto the shared UI vocabulary.
func displayAgentStatus(status string) string {
	if status == "running" {
		return "working"
	}
	return status
}

// details joins every runtime segment; narrower layouts come from
// detailVariants dropping segments in priority order.
func (d topBarData) details() string {
	return strings.Join(d.detailVariants()[0], " · ")
}

// contextBarStatus is the footer's fast/percent/token cluster. Provider,
// model, effort, and permission sit on the composer box, not here.
func (d topBarData) contextBarStatus() string {
	parts := make([]string, 0, 3)
	if d.fast {
		parts = append(parts, "fast")
	}
	if d.contextPercent != "" {
		parts = append(parts, d.contextPercent)
	}
	if d.context != "" {
		parts = append(parts, d.context)
	}
	if d.compactImminent {
		parts = append(parts, "compact next turn")
	}
	return strings.Join(parts, " · ")
}

// detailVariants lists the right side from most to least detailed. Drop order
// under narrow widths: effort first, then the fast flag, then the context
// figure — the model name survives longest, and the agent name on the left
// is truncated only as a last resort.
func (d topBarData) detailVariants() [][]string {
	if d.model == "" {
		return [][]string{{}}
	}
	segments := func(parts ...string) []string {
		kept := parts[:0:0]
		for _, part := range parts {
			if part != "" {
				kept = append(kept, part)
			}
		}
		return kept
	}
	fast := ""
	if d.fast {
		fast = "fast"
	}
	return [][]string{
		segments(d.model, d.context, d.effort, fast),
		segments(d.model, d.context, fast),
		segments(d.model, d.context),
		segments(d.model),
		{},
	}
}

// displayContextUsedAndLimit is the used/limit the context bar shows: the
// server's own figure (provider-measured or transcript-estimated) whenever the
// payload carried the accounting, else the legacy measured input tokens for a
// payload that predates it.
func (m model) displayContextUsedAndLimit() (int, int) {
	if m.contextUsedKnown {
		return m.contextUsed, m.contextLimit
	}
	return m.inputTokens, m.contextLimit
}

// displayContextPercent is the used percentage on the bar. It prefers the
// server's own used_pct — which reflects the transcript estimate before the
// first provider-measured turn — so TUI, web, and Telegram print the identical
// figure; only a payload with no accounting falls back to the ratio.
func (m model) displayContextPercent() string {
	if m.contextLimit <= 0 {
		return ""
	}
	if m.contextUsedPctKnown {
		return fmt.Sprintf("%.1f%%", m.contextUsedPct)
	}
	used, limit := m.displayContextUsedAndLimit()
	return formatContextPercent(used, limit)
}

func formatContextUsage(used, limit int) string {
	if limit <= 0 {
		return "context unknown"
	}
	return fmt.Sprintf("%dk / %dk", used/1000, limit/1000)
}

func formatContextPercent(used, limit int) string {
	if limit <= 0 {
		return ""
	}
	return fmt.Sprintf("%.1f%%", float64(used)*100/float64(limit))
}

// showsDelegatedSpinner: the open agent is settled (idle or inactive) while
// one of its subagents is still busy. Any other status — working,
// compacting, connecting, failed, or unknown/empty — owns the slot instead.
func (d topBarData) showsDelegatedSpinner() bool {
	if !d.subagentWorking {
		return false
	}
	switch d.agentStatus {
	case "idle", "inactive":
		return true
	default:
		return false
	}
}

func (d topBarData) statusIcon() string {
	switch d.agentStatus {
	case "working", "compacting", connectingStatusLabel:
		return agentWorkingStyle.Render(d.spinner)
	case "error", "failed", "blocked":
		return toolFailureStyle.Render("!")
	}
	if d.showsDelegatedSpinner() {
		return agentDelegatedStyle.Render(d.spinner)
	}
	switch d.agentStatus {
	case "inactive":
		return hintStyle.Render("◇")
	case "idle":
		return hintStyle.Render("○")
	default:
		return ""
	}
}

func (d topBarData) rightCluster() string {
	parts := make([]string, 0, 2)
	if d.agentName != "" {
		name := hintStyle.Render(d.agentName)
		// The open agent is idle but its workers are not: an amber spinner
		// beside the name says work is still happening on its behalf.
		if d.showsDelegatedSpinner() {
			name = agentDelegatedStyle.Render(d.spinner) + " " + name
		}
		parts = append(parts, name)
	}
	// Connecting… is the only lifecycle label allowed on the top bar during
	// initial boot/agent creation; live working status lives on the footer.
	if d.agentStatus == connectingStatusLabel {
		parts = append(parts, agentWorkingStyle.Render(d.spinner)+" "+agentWorkingStyle.Render(connectingStatusLabel))
	}
	if len(parts) == 0 {
		return ""
	}
	return strings.Join(parts, hintStyle.Render("  "))
}

func (d topBarData) leftPlainParts(includeCwd, includeBranch bool) []string {
	parts := []string{d.brand}
	if includeCwd && d.workingDir != "" {
		parts = append(parts, d.workingDir)
	}
	if includeBranch && d.gitBranch != "" {
		parts = append(parts, gitBranchGlyph+" "+d.gitBranch)
	}
	return parts
}

func styleTopBarLeft(parts []string) string {
	if len(parts) == 0 {
		return ""
	}
	styled := make([]string, 0, len(parts))
	for i, part := range parts {
		if i == 0 {
			styled = append(styled, userStyle.Render(part))
			continue
		}
		styled = append(styled, hintStyle.Render(part))
	}
	return strings.Join(styled, hintStyle.Render("   "))
}

// renderTopBar yields exactly one terminal row: Brood Agent, the working
// directory, and the git branch on the left; the open agent and its status
// on the right. Notices are a separate top-right overlay (toast.go), not a
// chip in this bar. The frame gutter (padFrame) supplies the one-column
// inset. Clusters are separated by two-to-three spaces so the bar is not a
// single cramped run.
func renderTopBar(d topBarData) string {
	width := max(1, d.width)
	right := d.rightCluster()

	// Drop the branch, then the cwd, then truncate the agent name so the
	// brand survives on a narrow row.
	fit := func(includeCwd, includeBranch bool, rightText string) (string, bool) {
		left := styleTopBarLeft(d.leftPlainParts(includeCwd, includeBranch))
		used := lipgloss.Width(left)
		if rightText != "" {
			used += 2 + lipgloss.Width(rightText)
		}
		return left, used <= width
	}

	includeCwd, includeBranch := d.workingDir != "", d.gitBranch != ""
	working := d
	left, ok := fit(includeCwd, includeBranch, right)
	if !ok && includeBranch {
		includeBranch = false
		left, ok = fit(includeCwd, includeBranch, right)
	}
	if !ok && includeCwd {
		includeCwd = false
		left, ok = fit(includeCwd, includeBranch, right)
	}
	if !ok && working.runningAgents > 0 {
		working.runningAgents = 0
		right = working.rightCluster()
		left, ok = fit(includeCwd, includeBranch, right)
	}
	if !ok && (working.agentStatus != "" || working.subagentWorking) {
		working.agentStatus = ""
		working.subagentWorking = false
		right = working.rightCluster()
		left, ok = fit(includeCwd, includeBranch, right)
	}
	if !ok && right != "" {
		nameBudget := width - 4
		if nameBudget > 0 && working.agentName != "" {
			working.agentName = xansi.Truncate(working.agentName, max(1, nameBudget), "…")
		} else {
			working.agentName = ""
		}
		right = working.rightCluster()
		left, ok = fit(includeCwd, includeBranch, right)
	}

	available := max(0, width-lipgloss.Width(left))
	if right == "" || available < 2 {
		return left + strings.Repeat(" ", available)
	}
	// Reserve the one-column gap before truncating, or the row overflows by
	// one. xansi.Truncate is escape-aware, so the right cluster keeps its
	// styling.
	if lipgloss.Width(right) > available-1 {
		right = xansi.Truncate(right, max(1, available-1), "…")
	}
	gap := max(1, available-lipgloss.Width(right))
	return left + strings.Repeat(" ", gap) + right
}
