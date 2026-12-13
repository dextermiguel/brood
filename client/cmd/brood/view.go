package main

import (
	glamour "charm.land/glamour/v2"
	"charm.land/glamour/v2/styles"
	"fmt"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"strings"
	"time"
)

// transcriptRuleGap separates the newest conversation line from bottom chrome.
const transcriptRuleGap = 1

// The activity ticker reserves a row only for live work or a standing goal.
func (m model) hasStandingGoal() bool {
	return m.goal != "" && m.goalStatus != "" && m.goalStatus != "none"
}

func (m model) activityRows() int {
	if m.isGenerating() || m.activeCompacting() || (m.beamStatus() == "" && m.hasStandingGoal()) {
		return 1
	}
	return 0
}

// pendingMaxRows bounds the bottom dock so queued work remains visible without
// allowing it to consume the transcript. Each lane always retains an action
// summary; additional messages fold into that summary when space is tight.
const pendingMaxRows = 6

// statusRows is the footer's height. It is a constant: the footer's right
// slot multiplexes transient notices instead of adding rows, so the frame
// stays exactly as tall as the window across every transient state.
func (m model) statusRows() int {
	return footerHeight
}

// framePadX is the one-column gutter on the left and right of the terminal.
// framePadBottom is the one-row gutter under the footer. The top edge stays
// flush so the top bar keeps its existing separator row.
const (
	framePadX      = 1
	framePadBottom = 1
)

func (m model) contentWidth() int {
	if m.width <= 0 {
		return 1
	}
	return max(1, m.width-2*framePadX)
}

func (m model) contentHeight() int {
	if m.height <= 0 {
		return 1
	}
	return max(1, m.height-framePadBottom)
}

// padFrame insets the painted frame: one column on each side and one blank
// row under the footer. Layout has already reserved those cells.
func (m model) padFrame(view string) string {
	if m.width <= 0 || m.height <= 0 {
		return view
	}
	width := m.width
	inner := m.contentWidth()
	lines := strings.Split(view, "\n")
	padded := make([]string, 0, len(lines)+1)
	left := strings.Repeat(" ", framePadX)
	right := strings.Repeat(" ", framePadX)
	for _, line := range lines {
		padded = append(padded, left+fitLine(line, inner)+right)
	}
	for len(padded) < m.contentHeight() {
		padded = append(padded, strings.Repeat(" ", width))
	}
	if len(padded) > m.contentHeight() {
		padded = padded[:m.contentHeight()]
	}
	padded = append(padded, strings.Repeat(" ", width))
	return strings.Join(padded, "\n")
}

// chromeRows is the single derivation point for every fixed row around the
// transcript: the top bar, the transcript spacer, the footer, the command menu, the
// activity ticker, and the pinned todo plan. updateConversationHeight,
// pendingHeight, and the composer's growth budget all subtract from it, so
// the frame can never disagree with itself about the viewport's share.
func (m model) chromeRows() int {
	return m.fixedChromeRows() + m.commandMenuRows()
}

// fixedChromeRows counts the chrome that never negotiates for space: the top
// bar, the transcript spacer, the footer, the activity ticker (reserved
// only while a run is live), and the pinned plan. Composer box borders are
// counted in composerRows, not here.
func (m model) fixedChromeRows() int {
	// Inline mode prints the top bar once into scrollback instead of
	// repainting it, so the live frame does not reserve its rows (inline.go).
	top := topBarHeight
	if m.inline {
		top = 0
	}
	if m.inputPanelActive() {
		// The pending-ask panel converts the bottom area into the answer
		// tool: it replaces the activity block, plan, attachment chips,
		// pending dock, menu, and composer while a question is active.
		return top + transcriptRuleGap + 1 + m.statusRows() + m.inputPanelRows() + framePadBottom
	}
	// The composer box owns its borders through composerRows.
	return top + transcriptRuleGap + m.statusRows() + m.activityRows() + m.activityPlanGap() + m.todoHeight() + m.attachmentRows() + framePadBottom
}

// composerRows is the composer's share of the frame; zero while the question
// panel owns the bottom area, so picker geometry never reserves rows for a
// composer the frame does not draw.
func (m model) composerRows() int {
	if m.inputPanelActive() {
		return 0
	}
	if m.dockMode == dockDrawerOpen {
		return m.jobsDrawerRows() + composerStatusGap
	}
	return m.composer.Height() + composerBoxRows + composerStatusGap
}

// commandMenuRows is the exact number of command-menu rows the frame both
// reserves and renders. commandMenuHeight is intrinsic — a bare "/" matches
// every command — so it is bounded by the rows left after the rest of the
// chrome, the composer, and one transcript row; an unbounded menu built a
// frame taller than the window and scrolled the whole screen away.
func (m model) commandMenuRows() int {
	if m.inputPanelActive() || m.dockMode == dockDrawerOpen {
		return 0
	}
	intrinsic := m.commandMenuHeight()
	if intrinsic == 0 {
		intrinsic = m.mentionMenuHeight()
	}
	if intrinsic <= 0 || m.height <= 0 {
		return max(0, intrinsic)
	}
	return min(intrinsic, max(0, m.height-m.fixedChromeRows()-m.composerRows()-1))
}

// transcriptRows is the frame's own answer for the transcript's share of the
// window. updateConversationHeight stores the same number on the viewport, but
// the frame recomputes it so a chrome change that skipped a relayout (a slash
// command closing its menu, a transient status row) cannot make the rendered
// frame taller or shorter than the window.
func (m model) transcriptRows() int {
	return max(1, m.height-m.composerRows()-m.chromeRows()-m.pendingHeight())
}

// transcriptFrame renders the viewport at exactly transcriptRows rows, keeping
// the newest content on the last row: rows are added or dropped at the top, so
// chrome appearing and disappearing never shifts the text under the reader's
// eye and never changes the frame's height.
func (m model) transcriptFrame() string {
	rows := m.transcriptRows()
	if m.conversation.Height == rows {
		return m.conversation.View()
	}
	// The stored height is stale: an update path changed chrome without
	// re-laying out. m is a copy, so the frame re-anchors the viewport for
	// this render — cheaply, by re-slicing content the viewport already
	// holds — instead of rendering a frame that does not fit its window.
	content := m.transcriptPadding + strings.Count(m.transcript, "\n") + 1
	m.conversation.Height = rows
	m.conversation.SetYOffset(stickYOffset(m.pinnedToBottom, content, rows, m.conversation.YOffset))
	lines := strings.Split(m.conversation.View(), "\n")
	if content < rows && len(lines) > content {
		// A viewport taller than its content fills the bottom; the transcript
		// is bottom-anchored, so that filler belongs above it.
		lines = lines[:content]
	}
	if len(lines) > rows {
		lines = lines[len(lines)-rows:]
	}
	if len(lines) < rows {
		return strings.Repeat("\n", rows-len(lines)) + strings.Join(lines, "\n")
	}
	return strings.Join(lines, "\n")
}

