package main

import (
	"fmt"
	"strings"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// footerHeight is the constant height of the status bar under the composer.
// A fixed height is the point of this design (user-revised from the earlier
// multiplexed-notice-row plan): transient system state swaps text inside the
// reserved right slot instead of adding rows, so the transcript viewport is
// never re-budgeted by a failed command, a goal update, a provider hint, or a
// staged-update notice. Together with the constant topBarHeight above the
// transcript, total chrome height is invariant across every transient state.
const footerHeight = 1

// statusNoticeTTL bounds how long transient command feedback ("Copied 12
// characters", "Expanded folded messages") owns the footer's system slot
// before the slot falls back to the persistent notices (update notice, goal
// line, provider hint). Run errors never enter the slot: they
// render as transcript system rows, which remain their only home.
const statusNoticeTTL = 8 * time.Second

// footerNoticeKind identifies which source currently owns the system slot so
// the renderer can style it without re-deriving state.
type footerNoticeKind int

const (
	noticeNone footerNoticeKind = iota
	noticeConnection
	noticeFeedback
	noticeCopy
	noticeUpdate
	noticeGoal
	noticeProvider
)

// footerData is the pure, presentation-free description of the status bar
// under the composer. model.footerData derives it in one place so the layout
// math and the renderer can never disagree, and renderFooter stays a pure
// function of this struct.
type dockPillKind int

const (
	pillAgents dockPillKind = iota
	pillWorking
	pillJobs
	pillWatches
	pillUnread
)

type dockPill struct {
	kind  dockPillKind
	label string
}

type footerData struct {
	width          int
	spinner        string
	dockMode       dockMode
	dockPillIndex  int
	runningAgents  int
	activeRunning  bool
	backgroundJobs int
	watches        int
	unread         int
	status         string // tokens · effort, right-aligned
	system         string
	systemKind     footerNoticeKind
}

// footerData snapshots everything the footer renders. Activity badges only
// appear while the BEAM connection is healthy; the right slot multiplexes
// ephemeral client/UI state by priority via systemSlot.
func (m model) footerData(now time.Time) footerData {
	d := footerData{
		width:         m.contentWidth(),
		spinner:       spinnerFrames[m.spinnerFrame%len(spinnerFrames)],
		dockMode:      m.dockMode,
		dockPillIndex: m.dockPillIndex,
	}
	if m.beamStatus() == "" {
		d.runningAgents = m.runningAgentCount()
		d.activeRunning = m.activeAgentIsRunning()
		d.backgroundJobs = m.backgroundJobCount()
		d.watches = m.watchCount()
		d.unread = m.unreadMessageCount()
	}
	if m.displayedAgentID != "" && m.beamStatus() == "" {
		d.status = m.footerStatusLine()
	}
	d.system, d.systemKind = m.systemSlot(now)
	return d
}

// systemSlot picks the single message the footer's right slot shows, by
// priority: connection/retrieval state > fresh transient command feedback
// (trackStatus stamps m.status changes; failure envelopes are excluded there)
// > update notice > goal line > provider hint. The stopped banner keeps its
// historical behavior — while the
// BEAM is down, the disconnect row suppresses every lower-priority notice.
func (m model) systemSlot(now time.Time) (string, footerNoticeKind) {
	if m.beamStatus() != "" {
		if m.updateRestarting {
			return updateRestartingStatus, noticeConnection
		}
		return "BEAM disconnected · /daemon restart", noticeConnection
	}
	frame := spinnerFrames[m.spinnerFrame%len(spinnerFrames)]
	// Connecting… is the top-bar status, not a notice. Retrieving an
	// existing conversation still occupies this slot for tests/callers
	// that inspect systemSlot; the painted chrome uses the toast overlay.
	if m.retrieving && m.activeAgentID != "" && !m.creatingAgent {
		return frame + " Retrieving…", noticeConnection
	}
	if m.queueSyncVisible {
		return "syncing…", noticeFeedback
	}
	if m.status != "" && !m.statusChangedAt.IsZero() && now.Sub(m.statusChangedAt) < noticeTTL(m.status) {
		// Copy confirmations are their own class (the shared "Copied" prefix,
		// exactly as noticeTTL derives it) so the renderer can paint them as
		// completed work rather than neutral feedback.
		if strings.HasPrefix(m.status, "Copied") {
			return m.status, noticeCopy
		}
		return m.status, noticeFeedback
	}
	if m.updateReady {
		return updateReadyNotice, noticeUpdate
	}
	if m.updateAvailable != "" && !m.updating {
		return m.updateAvailable + " available — /update to install", noticeUpdate
	}
	if m.goal != "" || (m.goalStatus != "" && m.goalStatus != "none") {
		return goalStatusLine(m.goal, m.goalStatus, m.goalTurns), noticeGoal
	}
	if hint := m.unavailableProviderHint(); hint != "" {
		return hint, noticeProvider
	}
	return "", noticeNone
}

// rows is the footer's exact height; updateConversationHeight budgets from it.
// It is deliberately constant: transient state must never resize the viewport.
func (d footerData) rows() int { return footerHeight }

// titleVariants lists the footer's left side from most to least detailed.
// Drop order under narrow widths: background jobs first, then the unread
// badge — Agents ← survives longest and is truncated only as a last
// resort. Fleet working count lives on the top bar next to the agent
// name, not here.
// footerBrand is the shared left cluster on the conversation footer and
// every overlay navbar: white Agents ←, never the red Brood Agent label.
func footerBrand() string {
	return bodyStyle.Render("Agents") + hintStyle.Render(" ←")
}

func (d footerData) workingPillLabel() (string, string) {
	label := formatWorkingCount(d.runningAgents)
	if d.runningAgents == 1 && d.activeRunning {
		label = "working"
	}
	spinner := d.spinner
	if spinner == "" {
		spinner = spinnerFrames[0]
	}
	return spinner, label
}

func (d footerData) dockPills() []dockPill {
	pills := []dockPill{{kind: pillAgents, label: "Agents ←"}}
	if d.backgroundJobs > 0 {
		pills = append(pills, dockPill{kind: pillJobs, label: plural(d.backgroundJobs, "job", "jobs")})
	}
	if d.watches > 0 {
		pills = append(pills, dockPill{kind: pillWatches, label: plural(d.watches, "watch", "watches")})
	}
	if d.unread > 0 {
		pills = append(pills, dockPill{kind: pillUnread, label: fmt.Sprintf("→ %d unread", d.unread)})
	}
	if d.runningAgents > 0 {
		spinner, label := d.workingPillLabel()
		pills = append(pills, dockPill{kind: pillWorking, label: spinner + " " + label})
	}
	return pills
}

func (m model) dockPills() []dockPill {
	return m.footerData(time.Now()).dockPills()
}

func (d footerData) renderPill(pill dockPill, focused bool) string {
	if focused {
		return userMessageStyle.Bold(true).Render(" " + pill.label + " ")
	}
	switch pill.kind {
	case pillAgents:
		return " " + bodyStyle.Render("Agents") + hintStyle.Render(" ← ")
	case pillWorking:
		spinner, label := d.workingPillLabel()
		return " " + agentWorkingStyle.Render(spinner) + hintStyle.Render(" "+label+" ")
	case pillUnread:
		return agentUnreadStyle.Render(" " + pill.label + " ")
	default:
		return hintStyle.Render(" " + pill.label + " ")
	}
}

func (d footerData) titleVariants() []string {
	pills := d.dockPills()
	sep := offsetStyle.Render("·")
	if d.dockMode == dockPillFocused {
		focusIdx := clamp(d.dockPillIndex, 0, max(0, len(pills)-1))
		rendered := make([]string, len(pills))
		for i, p := range pills {
			rendered[i] = d.renderPill(p, i == focusIdx)
		}
		variants := []string{strings.Join(rendered, sep)}
		if focusIdx > 0 {
			variants = append(variants, rendered[0]+sep+rendered[focusIdx])
		}
		variants = append(variants, rendered[focusIdx])
		return variants
	}

	byKind := make(map[dockPillKind]string, len(pills))
	for _, p := range pills {
		byKind[p.kind] = d.renderPill(p, false)
	}
	joinKinds := func(kinds ...dockPillKind) string {
		parts := make([]string, 0, len(kinds))
		for _, k := range kinds {
			if s, ok := byKind[k]; ok {
				parts = append(parts, s)
			}
		}
		return strings.Join(parts, sep)
	}
	return []string{
		joinKinds(pillAgents, pillJobs, pillWatches, pillUnread, pillWorking),
		joinKinds(pillAgents, pillJobs, pillUnread, pillWorking),
		joinKinds(pillAgents, pillUnread, pillWorking),
		joinKinds(pillAgents, pillUnread),
		joinKinds(pillAgents),
	}
}

// renderFooter renders the status bar as exactly one row: white Agents ←
// and jobs/unread badges on the left; fast, percent, and tokens on the right.
// Effort lives on the composer box; the plan tally lives on the activity
// bar; fleet working count lives on the top bar. Transient notices are a
// top-right toast overlay (toast.go), not chrome.
func renderFooter(d footerData) string {
	statusWidth := lipgloss.Width(d.status)
	variants := d.titleVariants()
	title := variants[len(variants)-1]
	for _, variant := range variants {
		if d.status == "" || lipgloss.Width(variant)+1+statusWidth <= d.width {
			title = variant
			break
		}
	}
	title = xansi.Truncate(title, max(1, d.width-1), "…")
	available := max(1, d.width-lipgloss.Width(title))
	status := styleFooterStatus(xansi.Truncate(d.status, available, "…"))
	return title + lipgloss.NewStyle().Width(available).Align(lipgloss.Right).Render(status)
}

// styleFooterStatus paints the Fast Mode label in brand red so it reads
// like the Brood Agent mark, and leaves percent/tokens in the quieter
// hint gray. The data string stays plain; this is the view layer.
func styleFooterStatus(status string) string {
	if status == "" {
		return ""
	}
	const label = "fast"
	if status == label {
		return userStyle.Render(label)
	}
	if rest, ok := strings.CutPrefix(status, label+" · "); ok {
		return userStyle.Render(label) + hintStyle.Render(" · "+rest)
	}
	return hintStyle.Render(status)
}

// tickerData is the pure description of the generation activity line: the
// spinner/label, elapsed time, and token count all read left-to-right after
// the spinner. The scrolled-off-bottom indicator lives in the transcript
// gridline (view.go), not here.
type tickerData struct {
	width      int
	generating bool
	base       string // spinner plus coarse label ("" label while streaming)
	elapsed    string
	tokens     string
	tally      string // "1/5 done" when a plan exists
	goal       string // active goal summary when set
}

func (m model) tickerData(now time.Time) tickerData {
	d := tickerData{width: m.contentWidth()}
	if m.beamStatus() == "" && m.hasStandingGoal() {
		d.goal = goalStatusLine(m.goal, m.goalStatus, m.goalTurns)
	}
	if m.isGenerating() {
		d.generating = true
		d.base, d.elapsed, d.tokens = m.generationStatusParts(now)
		return d
	}
	if m.activeCompacting() {
		d.generating = true
		started := m.compactingStarted
		if started.IsZero() {
			started = now
		}
		frame := spinnerFrames[m.spinnerFrame%len(spinnerFrames)]
		d.base = frame + " Compacting…"
		d.elapsed = now.Sub(started).Round(time.Second).String()
		return d
	}
	return d
}

// renderTicker lays out the activity bar: spinner/label/elapsed/tokens on
// the left and the plan tally / goal on the right. Idle plans or standing goals still
// get this row so they stay anchored above the composer without overlaying the transcript.
func renderTicker(d tickerData) string {
	if !d.generating && d.tally == "" && d.goal == "" {
		return ""
	}
	// Sit the spinner on the conversation glyph column so progress,
	// tools, and the plan share one vertical line.
	right := ""
	if d.goal != "" {
		goal := hintStyle.Render(d.goal)
		right = goal
	}
	if d.tally != "" {
		tally := completionStyle.Render(d.tally)
		if right != "" {
			right += "  " + tally
		} else {
			right = tally
		}
	}
	rightWidth := lipgloss.Width(right)
	budget := max(1, d.width-transcriptGutter)
	if rightWidth > 0 && budget > rightWidth+1 {
		budget -= rightWidth + 1
	}
	row := ""
	if d.generating {
		left := d.base
		if d.elapsed != "" {
			left += " · " + d.elapsed
		}
		if d.tokens != "" && lipgloss.Width(left+" · "+d.tokens) <= budget {
			left += " · " + d.tokens
		}
		leftRendered := hintStyle.Render(xansi.Truncate(left, budget, "…"))
		row = shiftTranscriptGutter(leftRendered)
	}
	if right == "" {
		return row + strings.Repeat(" ", max(0, d.width-lipgloss.Width(row)))
	}
	gap := max(1, d.width-lipgloss.Width(row)-rightWidth)
	if row == "" {
		gap = max(0, d.width-rightWidth)
	}
	return row + strings.Repeat(" ", gap) + right
}

// noticeTTL picks the system-slot lifetime by notice class: copy confirmations

// (every register's notice starts with "Copied") decay in copyNoticeTTL, all
// other transient feedback keeps statusNoticeTTL.
func noticeTTL(status string) time.Duration {
	if strings.HasPrefix(status, "Copied") {
		return copyNoticeTTL
	}
	return statusNoticeTTL
}
