package main

import (
	"bufio"
	"encoding/base64"
	"os"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

// selectableModel is a settled alt-screen frame whose transcript has known,
// unstyled text so row/column hit-testing is checkable.
func selectableModel(t *testing.T) model {
	t.Helper()
	m := testModel()
	m.loading = false
	m.width, m.height = 60, 20
	m.messages = []message{{role: "Brood", body: "alpha bravo charlie\ndelta echo foxtrot"}}
	m.resize()
	m.conversation.GotoBottom()
	return m
}

// transcriptRowOf finds the screen row currently showing a line whose plain
// text contains needle, so tests drag over real rendered content.
func transcriptRowOf(t *testing.T, m model, needle string) (row int, line string) {
	t.Helper()
	lines := strings.Split(m.conversation.View(), "\n")
	for index, raw := range lines {
		plain := xansi.Strip(raw)
		if strings.Contains(plain, needle) {
			return transcriptTopRow + index, plain
		}
	}
	t.Fatalf("no visible transcript row contains %q in:\n%s", needle, xansi.Strip(m.conversation.View()))
	return 0, ""
}

func drag(m model, from, to [2]int, release bool) model {
	from[0] += framePadX
	to[0] += framePadX
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: from[0], Y: from[1]})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: to[0], Y: to[1]})
	m = next.(model)
	if release {
		next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: to[0], Y: to[1]})
		m = next.(model)
	}
	return m
}

// The reported bug: in alt-screen mode mouse reporting is on, so a plain
// click-drag never reaches the emulator's own selection — and the app ignored
// it. Dragging across a transcript row must select that text and copy it.
func TestClickDragSelectsAndCopiesTranscriptText(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	start := lipgloss.Width(line[:strings.Index(line, "alpha")])

	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	dragged := drag(m, [2]int{start, row}, [2]int{start + 10, row}, false)
	if got := dragged.selectedText(); got != "alpha bravo" {
		t.Fatalf("drag must select the dragged range, got %q", got)
	}
	if !strings.Contains(dragged.View(), "\x1b[7m") {
		t.Fatal("an active selection must render reverse-video highlight")
	}

	released := drag(m, [2]int{start, row}, [2]int{start + 10, row}, true)
	if released.status != "Copied 11 characters" {
		t.Fatalf("mouse-up must post the usual copy feedback, status = %q", released.status)
	}
}

// Selection copies through the shared clipboard path, whose OSC 52 leg is the
// only one that reaches a local machine over SSH.
func TestSelectionCopyEmitsOSC52(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	start := lipgloss.Width(line[:strings.Index(line, "alpha")])

	read, write, err := os.Pipe()
	if err != nil {
		t.Fatalf("pipe: %v", err)
	}
	original := os.Stderr
	os.Stderr = write
	from := [2]int{start + framePadX, row}
	to := [2]int{start + 10 + framePadX, row}
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: from[0], Y: from[1]})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: to[0], Y: to[1]})
	m = next.(model)
	next, cmd := m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: to[0], Y: to[1]})
	runCmd(cmd)
	_ = next
	os.Stderr = original
	write.Close()
	emitted, _ := bufio.NewReader(read).ReadString('\a')

	want := "\x1b]52;c;" + base64.StdEncoding.EncodeToString([]byte("alpha bravo")) + "\a"
	if emitted != want {
		t.Fatalf("selection copy OSC 52 = %q, want %q", emitted, want)
	}
}

// Selection captures logical text: no ANSI escapes from the rendered frame.
func TestSelectionTextIsUnstyled(t *testing.T) {
	m := selectableModel(t)
	m.messages = []message{{role: "Brood", body: "alpha bravo charlie\n\ndelta echo foxtrot"}}
	m.refreshConversation()
	m.conversation.GotoBottom()
	first, _ := transcriptRowOf(t, m, "alpha bravo")
	last, lastLine := transcriptRowOf(t, m, "delta echo")
	dragged := drag(m, [2]int{0, first}, [2]int{len(lastLine), last}, false)
	text := dragged.selectedText()
	if strings.Contains(text, "\x1b") {
		t.Fatalf("selected text carried escapes: %q", text)
	}
	if !strings.Contains(text, "alpha bravo charlie") || !strings.Contains(text, "\n") {
		t.Fatalf("multi-row selection must carry real line breaks: %q", text)
	}
}

// A double-click selects the word under the cursor.
func TestDoubleClickSelectsWord(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	col := lipgloss.Width(line[:strings.Index(line, "bravo")]) + 2

	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	m = next.(model)
	if got := m.selectedText(); got != "bravo" {
		t.Fatalf("double-click must select the word, got %q", got)
	}
}

// Dragging above the top edge auto-scrolls the transcript.
func TestDragBeyondTopEdgeAutoScrolls(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 60, 12
	m.messages = []message{{role: "Brood", body: strings.Repeat("scrollable line\n", 60)}}
	m.resize()
	m.conversation.GotoBottom()
	offset := m.conversation.YOffset

	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: 2, Y: transcriptTopRow + 1})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: 2, Y: 0})
	m = next.(model)
	if m.conversation.YOffset >= offset {
		t.Fatalf("dragging past the top edge must scroll up: %d -> %d", offset, m.conversation.YOffset)
	}
}

