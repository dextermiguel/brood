package main

import (
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// Alt-screen mode enables mouse reporting so the wheel scrolls the transcript
// (mouse.go). That capture also takes plain click-drag away from the
// emulator, so the terminal must own selection itself: this file is the
// in-app selection model — hit-testing screen cells to transcript content,
// highlighting the range, and copying the LOGICAL text on mouse-up through
// the same clipboard path as ctrl+y (clipboard.go, OSC 52 included).
//
// Inline mode never captures the mouse, so every entry point here is guarded
// behind the alt-screen path.

// transcriptTopRow is the screen row of the transcript viewport's first line:
// the one-row top bar plus its blank separator (topbar.go), which View()
// renders above the conversation.
const transcriptTopRow = topBarHeight

// doubleClickWindow is how close two presses on the same cell must be to read
// as a double-click (word selection).
const doubleClickWindow = 500 * time.Millisecond

// selectionState is the whole selection model. Coordinates are content
// coordinates: line indexes into the viewport's content (so they survive
// scrolling) and visual columns (so wide runes land where the eye sees them).
// The end cell is inclusive, matching what a user drags over.
type selectionState struct {
	active   bool // a non-empty range exists and renders highlighted
	dragging bool // the left button is down and motion extends the range

	anchorLine, anchorColumn int
	cursorLine, cursorColumn int

	lastPressAt                 time.Time
	lastPressLine, lastPressCol int
}

// normalized returns the range in reading order with an exclusive end column.
func (s selectionState) normalized() (startLine, startColumn, endLine, endColumn int) {
	startLine, startColumn = s.anchorLine, s.anchorColumn
	endLine, endColumn = s.cursorLine, s.cursorColumn
	if endLine < startLine || (endLine == startLine && endColumn < startColumn) {
		startLine, startColumn, endLine, endColumn = endLine, endColumn, startLine, startColumn
	}
	return startLine, startColumn, endLine, endColumn + 1
}

func (m *model) clearSelection() {
	m.sel = selectionState{}
}

// selectionContentLines is the plain text the viewport is currently holding:
// the rendered transcript with its bottom-anchor padding, stripped of styling.
// Selection maps through exactly this, so a highlighted cell and the copied
// character are always the same character.
func (m model) selectionContentLines() []string {
	content := m.transcript
	if m.transcriptPadding > 0 {
		content = strings.Repeat("\n", m.transcriptPadding) + content
	}
	lines := strings.Split(content, "\n")
	for index, line := range lines {
		lines[index] = xansi.Strip(line)
	}
	return lines
}

// columnToByte maps a visual column to a byte offset in plain text, so wide
// runes are never sliced in half.
func columnToByte(line string, column int) int {
	if column <= 0 {
		return 0
	}
	width := 0
	for offset, r := range line {
		next := width + xansi.StringWidth(string(r))
		if next > column {
			return offset
		}
		width = next
	}
	return len(line)
}

// sliceColumns returns the plain text between two visual columns (end exclusive).
func sliceColumns(line string, from, to int) string {
	start := columnToByte(line, from)
	end := columnToByte(line, to)
	if end < start {
		end = start
	}
	return line[start:end]
}

// selectedText is the logical text under the selection: real line breaks from
// the rendered wrap, no escapes, no trailing render padding.
func (m model) selectedText() string {
	if !m.sel.active {
		return ""
	}
	lines := m.selectionContentLines()
	startLine, startColumn, endLine, endColumn := m.sel.normalized()
	if startLine < 0 {
		startLine, startColumn = 0, 0
	}
	if startLine >= len(lines) {
		return ""
	}
	if endLine >= len(lines) {
		endLine, endColumn = len(lines)-1, len(lines[len(lines)-1])+1
	}
	if startLine == endLine {
		return strings.TrimRight(sliceColumns(lines[startLine], startColumn, endColumn), " ")
	}
	rows := []string{strings.TrimRight(sliceColumns(lines[startLine], startColumn, len(lines[startLine])+1), " ")}
	for index := startLine + 1; index < endLine; index++ {
		rows = append(rows, strings.TrimRight(lines[index], " "))
	}
	rows = append(rows, strings.TrimRight(sliceColumns(lines[endLine], 0, endColumn), " "))
	return strings.Join(rows, "\n")
}

// pointToContent maps a screen cell to content coordinates, reporting whether
// the cell is inside the transcript viewport at all.
func (m model) pointToContent(x, y int) (line, column int, inside bool) {
	row := y - transcriptTopRow
	if row < 0 || row >= m.conversation.Height {
		return 0, 0, false
	}
	return m.conversation.YOffset + row, max(0, x-framePadX), true
}

// handleSelectionMouse owns every non-wheel mouse event in alt-screen mode.
// It reports whether it consumed the event so mouse.go stays a router.
func (m *model) handleSelectionMouse(msg tea.MouseMsg) (tea.Cmd, bool) {
	// A release ends a drag whatever button the emulator names: legacy
	// (non-SGR) encodings report release without a button, and leaving the
	// drag latched would let a later stray motion keep extending it.
	if msg.Action == tea.MouseActionRelease && m.sel.dragging {
		return m.finishSelection(), true
	}
	if msg.Button != tea.MouseButtonLeft {
		return nil, false
	}
	switch msg.Action {
	case tea.MouseActionPress:
		return m.beginSelection(msg), true
	case tea.MouseActionMotion:
		m.extendSelection(msg)
		return nil, true
	case tea.MouseActionRelease:
		return m.finishSelection(), true
	}
	return nil, false
}

func (m *model) beginSelection(msg tea.MouseMsg) tea.Cmd {
	line, column, inside := m.pointToContent(msg.X, msg.Y)
	previous := m.sel
	m.clearSelection()
	// A new gesture retires any pending flash expiry from an earlier release:
	// the stale tick's generation can no longer match, so it cannot clear
	// what the user is selecting now — including a double-click word landed
	// inside the previous flash's window.
	m.selFlashGen++
	if !inside {
		return nil
	}
	now := time.Now()
	doubleClick := !previous.lastPressAt.IsZero() &&
		now.Sub(previous.lastPressAt) <= doubleClickWindow &&
		previous.lastPressLine == line && previous.lastPressCol == column
	m.sel.lastPressAt = now
	m.sel.lastPressLine, m.sel.lastPressCol = line, column
	m.sel.anchorLine, m.sel.anchorColumn = line, column
	m.sel.cursorLine, m.sel.cursorColumn = line, column
	if doubleClick {
		m.selectWordAt(line, column)
		return nil
	}
	m.sel.dragging = true
	return nil
}

// selectWordAt expands the selection over the run of non-space characters
// under the cell (double-click). Triple-click line selection is deliberately v2.
func (m *model) selectWordAt(line, column int) {
	lines := m.selectionContentLines()
	if line < 0 || line >= len(lines) {
		return
	}
	text := lines[line]
	offset := columnToByte(text, column)
	if offset >= len(text) || text[offset] == ' ' {
		return
	}
	start := offset
	for start > 0 {
		r, size := utf8.DecodeLastRuneInString(text[:start])
		if r == ' ' || r == '\t' {
			break
		}
		start -= size
	}
	end := offset
	for end < len(text) {
		r, size := utf8.DecodeRuneInString(text[end:])
		if r == ' ' || r == '\t' {
			break
		}
		end += size
	}
	m.sel.anchorLine, m.sel.cursorLine = line, line
	m.sel.anchorColumn = xansi.StringWidth(text[:start])
	m.sel.cursorColumn = xansi.StringWidth(text[:end]) - 1
	m.sel.dragging = false
	m.sel.active = m.sel.cursorColumn >= m.sel.anchorColumn
}

// extendSelection follows the pointer, auto-scrolling when the drag leaves the
// viewport through the top or bottom edge.
func (m *model) extendSelection(msg tea.MouseMsg) {
	if !m.sel.dragging {
		return
	}
	switch {
	case msg.Y < transcriptTopRow:
		m.scrollTranscript(-1)
		m.sel.cursorLine, m.sel.cursorColumn = m.conversation.YOffset, max(0, msg.X-framePadX)
	case msg.Y >= transcriptTopRow+m.conversation.Height:
		m.scrollTranscript(1)
		m.sel.cursorLine = m.conversation.YOffset + m.conversation.Height - 1
		m.sel.cursorColumn = max(0, msg.X-framePadX)
	default:
		line, column, inside := m.pointToContent(msg.X, msg.Y)
		if !inside {
			return
		}
		m.sel.cursorLine, m.sel.cursorColumn = line, column
	}
	m.sel.active = m.sel.cursorLine != m.sel.anchorLine || m.sel.cursorColumn != m.sel.anchorColumn
}

// finishSelection copies on mouse-up through the shared clipboard path, so the
// selection reaches a local machine over SSH exactly like ctrl+y does. The
// gesture is complete the moment the button lifts: the highlight lingers for
// the copy flash as confirmation, then clears itself — it must not sit there
// reading as a pending step.
func (m *model) finishSelection() tea.Cmd {
	// A press-and-release on the same cell is a click: toggle a foldable
	// card (tool script, peer/system envelope) instead of starting a
	// zero-width selection. A drag (active range) still copies.
	wasClick := !m.sel.active && m.sel.dragging &&
		m.sel.anchorLine == m.sel.cursorLine &&
		m.sel.anchorColumn == m.sel.cursorColumn
	clickLine := m.sel.anchorLine
	clickColumn := m.sel.anchorColumn
	m.sel.dragging = false
	if wasClick {
		if m.toggleFoldAtContentLine(clickLine, clickColumn) {
			m.clearSelection()
		}
		return nil
	}
	if !m.sel.active {
		return nil
	}
	text := m.selectedText()
	if strings.TrimSpace(text) == "" {
		m.sel.active = false
		return nil
	}
	m.status = fmt.Sprintf("Copied %d characters", utf8.RuneCountInString(text))
	m.selFlashGen++
	gen := m.selFlashGen
	return tea.Batch(
		copyToClipboardCmd(text),
		tea.Tick(copyFlashDuration, func(time.Time) tea.Msg { return selectionFlashExpiredMsg{gen} }),
	)
}

// selectionFlashExpiredMsg ends a released selection's copy flash. The
// generation guards a stale expiry against a newer release, and a live drag
// is never cleared: only the flash belonging to the latest finished gesture
// may dismiss the highlight.
type selectionFlashExpiredMsg struct{ gen int }

func (m model) handleSelectionFlashExpired(msg selectionFlashExpiredMsg) (model, tea.Cmd) {
	if msg.gen == m.selFlashGen && !m.sel.dragging {
		m.clearSelection()
	}
	return m, nil
}

// highlightSelection repaints the selected cells reverse-video over the
// viewport's rendered rows. Styled content carries its own resets that would
// cancel an outer reverse mid-line, so a highlighted row is stripped first —
// the same trade the copy flash makes (copy.go).
func (m model) highlightSelection(view string) string {
	if !m.sel.active {
		return view
	}
	startLine, startColumn, endLine, endColumn := m.sel.normalized()
	style := lipgloss.NewStyle().Reverse(true)
	rows := strings.Split(view, "\n")
	for index, row := range rows {
		content := m.conversation.YOffset + index
		if content < startLine || content > endLine {
			continue
		}
		plain := xansi.Strip(row)
		width := xansi.StringWidth(plain)
		from, to := 0, width
		if content == startLine {
			from = min(startColumn, width)
		}
		if content == endLine {
			to = min(endColumn, width)
		}
		if to <= from {
			continue
		}
		rows[index] = sliceColumns(plain, 0, from) +
			style.Render(sliceColumns(plain, from, to)) +
			sliceColumns(plain, to, width)
	}
	return strings.Join(rows, "\n")
}