func (m *model) updateConversationHeight() {
	if m.height <= 0 {
		return
	}
	m.conversation.Height = max(1, m.height-m.composerRows()-m.chromeRows()-m.pendingHeight())
}

// pendingHeight returns the exact number of rows the pending dock may occupy in
// the current frame. The transcript always keeps at least one row.
func (m model) pendingHeight() int {
	intrinsic := m.pendingIntrinsicHeight()
	if intrinsic == 0 || m.height <= 0 {
		return intrinsic
	}
	fixed := m.chromeRows() + m.composerRows() + 1
	return min(intrinsic, max(0, m.height-fixed))
}

func (m model) pendingIntrinsicHeight() int {
	if m.inputPanelActive() {
		return 0
	}
	count := m.pendingItemCount()
	if count == 0 {
		return 0
	}
	// One trailing blank so the plan (or ticker) is not flush against the queue.
	return min(count+1, pendingMaxRows)
}

// layoutConversation assigns the transcript the rows left after chrome, then
// re-applies stickiness from pinnedToBottom. Call after any chrome height input
// changes (composer, todos, status rows, command menu, window size).
func (m *model) layoutConversation() {
	m.updateConversationHeight()
	// The viewport height feeds the bottom-anchor padding, so a chrome change
	// (composer growth, todos, status rows) must re-pad before re-sticking.
	m.applyTranscriptPadding()
	m.syncPinnedScroll()
}

// syncPinnedScroll keeps the viewport glued to the bottom while pinned, and
// clamps a past-bottom offset when the user has scrolled up and chrome shrinks.
func (m *model) syncPinnedScroll() {
	if m.pinnedToBottom {
		m.conversation.GotoBottom()
		return
	}
	m.conversation.SetYOffset(m.conversation.YOffset)
}

// noteUserScroll records follow-mode after an intentional scroll gesture.
func (m *model) noteUserScroll() {
	m.pinnedToBottom = m.conversation.AtBottom()
	m.summaryJumpActive = false
}

func (m model) moreAboveGridline() string {
	label := "▲ older messages"
	if m.historyLoading {
		label = "▲ loading earlier…"
	}
	return centeredGridline(m.contentWidth(), label)
}

// stickYOffset is the pure scroll math behind syncPinnedScroll: when pinned,
// sit on the last page; otherwise keep the current offset clamped into range.
func stickYOffset(pinned bool, contentLines, viewportHeight, yOffset int) int {
	maxOffset := max(0, contentLines-viewportHeight)
	if pinned {
		return maxOffset
	}
	return clamp(yOffset, 0, maxOffset)
}

// todoVisibleRows is how many plan item rows the block fills whenever the
// plan is long enough. Remaining work alone is not enough: a finished item
// always sits above the current one, and spare rows backfill older
// completions. A single leftover task is shown instead of folded.
const todoVisibleRows = 4

// todoHeight reserves exactly the rows renderTodos will occupy.
func (m model) todoHeight() int {
	block := m.renderTodos()
	if block == "" {
		return 0
	}
	return strings.Count(block, "\n") + 1
}

// todoProgressLabel is the last TODO item's right-aligned tally ("1/5 done"). Empty when
// there is no plan so the bar does not invent a count.
func (m model) todoProgressLabel() string {
	if len(m.todos) == 0 {
		return ""
	}
	done := 0
	for _, item := range m.todos {
		if item.Done {
			done++
		}
	}
	return fmt.Sprintf("%d/%d done", done, len(m.todos))
}

// footerStatusLine is the footer's right slot: fast, then percent, then tokens.
// The plan tally lives beside the last TODO item; provider, model, effort, and
// permission sit on the composer box.
func (m model) footerStatusLine() string {
	return m.topBarData().contextBarStatus()
}

func upperGridline(width int) string {
	// A blank row, not a rule: TODO/queue chrome keeps the same height
	// so the transcript does not jump when those blocks appear.
	return strings.Repeat(" ", max(1, width))
}

// moreBelowGridline paints a borderless scroll hint in the transcript spacer.
func (m model) moreBelowGridline() string {
	return lipgloss.PlaceHorizontal(m.contentWidth(), lipgloss.Center, hintStyle.Render("▼ more below"))
}

// activityPlanGap separates the visible ticker from the visible TODO list.
func (m model) activityPlanGap() int {
	if m.activityRows() > 0 && m.todoHeight() > 0 {
		return 1
	}
	return 0
}

func (m model) conversationGridline() string {
	if !m.pinnedToBottom {
		return m.moreBelowGridline()
	}
	return ""
}

// centeredGridline embeds a label mid-divider, filling the remaining width
// with dashes on both sides; widths too narrow for the label degrade to the
// truncated label alone rather than overflowing the row.
func centeredGridline(width int, label string) string {
	rendered := hintStyle.Render(" " + label + " ")
	labelWidth := lipgloss.Width(rendered)
	if labelWidth >= width {
		return xansi.Truncate(rendered, width, "…")
	}
	left := (width - labelWidth) / 2
	return divider.Render(strings.Repeat("─", left)) + rendered + divider.Render(strings.Repeat("─", width-labelWidth-left))
}

// withMoreBelowGridline swaps a block's leading plain gridline for the
// scrolled-off-bottom indicator; blocks that do not start with the shared
// gridline are returned untouched.
func (m model) withMoreBelowGridline(block string) (string, bool) {
	head, rest, found := strings.Cut(block, "\n")
	if !found || head != upperGridline(m.contentWidth()) {
		return block, false
	}
	return m.moreBelowGridline() + "\n" + rest, true
}