// Selection clears on any keypress and on a fresh click.
func TestSelectionClearsOnKeypressAndClick(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	start := lipgloss.Width(line[:strings.Index(line, "alpha")])
	dragged := drag(m, [2]int{start, row}, [2]int{start + 10, row}, true)
	if dragged.selectedText() == "" {
		t.Fatal("precondition: selection exists after the drag")
	}

	typed, _ := dragged.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'x'}})
	if got := typed.(model).selectedText(); got != "" {
		t.Fatalf("a keypress must clear the selection, got %q", got)
	}
	// A different cell, so this reads as a fresh click rather than a double-click.
	clicked, _ := dragged.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: start + 3 + framePadX, Y: row})
	if got := clicked.(model).selectedText(); got != "" {
		t.Fatalf("a fresh click must clear the previous selection, got %q", got)
	}
}

// Inline mode never captures the mouse; selection must stay entirely out of it.
func TestInlineModeIgnoresSelectionDrag(t *testing.T) {
	m := selectableModel(t)
	m.inline = true
	dragged := drag(m, [2]int{0, transcriptTopRow}, [2]int{10, transcriptTopRow}, true)
	if dragged.selectedText() != "" || dragged.status == "Copied 11 characters" {
		t.Fatalf("inline mode must ignore drag selection (text=%q status=%q)", dragged.selectedText(), dragged.status)
	}
}

// Legacy (non-SGR) mouse encodings report a release without naming a button.
// The drag must still end and copy, instead of latching so a later motion
// keeps extending a selection nobody is holding.
func TestReleaseWithoutButtonFinishesSelection(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	start := lipgloss.Width(line[:strings.Index(line, "alpha")])

	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: start + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: start + 10 + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonNone, X: start + 10 + framePadX, Y: row})
	m = next.(model)
	if m.status != "Copied 11 characters" {
		t.Fatalf("release without a button must copy, status = %q", m.status)
	}
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: start + 15 + framePadX, Y: row})
	if got := next.(model).selectedText(); got != "alpha bravo" {
		t.Fatalf("motion after release must not extend the selection, got %q", got)
	}
}

// The rendered frame must actually show a selection: dragging across a row
// paints the selected cells reverse-video in View(). Regression: a concurrent
// layout rewrite of View dropped the highlightSelection wrap, so drags
// selected — and copied — invisibly.
func TestSelectionHighlightAppearsInTheRenderedFrame(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	from := strings.Index(line, "alpha")
	m = drag(m, [2]int{from, row}, [2]int{from + 10, row}, true)
	if !m.sel.active {
		t.Fatalf("drag did not leave an active selection")
	}
	if view := m.View(); !strings.Contains(view, "\x1b[7m") {
		t.Fatalf("selection is invisible: no reverse-video cells in the rendered frame")
	}
}

// Releasing the drag is the whole gesture: the text is already on the
// clipboard, the footer confirms it, and the highlight clears itself after
// the copy flash instead of lingering as if something more were expected.
func TestReleaseCopiesShowsNoticeAndClearsTheHighlight(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	from := strings.Index(line, "alpha")
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: from + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: from + 10 + framePadX, Y: row})
	m = next.(model)
	next, cmd := m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: from + 10 + framePadX, Y: row})
	m = next.(model)
	if !m.sel.active {
		t.Fatalf("release dropped the selection before its flash")
	}
	if cmd == nil {
		t.Fatalf("release scheduled no flash expiry")
	}
	if strings.Contains(xansi.Strip(renderTopBar(m.topBarData())), "Copied 11 characters") {
		t.Fatalf("copy toast leaked into the navbar")
	}
	if strings.Contains(xansi.Strip(m.View()), "Copied 11 characters") {
		t.Fatalf("copy confirmation must flash in-place and not toast: %q", xansi.Strip(m.View()))
	}
	next, _ = m.Update(selectionFlashExpiredMsg{gen: m.selFlashGen})
	m = next.(model)
	if m.sel.active {
		t.Fatalf("the copy flash expiring did not clear the selection")
	}
}

// A stale expiry from an earlier release must not clear a newer gesture:
// neither a drag in progress nor a double-click word selection made inside
// the previous flash's window.
func TestStaleSelectionFlashExpiryLeavesANewGestureAlone(t *testing.T) {
	m := selectableModel(t)
	row, line := transcriptRowOf(t, m, "alpha bravo")
	from := strings.Index(line, "alpha")
	m = drag(m, [2]int{from, row}, [2]int{from + 4, row}, true)
	stale := m.selFlashGen

	// A fresh drag from a different cell: the stale expiry may not touch it.
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: from + 2, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: from + 8, Y: row})
	m = next.(model)
	next, _ = m.Update(selectionFlashExpiredMsg{gen: stale})
	m = next.(model)
	if !m.sel.active || !m.sel.dragging {
		t.Fatalf("a stale flash expiry cleared a live drag")
	}

	// Release, then double-click a word before the flash expires: the word
	// selection must survive the retired release's tick.
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: from + 8, Y: row})
	m = next.(model)
	released := m.selFlashGen
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: from + 8, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: from + 8, Y: row})
	m = next.(model)
	if !m.sel.active || m.sel.dragging {
		t.Fatalf("double-click did not word-select")
	}
	next, _ = m.Update(selectionFlashExpiredMsg{gen: released})
	m = next.(model)
	if !m.sel.active {
		t.Fatalf("a stale flash expiry cleared a double-click selection")
	}
}
