package main

import (
	"strings"
	"unicode"
	"unicode/utf8"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// navigateMessageHistory recalls sent user messages only when the textarea
// cannot move farther in the requested direction. This leaves multiline draft
// editing to textarea and keeps the pre-navigation draft intact.
func (m *model) navigateMessageHistory(msg tea.KeyMsg) bool {
	key := msg.String()
	if key != "up" && key != "down" {
		return false
	}

	// Arrows belong to the draft first: they only reach history when the cursor
	// is already on the draft's first (up) or last (down) rendered row. This
	// holds for recalled entries too, so a multi-line message stays editable
	// instead of being skipped past on the first keypress.
	if m.composerMoves(msg) {
		return false
	}

	if key == "up" {
		if m.historyPosition == 0 {
			return true
		}
		if m.historyPosition < 0 {
			m.historyEntries = append([]string{}, m.userHistory...)
			m.historyPosition = len(m.historyEntries)
			m.historyDraft = m.composer.Value()
		}
		if m.historyPosition == 0 {
			return true
		}
		m.historyPosition--
		m.composer.SetValue(m.historyEntries[m.historyPosition])
	} else {
		if m.historyPosition < 0 || m.historyPosition == len(m.historyEntries) {
			return true
		}
		m.historyPosition++
		if m.historyPosition == len(m.historyEntries) {
			m.composer.SetValue(m.historyDraft)
			m.clearMessageHistoryNavigation()
		} else {
			m.composer.SetValue(m.historyEntries[m.historyPosition])
		}
	}
	m.syncComposerHeight()
	m.layoutConversation()
	return true
}

// composerMoves reports whether the textarea can move one visual row in the
// requested direction. Line and LineInfo are public textarea APIs, avoiding a
// speculative update that can disturb cursor and viewport state.
func (m model) composerMoves(msg tea.KeyMsg) bool {
	info := m.composer.LineInfo()
	switch msg.String() {
	case "up":
		return m.composer.Line() > 0 || info.RowOffset > 0
	case "down":
		return m.composer.Line() < m.composer.LineCount()-1 || info.RowOffset+1 < info.Height
	default:
		return false
	}
}

// recallingUnmodifiedEntry reports whether the composer is showing a recalled
// history entry exactly as it was sent. Once the user edits it, the value is
// their own draft again and the navigation pointer no longer describes it.
func (m model) recallingUnmodifiedEntry() bool {
	if m.historyPosition < 0 || m.historyPosition >= len(m.historyEntries) {
		return false
	}
	return m.composer.Value() == m.historyEntries[m.historyPosition]
}

// noteComposerEdit ends a history walk the moment the user changes the text.
// Without this the pointer drifts across unrelated typing: a later ↑ steps to
// whatever entry preceded a recall from minutes ago, replacing a freshly typed
// draft, and ↓ restores the stale pre-recall snapshot rather than that draft.
// Every walk therefore starts from the newest entry with the live draft saved.
func (m *model) noteComposerEdit() {
	if m.historyPosition < 0 {
		return
	}
	if m.recallingUnmodifiedEntry() {
		return
	}
	m.clearMessageHistoryNavigation()
}

func (m *model) clearMessageHistoryNavigation() {
	m.historyEntries = nil
	m.historyPosition = -1
	m.historyDraft = ""
}

// userAuthored reports whether a transcript row is text a user actually typed
// and sent. Only these may enter the composer's history store.
func userAuthored(entry message) bool {
	if entry.role != "You" || entry.kind != "" {
		return false
	}
	return true
}

// recordUserSend adds a submitted draft to the history store immediately, so
// recall works before the server's durable message event arrives (and while a
// mid-run message only exists in the queue).
func (m *model) recordUserSend(text string) {
	m.localUserSends = append(m.localUserSends, text)
	m.userHistory = append(m.userHistory, text)
}

// syncUserHistory rebuilds the store from the authoritative transcript, then
// re-appends this session's submissions that the transcript does not yet
// account for. Rebuilding (rather than appending blindly) keeps the store in
// the transcript's order after a snapshot or an agent switch.
func (m *model) syncUserHistory() {
	history := make([]string, 0, len(m.messages)+len(m.localUserSends))
	seen := make(map[string]int)
	for _, entry := range m.messages {
		if userAuthored(entry) {
			history = append(history, entry.body)
			seen[entry.body]++
		}
	}
	for _, text := range m.localUserSends {
		if seen[text] > 0 {
			seen[text]--
			continue
		}
		history = append(history, text)
	}
	m.userHistory = history
}

// resetUserHistory drops the store when the composer changes conversations:
// history belongs to the agent whose transcript is open.
func (m *model) resetUserHistory() {
	m.userHistory = nil
	m.localUserSends = nil
	m.clearMessageHistoryNavigation()
}

func (m model) composerAtBeginning() bool {
	if m.composer.Value() == "" {
		return true
	}
	info := m.composer.LineInfo()
	return info.StartColumn == 0 && info.ColumnOffset == 0 && info.RowOffset == 0
}

func (m model) composerAtEnd() bool {
	value := m.composer.Value()
	if value == "" {
		return true
	}
	lines := strings.Split(value, "\n")
	line := m.composer.Line()
	if line != len(lines)-1 {
		return false
	}
	return m.composer.LineInfo().CharOffset == utf8.RuneCountInString(lines[line])
}

func (m *model) saveAgentDraft() {
	// Only the conversation actually on screen owns the composer. Archiving or
	// deleting the open agent clears displayedAgentID and points activeAgentID
	// at a fallback without resetting the composer, so falling back here filed
	// text typed for the vanished conversation as the fallback's draft.
	agentID := m.displayedAgentID
	if agentID == "" {
		return
	}
	if m.conversationDrafts == nil {
		m.conversationDrafts = make(map[string]string)
	}
	// A recalled history entry is something the user is reading, not writing:
	// storing it would hand back an already-sent message as this
	// conversation's draft. What belongs to the conversation is the draft the
	// recall displaced.
	draft := m.composer.Value()
	if m.recallingUnmodifiedEntry() {
		draft = m.historyDraft
	}
	if draft != "" {
		m.conversationDrafts[agentID] = draft
	} else {
		delete(m.conversationDrafts, agentID)
	}
}

func (m *model) restoreAgentDraft(agentID string) {
	draft, ok := m.conversationDrafts[agentID]
	if !ok {
		return
	}
	delete(m.conversationDrafts, agentID)
	m.composer.SetValue(draft)
	m.composer.CursorEnd()
	m.clearMessageHistoryNavigation()
	m.syncComposerHeight()
}

// insertComposerNewline adds an explicit line break to the draft. Enter submits,
// so the composer needs separate newline keys; terminals disagree about which
// ones they emit (shift+enter needs the kitty protocol, alt+enter is escape
// prefixed, ctrl+j is the raw line feed), so all three are accepted.
func isComposerNewlineKey(key string) bool {
	switch key {
	case "shift+enter", "alt+enter", "ctrl+j":
		return true
	}
	return false
}

// composerVisualRows counts the rows textarea actually renders for a draft,
// including soft-wrapped continuations. Counting only "\n" leaves wrapped
// drafts taller than the textarea, which scrolls its viewport and hides the
// start of the message.
func composerVisualRows(value string, width int) int {
	lines := strings.Split(value, "\n")
	if width < 1 {
		return len(lines)
	}
	rows := 0
	for _, line := range lines {
		rows += wrappedRowCount(line, width)
	}
	return max(1, rows)
}

// wrappedRowCount mirrors the word-wrapping in bubbles/textarea (including the
// trailing space it keeps on soft-wrapped rows) so the height we request always
// matches the rows textarea draws.
func wrappedRowCount(line string, width int) int {
	rows := 1
	rowWidth, spaces := 0, 0
	word := make([]rune, 0, len(line))
	for _, r := range line {
		if unicode.IsSpace(r) {
			spaces++
		} else {
			word = append(word, r)
		}

		if spaces > 0 {
			wordWidth := xansi.StringWidth(string(word))
			if rowWidth+wordWidth+spaces > width {
				rows++
				rowWidth = wordWidth + spaces
			} else {
				rowWidth += wordWidth + spaces
			}
			word, spaces = word[:0], 0
			continue
		}

		// A word that fills a whole row on its own is broken mid-word.
		wordWidth := xansi.StringWidth(string(word))
		if wordWidth+xansi.StringWidth(string(r)) > width {
			if rowWidth > 0 {
				rows++
				rowWidth = 0
			}
			rowWidth += wordWidth
			word = word[:0]
		}
	}
	if rowWidth+xansi.StringWidth(string(word))+spaces >= width {
		rows++
	}
	return rows
}

// composerMaxHeight is the tallest composer that still leaves room for the rest
// of the frame plus one transcript row. Without it a long draft grows the frame
// past the window, and the terminal scrolls the composer's first line away.
func (m model) composerMaxHeight() int {
	if m.height <= 0 {
		return 0
	}
	// Conversation gridline, footer, activity, menu, todos, context bar,
	// the composer box chrome, and one row of transcript.
	reserved := m.chromeRows() + m.pendingIntrinsicHeight() + 1 + composerBoxRows + composerStatusGap
	return max(1, m.height-reserved)
}

// syncComposerHeight keeps every rendered row of a draft visible instead of
// leaving the textarea at its one-row startup height, and re-anchors the
// textarea viewport so the draft's first row never scrolls out of sight.
func (m *model) syncComposerHeight() {
	rows := composerVisualRows(m.composer.Value(), m.composer.Width())
	height := rows
	if limit := m.composerMaxHeight(); limit > 0 && height > limit {
		height = limit
	}
	m.composer.SetHeight(max(1, height))
	if rows <= height {
		// The whole draft fits, so the only correct scroll offset is the top.
		// textarea scrolls to follow the cursor while a draft is growing and
		// never scrolls back, so reset the offset explicitly.
		m.anchorComposerTop()
	}
}

// anchorComposerTop returns the textarea's internal viewport to its first row
// without disturbing the cursor. textarea exposes no scroll API, but Reset
// (reached through SetValue) goes to the top, so the value is reapplied and the
// cursor walked back to where it was.
func (m *model) anchorComposerTop() {
	value := m.composer.Value()
	if value == "" {
		return
	}
	row := m.composer.Line()
	info := m.composer.LineInfo()
	column := info.StartColumn + info.ColumnOffset

	m.composer.SetValue(value)
	// SetValue leaves the cursor at the end of the draft; CursorUp moves one
	// rendered row at a time, so this cannot skip past the original line.
	for m.composer.Line() > row {
		m.composer.CursorUp()
	}
	m.composer.SetCursor(column)
}

func (m *model) resetComposer() {
	m.composer.Reset()
	m.nextImageToken = 0
	m.pastedBlocks = nil
	m.nextPasteToken = 0
	m.syncComposerHeight()
}

// clearComposerDraft drops the visible draft and any slash menu it was
// driving, without sending the text or cancelling a run.
func (m *model) clearComposerDraft() {
	m.composer.Reset()
	m.pendingAttachments = nil
	m.nextImageToken = 0
	m.pastedBlocks = nil
	m.nextPasteToken = 0
	m.clearMessageHistoryNavigation()
	m.syncComposerHeight()
	m.layoutConversation()
}