// renderTodos pins the plan above the composer: no header — the tally lives
// on the activity bar next to the live ticker. The window is four item rows. A
// finished item always sits above the current one when any work is done,
// leftover rows backfill older completions, and a single leftover task is
// shown rather than folded into "… +1 more".
func (m model) renderTodos() string {
	if len(m.todos) == 0 || m.todosCollapsed || m.dockMode == dockDrawerOpen {
		return ""
	}
	open := make([]todoItem, 0, len(m.todos))
	finished := make([]todoItem, 0, len(m.todos))
	for _, item := range m.todos {
		if item.Done {
			finished = append(finished, item)
		} else {
			open = append(open, item)
		}
	}
	width := m.contentWidth()
	budget := max(1, width-transcriptGutter)

	if len(open) == 0 {
		line := todoDoneStyle.Render("✓ ") + offsetStyle.Render(xansi.Truncate(m.todoProgressLabel(), max(1, budget-2), "…"))
		return shiftTranscriptGutter(xansi.Truncate(line, budget, "…"))
	}

	var items []todoItem
	fold := 0
	{
		history := lastTodoItems(finished, 1)
		body := open
		capacity := max(0, todoVisibleRows-len(history))
		shown := body
		if len(body) > capacity {
			shown = body[:capacity]
			fold = len(body) - capacity
			if fold == 1 {
				shown = body
				fold = 0
			}
		}
		if fold == 0 {
			if extra := max(0, todoVisibleRows-len(history)-len(shown)); extra > 0 && len(finished) > len(history) {
				history = append(lastTodoItems(finished[:len(finished)-len(history)], extra), history...)
			}
		}
		items = append(history, shown...)
	}

	lines := make([]string, 0, len(items)+1)
	current := true
	for index, item := range items {
		indent := ""
		if item.Depth > 0 {
			indent = strings.Repeat("  ", min(item.Depth, 4))
		}
		line := ""
		switch {
		case item.Done:
			line = indent + todoDoneStyle.Render("✓ ") + todoHeaderStyle.Render(item.Task)
		case current:
			current = false
			badge := ""
			if priorityStyle, ok := priorityStyles[item.Priority]; ok {
				badge = priorityStyle.Render(item.Priority) + " "
			}
			line = indent + todoCurrentStyle.Render("● ") + badge + todoTaskStyle.Render(item.Task)
		default:
			badge := ""
			if priorityStyle, ok := priorityStyles[item.Priority]; ok {
				badge = priorityStyle.Render(item.Priority) + " "
			}
			line = indent + todoPendingStyle.Render("○ ") + badge + item.Task
		}
		if index == len(items)-1 {
			tallyStyle := hintStyle
			for _, task := range m.todos {
				if task.Done {
					tallyStyle = completionStyle
					break
				}
			}
			tally := tallyStyle.Render(xansi.Truncate(m.todoProgressLabel(), budget, "…"))
			leftBudget := max(0, budget-lipgloss.Width(tally)-1)
			if leftBudget == 0 {
				line = ""
			} else {
				line = xansi.Truncate(line, leftBudget, "…")
			}
			line += strings.Repeat(" ", max(0, budget-lipgloss.Width(line)-lipgloss.Width(tally))) + tally
		}
		lines = append(lines, xansi.Truncate(line, budget, "…"))
	}
	if fold > 0 {
		lines = append(lines, xansi.Truncate(todoHeaderStyle.Render(fmt.Sprintf("… +%d more", fold)), budget, "…"))
	}
	return shiftTranscriptGutter(strings.Join(lines, "\n"))
}

func lastTodoItems(items []todoItem, n int) []todoItem {
	if n <= 0 || len(items) == 0 {
		return nil
	}
	if n >= len(items) {
		return items
	}
	return items[len(items)-n:]
}

func (m model) pendingItemCount() int {
	if m.inputPanelActive() {
		return 0
	}
	return userSteerCount(m.steerInbox) + len(m.queuedInbox)
}

// overlayNavbar is the shared brand line every full-screen overlay pins to
// its bottom row: the same white Agents ← cluster the conversation footer
// uses, with contextual detail flush right. Brood Agent branding lives on
// the top bar, not here.
func (m model) overlayNavbar(screen, right string) string {
	_ = screen
	width := m.listWidth()
	left := footerBrand()
	rendered := hintStyle.Render(right)
	available := max(1, width-lipgloss.Width(rendered))
	left = xansi.Truncate(left, available, "…")
	return left + lipgloss.NewStyle().Width(max(1, width-lipgloss.Width(left))).Align(lipgloss.Right).Render(rendered)
}

// overlayFrame lays out overlay content inside the same chrome the
// conversation uses: the top bar, a blank separator, the list, then the
// bottom-pinned rule/hints/navbar. Switching to the agent list must not
// move the brand line or swap its color. Notices stay off this chrome.
func (m model) overlayFrame(rows []string, selectedRow int, hints, screen, right string, warnings ...string) string {
	width := m.listWidth()
	footer := []string{divider.Render(strings.Repeat("─", max(1, width)))}
	for _, warning := range warnings {
		footer = append(footer, toolRunningStyle.Render(xansi.Truncate(warning, max(1, width), "…")))
	}
	footer = append(footer, hintStyle.Render(xansi.Truncate(hints, max(1, width), "…")), m.overlayNavbar(screen, right))

	header := []string{}
	if !m.inline {
		header = []string{renderTopBar(m.topBarData()), ""}
	}

	height := m.contentHeight()
	if m.height <= 0 {
		height = 24
	}
	visible := max(1, height-len(header)-len(footer))
	if len(rows) > visible {
		offset := clamp(selectedRow-visible/2, 0, len(rows)-visible)
		rows = rows[offset : offset+visible]
	}
	// Inline overlays grow downward in the live region: padding a short list up
	// to the full window would push the printed history off the screen.
	if len(rows) < visible && !m.inline {
		rows = append(make([]string, visible-len(rows), visible), rows...)
	}
	return strings.Join(append(append(header, rows...), footer...), "\n")
}

func (m *model) resize() {
	if m.width <= 0 || m.height <= 0 {
		return
	}
	// The textarea lives inside the composer box: two borders and a one-column
	// gutter on each side. The right border occupies the terminal's last
	// column, so the cursor never paints there and cannot trigger auto-wrap.
	inner := m.contentWidth()
	m.composer.SetWidth(composerInnerWidth(inner))
	m.agentSearch.Width = max(1, inner-2)
	m.conversation.Width = inner
	m.markdownRenderer = newMarkdownRenderer(inner)
	// A resize rewraps the draft, so the composer height has to be recomputed
	// before the transcript claims the remaining rows.
	m.syncComposerHeight()
	m.updateConversationHeight()
	m.ready = true
	// Width-dependent wrapping and markdown output are no longer valid.
	m.renderedMessages = nil
	m.clearMarkdownCheckpoint()
	m.refreshConversation()
	m.syncPinnedScroll()
}

