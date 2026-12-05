package main

import (
	"fmt"
	"os"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// Inline rendering mode trades the alt screen for the emulator's own
// scrollback: finalized transcript entries are printed above the program
// (tea.Println) and only the live tail — streaming output, activity, todos,
// the pending dock, the composer and the footer — is repainted in place. The
// emulator therefore owns the wheel, the scrollbar and click-drag selection,
// which is the entire point: "if I scroll up, it scrolls up the terminal".
//
// Two rules make this safe. Print-once: a committed entry can never change
// again, so anything still mutable (streaming text, unresolved tool calls,
// pending rows) stays in the live region. Spill, don't commit eagerly:
// bubbletea's inline renderer is TOP-anchored, so committing a finished turn
// would shrink the live region and yank the composer up the screen. Entries
// are printed only when the live region would otherwise outgrow the window,
// which produces the same scrollback without ever moving the composer.

// inlinePrintMaxRows caps one printed block. Diff bands and huge tool output
// are fixed-width pre-styled text that must never reflow; a runaway block is
// truncated with a fold row instead of flooding scrollback.
const inlinePrintMaxRows = 400

// inlineRequested resolves activation. The flag wins over the environment so
// a shell export can be overridden per invocation.
func inlineRequested(flag bool, env string) bool {
	if flag {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(env)) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

// inlineFromEnvironment reads BROOD_INLINE for callers without a parsed flag.
func inlineFromEnvironment() string { return os.Getenv("BROOD_INLINE") }

// clampPrintedBlock makes a block safe to hand to tea.Println: every line is
// clamped to the terminal width (an unclamped wrap inflates the frame and
// ghosts the previous line), and an oversized block folds into a final
// "… N more lines" row. Truncated styled lines get an explicit reset so a
// severed SGR sequence cannot bleed into the rest of the scrollback.
func clampPrintedBlock(text string, width, maxRows int) string {
	if width < 1 {
		width = 1
	}
	lines := strings.Split(text, "\n")
	if maxRows > 1 && len(lines) > maxRows {
		hidden := len(lines) - (maxRows - 1)
		lines = append(lines[:maxRows-1:maxRows-1], hintStyle.Render(fmt.Sprintf("… %d more lines", hidden)))
	}
	for i, line := range lines {
		if xansi.StringWidth(line) > width {
			lines[i] = xansi.Truncate(line, width, "…") + "\x1b[0m"
		}
	}
	return strings.Join(lines, "\n")
}

// inlinePrintBlock renders the block for one committed entry. tea.Println
// terminates the line itself, so a paragraph separator to the next entry is
// carried as one extra blank line — spacing then reads identically whether an
// entry sits above the frontier in scrollback or below it in the live region.
func inlinePrintBlock(d conversationData, index, width int) string {
	text := d.entries[index]
	if index+1 < len(d.roles) && transcriptSeparator(d.roles[index], d.roles[index+1]) == "\n\n" {
		text += "\n"
	}
	return clampPrintedBlock(text, width, inlinePrintMaxRows)
}

// inlineLiveRows is the height the live transcript tail would occupy.
func inlineLiveRows(d conversationData, frontier int) int {
	return strings.Count(inlineLiveTranscript(d, frontier), "\n") + 1
}

// inlineLiveTranscript joins the entries at and after the frontier with the
// exact separators renderConversation would use, so the live region is a
// suffix of the full transcript rather than a differently spaced rendering.
func inlineLiveTranscript(d conversationData, frontier int) string {
	frontier = clamp(frontier, 0, len(d.entries))
	return joinTranscriptEntries(d.entries[frontier:], d.roles[frontier:])
}

// inlineCommitPlan is the pure spill: while the live tail is taller than the
// rows the frame can give it, print the OLDEST entry into scrollback. It stops
// at the first entry that is not committable — order is the whole contract, so
// an unfinished entry blocks everything behind it.
func inlineCommitPlan(d conversationData, frontier, budget, width int, committable func(int) bool) ([]string, int) {
	frontier = clamp(frontier, 0, len(d.entries))
	if budget < 1 {
		budget = 1
	}
	var blocks []string
	for frontier < len(d.entries) && inlineLiveRows(d, frontier) > budget && committable(frontier) {
		blocks = append(blocks, inlinePrintBlock(d, frontier, width))
		frontier++
	}
	return blocks, frontier
}

// inlineClampLive bounds the live region to the rows it was given even when
// the frontier could not advance (an unresolved tool call, an open overlay).
// The tail is kept: the head is still uncommitted and will be printed as soon
// as it settles, so nothing is lost — only deferred.
func inlineClampLive(text string, budget int) string {
	if budget < 1 {
		budget = 1
	}
	lines := strings.Split(text, "\n")
	if len(lines) <= budget {
		return text
	}
	return strings.Join(lines[len(lines)-budget:], "\n")
}

// inlineCommittableRole rejects the roles whose entries are still mutable:
// tool cards before their result lands (protocol_tools.go rewrites them by
// call id) and the pending/steering rows that live in the bottom dock.
func inlineCommittableRole(role string) bool {
	switch role {
	case "ToolStreaming", "ToolRunning", "Steering", "Queued", "PeerQueued", "PeerSteering":
		return false
	}
	return true
}

// inlineCommittable decides whether the entry at index can be printed once and
// never revisited. The final durable entry always stays live: streaming deltas
// append to it, and a completion event replaces its body outright.
func (m model) inlineCommittable(index int) bool {
	d := m.conv
	if index < 0 || index >= len(d.entries) || index >= len(d.sources) {
		return false
	}
	if index >= d.messageEntries-1 {
		return false
	}
	if !inlineCommittableRole(d.sources[index].role) {
		return false
	}
	// An unanswered question can still rewrite the rows around it, and the
	// copy flash inverts the last assistant row in place.
	if m.pendingQuestion != nil || m.pendingSecret != nil || m.copyFlashSurface != "" {
		return false
	}
	return true
}

// inlineResetFrontier handles the one case print-once cannot absorb: the
// transcript on screen is replaced (agent switch, snapshot replacement). The
// printed history stays exactly where it is — never re-emitted — and a visible
// separator is printed before the new conversation begins below it.
func (m *model) inlineResetFrontier() {
	if !m.inline {
		return
	}
	if m.committedThrough > 0 || m.inlineBannerPrinted {
		m.inlinePendingSeparator = true
	}
	m.committedThrough = 0
}

// inlineSeparatorBlock is the printed rule that divides one conversation's
// scrollback from the next.
func inlineSeparatorBlock(width int) string {
	return clampPrintedBlock("\n"+divider.Render(strings.Repeat("─", max(1, width))), width, inlinePrintMaxRows)
}

// inlineFlush is the commit pass, run once per Update. It prints the one-time
// banner, holds every commit while an overlay owns the frame (an insert above
// would scroll the overlay away), and otherwise spills the oldest entries.
func (m *model) inlineFlush() tea.Cmd {
	if !m.inline || m.width <= 0 || m.height <= 0 {
		return nil
	}
	var cmds []tea.Cmd
	if !m.inlineBannerPrinted {
		m.inlineBannerPrinted = true
		cmds = append(cmds, tea.Println(clampPrintedBlock(renderTopBar(m.topBarData()), m.contentWidth(), inlinePrintMaxRows)))
	}
	if m.overlayVisible() {
		return tea.Batch(cmds...)
	}
	if m.inlinePendingSeparator {
		m.inlinePendingSeparator = false
		cmds = append(cmds, tea.Println(inlineSeparatorBlock(m.contentWidth())))
	}
	blocks, frontier := inlineCommitPlan(m.conv, m.committedThrough, m.conversation.Height, m.contentWidth(), m.inlineCommittable)
	if frontier != m.committedThrough {
		m.committedThrough = frontier
		for _, block := range blocks {
			cmds = append(cmds, tea.Println(block))
		}
		// Re-request the window size after a commit batch: the renderer's idea
		// of the frame is stale the moment content is inserted above it.
		cmds = append(cmds, tea.WindowSize())
	}
	if len(cmds) == 0 {
		return nil
	}
	// Print commands mutate terminal scrollback and therefore must run in transcript
	// order. Batch executes concurrently and can put a later assistant row above
	// earlier completed tool rows.
	return orderedInlineCommands(cmds...)
}

func orderedInlineCommands(cmds ...tea.Cmd) tea.Cmd {
	return tea.Sequence(cmds...)
}

// sequenceInlineFlush keeps scrollback prints ahead of the originating
// command so tea.Quit cannot beat pending tea.Println messages.
func sequenceInlineFlush(flush, cmd tea.Cmd) tea.Cmd {
	if flush == nil {
		return cmd
	}
	if cmd == nil {
		return flush
	}
	return tea.Sequence(flush, cmd)
}

// inlineView renders the live region: the uncommitted transcript tail plus the
// bottom chrome. There is no top bar (it was printed once) and no bottom-anchor
// padding — inline content grows downward from wherever the cursor already is.
func (m model) inlineView() string {
	return inlineClampLive(inlineLiveTranscript(m.conv, m.committedThrough), m.conversation.Height) + "\n" + m.bottomChrome()
}