func oneLinePreview(text string, width int) string {
	text = strings.Join(strings.Fields(text), " ")
	runes := []rune(text)
	if len(runes) <= width {
		return text
	}
	if width <= 1 {
		return string(runes[:width])
	}
	return string(runes[:width-1]) + "…"
}

// wrapPlain word-wraps plain or styled text to a display-cell budget,
// breaking unspaced runs (rules, URLs) that exceed the limit. It measures
// display width and skips ANSI escapes, so styled or wide-rune lines are
// never cut on invisible bytes.
func wrapPlain(text string, width int) string {
	if width < 1 {
		return text
	}
	return xansi.Wrap(strings.ReplaceAll(text, "\r\n", "\n"), width, "")
}

// hardBreakListParagraphs works around glamour fusing sibling paragraphs
// inside a loose list item with no separator (charmbracelet/glamour#167,
// still present in v2.0.1): a blank line between two continuation chunks of
// the same list item becomes a hard line break, so the chunks render as
// separate lines instead of gluing ("setting" + URL + "Under…" into one).
func hardBreakListParagraphs(markdown string) string {
	lines := strings.Split(strings.ReplaceAll(markdown, "\r\n", "\n"), "\n")
	out := make([]string, 0, len(lines))
	itemIndent := -1 // continuation column of the innermost open list item
	inFence := false
	for i, line := range lines {
		trimmed := strings.TrimLeft(line, " \t")
		indent := len(line) - len(trimmed)
		switch {
		case strings.HasPrefix(trimmed, "```") || strings.HasPrefix(trimmed, "~~~"):
			inFence = !inFence
		case inFence:
		case listMarkerWidth(trimmed) > 0:
			itemIndent = indent + listMarkerWidth(trimmed)
		case trimmed == "":
			if itemIndent > 0 && i+1 < len(lines) && len(out) > 0 && strings.TrimSpace(out[len(out)-1]) != "" {
				next := strings.TrimLeft(lines[i+1], " \t")
				nextIndent := len(lines[i+1]) - len(next)
				if next != "" && nextIndent >= itemIndent && listMarkerWidth(next) == 0 {
					if !strings.HasSuffix(out[len(out)-1], "\\") {
						out[len(out)-1] += "\\"
					}
					continue // drop the paragraph break: the hard break separates
				}
			}
		case indent < itemIndent:
			itemIndent = -1 // dedented past the item: list context closed
		}
		out = append(out, line)
	}
	return strings.Join(out, "\n")
}

// listMarkerWidth returns the width of a leading list marker ("- ", "3. ")
// including trailing spaces, or 0 when the line opens no list item.
func listMarkerWidth(trimmed string) int {
	marker := 0
	if len(trimmed) > 0 && strings.ContainsRune("-*+", rune(trimmed[0])) {
		marker = 1
	} else {
		digits := 0
		for digits < len(trimmed) && digits < 9 && trimmed[digits] >= '0' && trimmed[digits] <= '9' {
			digits++
		}
		if digits > 0 && digits < len(trimmed) && (trimmed[digits] == '.' || trimmed[digits] == ')') {
			marker = digits + 1
		}
	}
	if marker == 0 || marker >= len(trimmed) || trimmed[marker] != ' ' {
		return 0
	}
	for marker < len(trimmed) && trimmed[marker] == ' ' {
		marker++
	}
	return marker
}

// clampOverflowingLines hard-wraps only rendered lines that overflow the
// viewport — long code or diagram lines glamour preserves verbatim, or
// unbreakable tokens like URLs — leaving glamour's own word-wrapped prose
// untouched so it reflows as one wrapper intended.
func clampOverflowingLines(text string, width int) string {
	if width < 1 {
		return text
	}
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		if xansi.StringWidth(line) > width {
			lines[i] = xansi.Hardwrap(line, width, true)
		}
	}
	return strings.Join(lines, "\n")
}

func newMarkdownRenderer(width int) *glamour.TermRenderer {
	// Glamour's dark theme defaults to a document margin, which looks like an
	// unwanted assistant-message gutter inside a viewport.
	style := styles.DarkStyleConfig
	margin := uint(0)
	style.Document.Margin = &margin
	// Glamour's dark preset colors inline assistant code red. Reserve red for
	// failures and make prose code a quiet, high-contrast neutral instead.
	codeColor, codeBackground := "255", "238"
	style.Code.Color = &codeColor
	style.Code.BackgroundColor = &codeBackground
	// Glamour's dark preset headings are blue with a purple H1 banner. Pull them
	// onto the brand accent, and drop the literal hash prefixes — weight and
	// color already say "heading".
	headingColor, h1Color, h1Background := accentColor, "231", accentDeep
	style.Heading.Color = &headingColor
	style.H1.Color = &h1Color
	style.H1.BackgroundColor = &h1Background
	style.H2.Prefix = ""
	style.H3.Prefix = ""
	style.H4.Prefix = ""
	style.H5.Prefix = ""
	style.H6.Prefix = ""
	linkColor, linkTextColor := accentColor, successColor
	style.Link.Color = &linkColor
	style.LinkText.Color = &linkTextColor
	// Fenced code shares the tool-call preview's chroma theme so eval previews
	// and markdown code blocks read as one system.
	style.CodeBlock.Chroma = nil
	style.CodeBlock.Theme = "dracula"
	// Wrap to the prose column so a later prefixTranscript indent
	// lands assistant text on the same column as the composer.
	renderer, err := glamour.NewTermRenderer(
		glamour.WithStyles(style),
		glamour.WithChromaFormatter("terminal256"),
		glamour.WithWordWrap(max(1, width-transcriptAlign)),
	)
	if err != nil {
		return nil
	}
	return renderer
}

func (m *model) renderMarkdown(markdown string) string {
	// Glamour is the only wrapper for prose: pre-wrapping the raw source
	// counted invisible syntax, corrupted link markup, and pinned newlines
	// glamour could not reflow — the orphan one-word-line defect. Overlong
	// unbreakable output (code, diagrams, URLs) is clamped after rendering.
	// Streaming replies reuse a frozen prefix so each delta only Glamours the
	// open tail (markdown_stream.go). Settled rows take the one-shot path.
	if m.receiving || m.isGenerating() {
		return m.renderMarkdownStreaming(markdown)
	}
	m.clearMarkdownCheckpoint()
	return m.renderMarkdownFragment(markdown)
}

// refreshFollowingBottom re-renders the transcript and keeps the view pinned to
// the newest content only if follow-mode is still on.
func (m *model) refreshFollowingBottom() {
	// Pending state is bottom chrome rather than transcript content, so every
	// refresh also recomputes the rows available to the viewport.
	m.updateConversationHeight()
	m.refreshConversation()
	m.syncPinnedScroll()
}

func (m *model) refreshConversation() {
	if m.width <= 0 {
		return
	}
	d, memo := deriveConversationAt(m.messages, m.steerInbox, m.renderedMessages, m.renderTranscriptEntryAt)
	m.renderedMessages = memo
	m.conv = d
	m.transcript = renderConversation(d)
	if m.historyOmitted > 0 {
		m.transcript = m.moreAboveGridline() + "\n" + m.transcript
	}
	m.transcriptGen++
	m.applyTranscriptPadding()
}

// Tool calls and reasoning headings form one compact activity log. User and
// assistant prose still get paragraph spacing so conversational turns remain
// visually distinct.
func joinTranscriptEntries(entries, roles []string) string {
	var transcript strings.Builder
	for index, entry := range entries {
		if index > 0 {
			transcript.WriteString(transcriptSeparator(roles[index-1], roles[index]))
		}
		transcript.WriteString(entry)
	}
	return transcript.String()
}

func transcriptSeparator(previous, current string) string {
	if activityRole(previous) && activityRole(current) {
		return "\n"
	}
	return "\n\n"
}

func peerMessageKey(entry message) string {
	if entry.role == "Peer" || entry.role == "PeerSteering" || entry.role == "Sent" {
		return entry.role + "\x00" + entry.body
	}
	if isCompactionSummary(entry) {
		if compactionSummaryDetail(entry.body) != "" {
			return "Summary\x00" + entry.body
		}
		return ""
	}
	if isCompactionMarker(entry) {
		return ""
	}
	// A verbose system note folds like an envelope, so ctrl+p must reach it.
	// Succinct one-line notes return no key: there is nothing to expand.
	if entry.role == "System" {
		if _, detail := systemSummary(systemEntryBody(entry)); detail != "" {
			return "System\x00" + entry.body
		}
	}
	return ""
}

func activityRole(role string) bool {
	return role == "Reasoning" || strings.HasPrefix(role, "Tool")
}

// applyTranscriptPadding bottom-anchors short transcripts: when the rendered
// conversation is shorter than the viewport, blank lines are padded above so
// the newest message sits against the composer instead of floating mid-screen.
func (m *model) applyTranscriptPadding() {
	// Typing runs this on every keystroke via layoutConversation, but the
	// expensive work - re-splitting the whole transcript into viewport rows -
	// only matters when the transcript or the viewport height actually
	// changed. On long conversations that difference is the felt input latency.
	if m.appliedPaddingValid &&
		m.transcriptGen == m.appliedTranscriptGen &&
		m.conversation.Height == m.appliedPaddingHeight {
		return
	}
	m.appliedTranscriptGen = m.transcriptGen
	m.appliedPaddingHeight = m.conversation.Height
	m.appliedPaddingValid = true

	content := m.transcript
	// Inline mode grows downward from the cursor and owns no viewport, so the
	// bottom-anchor padding that keeps a short alt-screen transcript against
	// the composer would only push the live region off the window.
	if m.inline {
		m.transcriptPadding = 0
		m.conversation.SetContent(content)
		return
	}
	m.transcriptPadding = transcriptPaddingRows(strings.Count(content, "\n")+1, m.conversation.Height)
	if m.transcriptPadding > 0 {
		content = strings.Repeat("\n", m.transcriptPadding) + content
	}
	m.conversation.SetContent(content)
}

func (m model) queuedAction() string {
	if len(m.queuedInbox) == 0 || strings.TrimSpace(m.composer.Value()) != "" {
		return ""
	}
	return "queued"
}

func (m model) steerAction() string {
	if strings.TrimSpace(m.composer.Value()) != "" {
		return ""
	}
	if userSteerCount(m.steerInbox) == 0 {
		return ""
	}
	return "steering next"
}

// renderPendingSection builds the bounded bottom dock. Every item occupies one
// physical row; long bodies truncate rather than changing the frame geometry.
func (m *model) renderPendingSection(height int) string {
	if height <= 0 {
		return ""
	}

	steered := make([]message, 0, len(m.steerInbox))
	for _, entry := range m.steerInbox {
		if entry.role != "PeerSteering" {
			steered = append(steered, entry)
		}
	}
	pending := make([]message, 0, len(steered)+len(m.queuedInbox))
	pending = append(pending, steered...)
	pending = append(pending, m.queuedInbox...)
	if len(pending) == 0 {
		return ""
	}

	queueAction := m.queuedAction()
	steerAction := m.steerAction()
	width := m.contentWidth()
	// Queue edit/send is the primary dock action. Advertise unsteer only when
	// that slot is free so item text stays readable on a narrow row.
	action := queueAction
	if action == "" {
		action = steerAction
	}
	if m.queueSyncVisible {
		action = "syncing…"
	}
	budget := max(1, width-transcriptGutter)

	// A one-row squeeze still shows the FIFO head, never a "N queued" banner.
	lines := make([]string, 0, height)
	reserveSpacer := height > 1
	visible := min(len(pending), height)
	if reserveSpacer {
		visible = min(len(pending), height-1)
	}
	digits := len(fmt.Sprintf("%d", len(pending)))
	actionIndex := len(steered)
	if actionIndex >= visible {
		actionIndex = 0
	}
	for index, entry := range pending[:visible] {
		sender, body, injected := injectedMessage(entry.body)
		if !injected {
			body = entry.body
		}
		if sender != "" {
			body = m.agentDisplayName(sender) + " · " + body
		}
		body = strings.Join(strings.Fields(body), " ")
		line := hintStyle.Render(fmt.Sprintf("#%*d ", digits, index+1)) + body
		if hidden := len(pending) - visible; index == visible-1 && hidden > 0 {
			line += fmt.Sprintf(" · … +%d more", hidden)
		}

		right := ""
		rightStyle := hintStyle
		if index < len(steered) {
			right = "▸ steered"
			rightStyle = userStyle
		}
		if index == actionIndex && action != "" {
			if m.queueSyncVisible {
				right = action
				rightStyle = hintStyle
			} else if index < len(steered) && action == steerAction {
				right = "▸ " + action
				rightStyle = userStyle
			} else {
				right = action
				rightStyle = hintStyle
			}
		}
		if right != "" {
			line = rightAnchoredStyledPendingLine(line, right, budget, rightStyle)
		} else {
			line = xansi.Truncate(line, budget, "…")
		}
		lines = append(lines, shiftTranscriptGutter(line))
	}
	if reserveSpacer {
		lines = append(lines, upperGridline(width))
	}
	return strings.Join(lines, "\n")
}

// rightAnchoredPendingLine reserves the right edge for queue controls and gives
// all remaining width to content. Long queue bodies truncate before controls
// move; narrow terminals bound the control text itself rather than overflowing.
func rightAnchoredPendingLine(left, right string, width int) string {
	return rightAnchoredStyledPendingLine(left, right, width, hintStyle)
}

func rightAnchoredStyledPendingLine(left, right string, width int, rightStyle lipgloss.Style) string {
	width = max(1, width)
	right = rightStyle.Render(right)
	if lipgloss.Width(right) >= width {
		return xansi.Truncate(right, width, "…")
	}

	leftWidth := max(0, width-lipgloss.Width(right)-1)
	left = xansi.Truncate(left, leftWidth, "…")
	gap := width - lipgloss.Width(left) - lipgloss.Width(right)
	return left + strings.Repeat(" ", max(1, gap)) + right
}

func (m *model) renderPendingLane(messages []message, height int, state, action string) string {
	if len(messages) == 0 || height <= 0 {
		return ""
	}
	width := m.contentWidth()
	budget := max(1, width-transcriptGutter)
	if height == 1 {
		if state == "queued" {
			text := fmt.Sprintf("%d %s", len(messages), state)
			if action == "" {
				return shiftTranscriptGutter(xansi.Truncate(text, budget, "…"))
			}
			return shiftTranscriptGutter(rightAnchoredPendingLine(text, action, budget))
		}
		return shiftTranscriptGutter(hintStyle.Render(xansi.Truncate(fmt.Sprintf("%d %s · %s", len(messages), state, action), budget, "…")))
	}

	visible := min(len(messages), height-1)
	lines := make([]string, 0, height)
	digits := len(fmt.Sprintf("%d", len(messages)))
	queued := state == "queued"
	if queued {
		lines = append(lines, upperGridline(width))
	}
	for index, entry := range messages[:visible] {
		sender, body, injected := injectedMessage(entry.body)
		if !injected {
			body = entry.body
		}
		if sender != "" {
			body = m.agentDisplayName(sender) + " · " + body
		}
		prefix := fmt.Sprintf("%*d  ", digits, index+1)
		if queued {
			prefix = fmt.Sprintf("#%*d ", digits, index+1)
		}
		body = strings.Join(strings.Fields(body), " ")
		line := hintStyle.Render(prefix) + body
		if queued && index == 0 && action != "" {
			line = rightAnchoredPendingLine(line, action, budget)
		} else {
			if hidden := len(messages) - visible; queued && index == visible-1 && hidden > 0 {
				line += fmt.Sprintf(" · … +%d more", hidden)
			}
			line = xansi.Truncate(line, budget, "…")
		}
		lines = append(lines, shiftTranscriptGutter(line))
	}
	if !queued {
		footer := action
		if hidden := len(messages) - visible; hidden > 0 {
			footer = fmt.Sprintf("… +%d more · %s", hidden, action)
		}
		lines = append(lines, shiftTranscriptGutter(hintStyle.Render(xansi.Truncate(footer, budget, "…"))))
	}
	return strings.Join(lines, "\n")
}

// renderPendingList keeps pending messages visually separate from the settled
// transcript without turning each one into a labeled card. Numbering makes the
// delivery order clear; queued actions sit on the FIFO head they will steer.
func (m *model) renderPendingList(messages []message, footer string) string {
	if len(messages) == 0 {
		return ""
	}

	width := m.contentWidth()
	budget := max(1, width-transcriptGutter)
	digits := len(fmt.Sprintf("%d", len(messages)))
	queued := messages[0].role == "Queued" || messages[0].role == "PeerQueued"
	lines := make([]string, 0, len(messages)+1)
	if queued {
		lines = append(lines, upperGridline(width))
	}
	for index, entry := range messages {
		sender, body, injected := injectedMessage(entry.body)
		if !injected {
			body = entry.body
		}
		if sender != "" {
			body = m.agentDisplayName(sender) + " · " + body
		}

		prefix := fmt.Sprintf("%*d  ", digits, index+1)
		if queued {
			prefix = fmt.Sprintf("#%*d ", digits, index+1)
		}
		if queued && index == 0 && footer != "" {
			line := rightAnchoredPendingLine(hintStyle.Render(prefix)+strings.Join(strings.Fields(body), " "), footer, budget)
			lines = append(lines, line)
			continue
		}
		indent := strings.Repeat(" ", lipgloss.Width(prefix))
		text := wrapPlain(body, max(1, budget-lipgloss.Width(prefix)))
		text = strings.ReplaceAll(text, "\n", "\n"+indent)
		for _, line := range strings.Split(hintStyle.Render(prefix)+text, "\n") {
			lines = append(lines, xansi.Truncate(line, budget, "…"))
		}
	}
	if !queued {
		lines = append(lines, xansi.Truncate(hintStyle.Render(footer), budget, "…"))
	}
	return shiftTranscriptGutter(strings.Join(lines, "\n"))
}

func (m *model) renderTranscriptEntry(entry message) string {
	return m.renderTranscriptEntryAt(indexOfMessage(m.messages, entry), entry)
}

func (m *model) renderTranscriptEntryAt(index int, entry message) string {
	rendered := m.renderTranscriptEntryKindAt(index, entry)
	// A live copy flash inverts the copied element — the last assistant row —
	// in place; startCopyFlash/expiry invalidate the memo around this state.
	if m.copyFlashSurface == copyFlashTranscript {
		if last, ok := m.lastAssistantMessage(); ok && entry == last {
			return flashReverse(rendered)
		}
	}
	return rendered
}

func (m *model) renderTranscriptEntryKind(entry message) string {
	return m.renderTranscriptEntryKindAt(indexOfMessage(m.messages, entry), entry)
}

func (m *model) renderTranscriptEntryKindAt(index int, entry message) string {
	d := m.transcriptEntryDataAt(index, entry)
	width := m.contentWidth()
	switch d.kind {
	case transcriptTool:
		if index < 0 {
			index = indexOfMessage(m.messages, entry)
		}
		expanded := m.toolCallExpanded(entry, index)
		row := renderToolCall(entry, max(1, width-transcriptGutter), expanded)
		focused := m.focusedTool != "" && m.focusedTool == toolKey(entry, index)
		return prefixToolGutter(row, expanded, focused)
	case transcriptPending:
		if entry.role == "Steering" {
			return m.renderPendingList([]message{entry}, "Sending after the next tool call")
		}
		return m.renderPendingList([]message{entry}, m.queuedAction())
	case transcriptEnvelope:
		if d.expanded && d.markdown {
			header := peerMessageStyle.Render(wrapPrefixedTranscript(foldExpandedGlyph, d.label, width))
			var body string
			if m.markdownRenderer != nil {
				body = m.renderMarkdownFragment(d.body)
			} else {
				body = wrapPlain(d.body, max(1, width-transcriptAlign))
			}
			return header + "\n" + prefixStyledTranscriptRail(body, peerMessageStyle)
		}
		return renderTranscriptEntryData(d, width)
	case transcriptMarkdown:
		// No outer style wrapper: glamour fully styles its own output, and a
		// bold wrapper flickers in and out around glamour's internal ANSI
		// resets, randomly bolding stretches of assistant prose.
		response := prefixTranscript(offsetStyle.Render(assistantGlyph), m.renderMarkdown(d.body))
		if entry.responseStats != "" {
			response += "\n" + prefixTranscript("", offsetStyle.Render(entry.responseStats))
		}
		return response
	default:
		return renderTranscriptEntryData(d, width)
	}
}

// unreadMessageCount totals unread user-visible agents.
// unreadCount intentionally excludes the conversation on screen, subagents,
// and archived conversations, so the navbar only signals actionable agents.
func (m model) unreadMessageCount() int {
	count := 0
	for _, agent := range m.agents {
		// The ambient footer describes this project. Revealing every project
		// in the roster is a deliberate, temporary look at other work; it must
		// not permanently inflate the badge the user reads at a glance.
		if !m.agentInScope(agent) {
			continue
		}
		count += m.unreadCount(agent)
	}
	return count
}

// agentDisplayName resolves an agent id to its registry name, checking the
// current roster, the daemon-wide id->name map (for cross-project senders),
// and connected mesh peers before falling back to the raw id.
func (m model) agentDisplayName(id string) string {
	for _, agent := range m.agents {
		if agent.ID == id && agent.Name != "" {
			return agent.Name
		}
	}
	if name := m.agentNames[id]; name != "" {
		return name
	}
	for _, remote := range m.mesh.RemoteAgents {
		if remote.Address == id && remote.Name != "" && remote.Name != remote.ID {
			if remote.Node != "" {
				return remote.Node + "/" + remote.Name
			}
			return remote.Name
		}
	}
	return id
}

func effectiveAgentNames(roster []agentSummary, daemonNames map[string]string) map[string]string {
	out := make(map[string]string, len(daemonNames)+len(roster))
	for id, name := range daemonNames {
		if id != "" && name != "" && name != id {
			out[id] = name
		}
	}
	for _, agent := range roster {
		if agent.ID != "" && agent.Name != "" && agent.Name != agent.ID {
			out[agent.ID] = agent.Name
		}
	}
	return out
}

func stringMapsEqual(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if bv, ok := b[k]; !ok || bv != v {
			return false
		}
	}
	return true
}

// syncAgentNames refreshes the daemon-wide id->name map from a roster update
// and invalidates memoized transcripts whenever any visible id->name mapping
// changed (e.g. a subagent spawned/renamed or roster arrived after snapshot).
func (m *model) syncAgentNames(prevAgents, roster []agentSummary, daemonNames map[string]string) {
	prev := effectiveAgentNames(prevAgents, m.agentNames)
	base := make(map[string]string, len(m.agentNames)+len(daemonNames))
	// Keep previously learned names sticky so deleted/retired peers never
	// regress back to raw IDs if a partial roster snapshot arrives.
	for id, name := range m.agentNames {
		if id != "" && name != "" && name != id {
			base[id] = name
		}
	}
	for id, name := range daemonNames {
		if id != "" && name != "" && name != id {
			base[id] = name
		}
	}
	next := effectiveAgentNames(roster, base)
	m.agentNames = next
	if !stringMapsEqual(prev, next) {
		m.invalidateTranscriptNames()
	}
}

func (m *model) recordAgentName(prevDisplayName string, agent agentSummary) {
	if agent.ID == "" {
		return
	}
	prev := prevDisplayName
	if prev == agent.ID {
		prev = ""
	}
	next := agent.Name
	if next == agent.ID {
		next = ""
	}
	if prev == next && m.agentNames[agent.ID] == next {
		return
	}
	if m.agentNames == nil {
		m.agentNames = make(map[string]string)
	}
	if next == "" {
		delete(m.agentNames, agent.ID)
	} else {
		m.agentNames[agent.ID] = next
	}
	m.invalidateTranscriptNames()
}

func meshRemoteNames(status meshStatus) map[string]string {
	out := make(map[string]string, len(status.RemoteAgents))
	for _, remote := range status.RemoteAgents {
		if remote.Address != "" && remote.Name != "" && remote.Name != remote.ID {
			out[remote.Address] = remote.Node + "/" + remote.Name
		}
	}
	return out
}

func meshRemoteNamesChanged(prev, next meshStatus) bool {
	return !stringMapsEqual(meshRemoteNames(prev), meshRemoteNames(next))
}

func isPeerNameMessage(entry message) bool {
	return entry.role == "Peer" || entry.role == "PeerSteering" || entry.role == "Sent"
}

func invalidatePeerMemo(memo []renderedMessage) bool {
	changed := false
	for i := range memo {
		if isPeerNameMessage(memo[i].message) {
			memo[i] = renderedMessage{}
			changed = true
		}
	}
	return changed
}

func hasPeerNameMessage(messages []message) bool {
	for _, msg := range messages {
		if isPeerNameMessage(msg) {
			return true
		}
	}
	return false
}

// invalidateTranscriptNames clears only peer/sent rendered-row memos for the
// live view and cached conversations so envelope headers re-resolve against
// fresh names without re-rendering settled markdown or tool rows.
func (m *model) invalidateTranscriptNames() {
	liveInvalidated := invalidatePeerMemo(m.renderedMessages)
	for id, view := range m.conversationViews {
		if invalidatePeerMemo(view.memo) {
			m.conversationViews[id] = view
		}
	}
	if m.displayedAgentID != "" && (liveInvalidated || hasPeerNameMessage(m.messages) || hasPeerNameMessage(m.steerInbox)) {
		m.refreshConversation()
		m.syncPinnedScroll()
	}
}

// runningAgentCount totals agents responding right now, across the whole
// fleet including the conversation on screen.
func (m model) runningAgentCount() int {
	if m.backendStopped {
		return 0
	}
	count := 0
	for _, agent := range m.agents {
		if agent.Status == "running" || agent.Status == "compacting" {
			count++
		}
	}
	return count
}

func (m model) View() string {
	return m.padFrame(m.overlayToasts(m.innerView()))
}

func (m model) innerView() string {
	if m.showWorktreeList {
		return m.worktreeView()
	}

	if m.showAgentSearch {
		return m.agentSearchView()
	}
	if m.showClaudeSessionChoice {
		return m.claudeSessionChoiceView()
	}
	if m.showAgentList {
		return m.agentListView()
	}
	if m.showBoard {
		return m.boardView()
	}
	if m.showRewind {
		return m.rewindView()
	}
	if m.showLogin {
		return m.loginView()
	}
	if m.showSettings {
		return m.settingsView()
	}
	if m.showHelp {
		return m.helpView()
	}
	if m.showVersion {
		return m.versionView()
	}
	if m.showModelList {
		return m.modelListView()
	}
	if m.inline {
		return m.inlineView()
	}
	return renderTopBar(m.topBarData()) + "\n\n" + m.highlightSelection(m.transcriptFrame()) + "\n" + m.bottomChrome()
}

// bottomChrome is everything pinned below the transcript: the pending dock,
// the in-progress ticker, the todo plan, the command menu, the composer and
// the footer. Alt-screen and inline mode share it verbatim, so the only
// difference between the two frames is where the transcript above it comes
// from.
func (m model) renderHintBar() string {
	width := m.contentWidth()
	blank := strings.Repeat(" ", width)
	if m.inputPanelActive() {
		return blank
	}
	var candidates []string
	emptyComposer := strings.TrimSpace(m.composer.Value()) == ""
	switch {
	case m.dockMode == dockDrawerOpen:
		candidates = []string{
			"↑/↓ select · x cancel · enter open agent · esc close",
			"↑/↓ · x cancel · enter · esc",
		}
	case m.dockMode == dockPillFocused:
		if len(m.dockPills()) > 1 {
			candidates = []string{
				"←/→ select · enter open · ↑ back",
				"←/→ · enter · ↑",
			}
		} else {
			candidates = []string{
				"enter open · ↑ back",
				"enter · ↑",
			}
		}
	case m.isGenerating():
		if len(m.queuedInbox) > 0 && emptyComposer {
			candidates = []string{"esc stop · enter steer · ↑ recall", "esc stop · enter · ↑"}
		} else if len(m.steerInbox) > 0 && emptyComposer {
			candidates = []string{"esc stop · ↑ recall steered", "esc stop · ↑ recall"}
		} else {
			candidates = []string{"esc stop · enter queue", "esc stop"}
		}
	case emptyComposer && len(m.queuedInbox) > 0:
		candidates = []string{"enter steer · ↑ recall", "enter · ↑"}
	case emptyComposer && len(m.steerInbox) > 0:
		candidates = []string{"↑ recall steered", "↑ recall"}
	default:
		return blank
	}
	budget := max(1, width-1)
	chosen := candidates[len(candidates)-1]
	for _, c := range candidates {
		if lipgloss.Width(c) <= budget {
			chosen = c
			break
		}
	}
	return fitLine(" "+offsetStyle.Render(xansi.Truncate(chosen, budget, "…")), width)
}

func (m model) bottomChrome() string {
	separator := m.renderHintBar()
	status := renderFooter(m.footerData(time.Now()))
	// Keep a single transcript gap and show a borderless scroll hint only
	// while away from the tail.
	gap := strings.Repeat(" ", m.contentWidth())
	if !m.pinnedToBottom {
		gap = m.moreBelowGridline()
	}
	if m.inputPanelActive() {
		// A pending ask, secret, or manual approval converts the bottom area
		// into that panel: the composer, plan, chips, dock, and menu are
		// suppressed, not covered, so the conversation stays visible above.
		if m.manualPanelActive() {
			return gap + "\n" + m.manualPanelView() + "\n" + separator + "\n" + status
		}
		if m.secretPanelActive() && !m.questionPanelActive() {
			return gap + "\n" + m.secretPanelView() + "\n" + separator + "\n" + status
		}
		return gap + "\n" + m.questionPanelView() + "\n" + separator + "\n" + status
	}
	activity := ""
	if m.activityRows() > 0 {
		activity = renderTicker(m.tickerData(time.Now())) + "\n"
	}
	menu := ""
	if rows := m.commandMenuRows(); rows > 0 {
		// The rendered menu is clamped to the reserved rows: an unmatched
		// command reserves none and must render none, or the phantom row
		// makes the frame one row taller than the window.
		rendered := m.commandMenu()
		if rendered == "" {
			rendered = m.mentionMenu()
		}
		lines := strings.Split(rendered, "\n")
		if len(lines) > rows {
			lines = lines[:rows]
		}
		menu = strings.Join(lines, "\n") + "\n"
	}
	todo := ""
	if rendered := m.renderTodos(); rendered != "" {
		todo = rendered + "\n"
		if m.activityPlanGap() > 0 {
			todo = "\n" + todo
		}
	}
	pending := ""
	if rows := m.pendingHeight(); rows > 0 {
		pending = m.renderPendingSection(rows) + "\n"
	}
	composer := m.renderComposerBox()
	if m.dockMode == dockDrawerOpen {
		composer = m.jobsDrawerView(m.jobsDrawerRows())
	}
	chips := ""
	if m.attachmentRows() > 0 {
		// Pending attachment chips sit directly above the composer so the
		// draft and what will ride along with it read as one unit.
		chips = m.renderAttachmentChips() + "\n"
	}
	// Transcript gap, optional scroll hint, queue, ticker, plan, composer,
	// contextual hint bar, and a blank breathing row above the footer.
	blank := strings.Repeat(" ", m.contentWidth())
	return gap + "\n" + pending + activity + todo + menu + chips + composer + "\n" + separator + "\n" + blank + "\n" + status
}
