package main

import (
	"strings"
	"testing"

	"github.com/charmbracelet/bubbles/textarea"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// wrappedRowCount has to agree with textarea's own wrapping, so compare it
// against LineInfo().Height, which textarea computes from the wrapped grid.
func TestWrappedRowCountMatchesTextareaWrapping(t *testing.T) {
	for _, value := range []string{
		"",
		"short",
		"exactly ten",
		strings.Repeat("word ", 12),
		strings.Repeat("a", 41),
		strings.Repeat("supercalifragilistic ", 5),
		strings.Repeat("日本語のテキスト", 6),
		"trailing spaces          ",
		strings.Repeat("x", 20),
	} {
		for _, width := range []int{1, 5, 20, 21, 80} {
			composer := textarea.New()
			composer.Prompt = ""
			composer.ShowLineNumbers = false
			composer.MaxHeight = 0
			composer.SetWidth(width)
			composer.SetValue(value)
			want := composer.LineInfo().Height
			if got := wrappedRowCount(value, composer.Width()); got != want {
				t.Fatalf("wrappedRowCount(%q, %d) = %d, textarea renders %d rows", value, composer.Width(), got, want)
			}
		}
	}
}

// Typing past the composer's width used to scroll the textarea viewport, leaving
// only the tail of the draft on screen.
func TestComposerLeavesLastTerminalColumnForCursorRendering(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 20, 24
	m.resize()
	m.composer.SetValue(strings.Repeat("x", m.composer.Width()-1))

	rows := strings.Split(xansi.Strip(m.composer.View()), "\n")
	if got := xansi.StringWidth(rows[0]); got != composerInnerWidth(m.contentWidth()) {
		t.Fatalf("composer row width = %d, want the inner box width %d", got, composerInnerWidth(m.contentWidth()))
	}
	boxed := strings.Split(xansi.Strip(m.renderComposerBox()), "\n")
	if got := xansi.StringWidth(boxed[0]); got != m.contentWidth() {
		t.Fatalf("composer box width = %d, want the content width %d", got, m.contentWidth())
	}
}

func TestComposerKeepsFirstDraftLineVisibleWhileWrapping(t *testing.T) {

	m := testModel()
	m.loading = false
	m.width, m.height = 40, 24
	m.resize()

	typed := ""
	for _, r := range strings.Repeat("wrapping words ", 12) {
		typed += string(r)
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}})
		m = updated.(model)

		rows := strings.Split(xansi.Strip(m.composer.View()), "\n")
		head := typed
		if len(head) > 8 {
			head = head[:8]
		}
		if !strings.HasPrefix(strings.TrimSpace(rows[0]), "❯ "+head) {
			t.Fatalf("after typing %d runes the first composer row is %q", len(typed), rows[0])
		}
		if want := composerVisualRows(m.composer.Value(), m.composer.Width()); m.composer.Height() != want {
			t.Fatalf("composer height = %d, want %d rendered rows", m.composer.Height(), want)
		}
	}
}

// The composer may not grow past the window: an overflowing frame scrolls the
// terminal and takes the composer's first line with it.
func TestComposerHeightIsCappedSoTheFrameFitsTheWindow(t *testing.T) {
	m := testModel()
	m.loading = false
	// height 14: the smallest window that fits the full chrome inventory here
	// (top bar + separator row, two dividers, goal row, todos, activity block)
	// with the transcript at its one-row floor.
	m.width, m.height = 40, 14
	m.goal = "ship the composer fix"
	m.goalStatus = "active"
	m.todos = []todoItem{{Task: "first"}, {Task: "second"}}
	m.resize()

	m.composer.SetValue(strings.Repeat("a long pasted paragraph ", 40))
	m.syncComposerHeight()
	m.updateConversationHeight()

	if m.composer.Height() > m.composerMaxHeight() {
		t.Fatalf("composer height = %d, cap = %d", m.composer.Height(), m.composerMaxHeight())
	}
	if got := lipgloss.Height(m.View()); got != m.height {
		t.Fatalf("frame height = %d, want %d", got, m.height)
	}
	first := strings.Split(xansi.Strip(m.View()), "\n")
	found := false
	for _, row := range first {
		if strings.Contains(row, "❯ a long pasted") {
			found = true
		}
	}
	if !found {
		t.Fatalf("composer prompt row missing from frame: %q", strings.Join(first, "\n"))
	}
}

func TestNewlineKeysInsertLineBreaksWithoutSubmitting(t *testing.T) {
	for _, key := range []tea.KeyMsg{{Type: tea.KeyCtrlJ}, {Type: tea.KeyEnter, Alt: true}} {
		m := testModel()
		m.loading = false
		m.width, m.height = 40, 24
		m.resize()
		m.composer.SetValue("first")

		updated, _ := m.Update(key)
		got := updated.(model)
		if got.composer.Value() != "first\n" {
			t.Fatalf("%s: composer = %q, want a line break", key.String(), got.composer.Value())
		}
		if got.composer.Height() != 2 {
			t.Fatalf("%s: composer height = %d, want 2", key.String(), got.composer.Height())
		}
		if len(got.messages) != 0 {
			t.Fatalf("%s: newline key must not submit the draft", key.String())
		}
	}
}

// Re-anchoring the composer rewrites its value, so the cursor has to survive it.
func TestComposerCursorSurvivesReanchoring(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 40, 24
	m.resize()

	for _, r := range strings.Repeat("wrapping words ", 6) {
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}})
		m = updated.(model)
	}
	for i := 0; i < 4; i++ {
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
		m = updated.(model)
	}
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("X")})
	m = updated.(model)

	want := strings.Repeat("wrapping words ", 5) + "wrapping woXrds "
	if m.composer.Value() != want {
		t.Fatalf("composer = %q, want %q", m.composer.Value(), want)
	}

	m.composer.SetValue("first line\nsecond line")
	m.syncComposerHeight()
	m.composer.CursorUp()
	m.composer.SetCursor(1)
	m.syncComposerHeight()
	if m.composer.Line() != 0 {
		t.Fatalf("cursor line = %d, want the first line", m.composer.Line())
	}
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("X")})
	if got := updated.(model).composer.Value(); got != "fXirst line\nsecond line" {
		t.Fatalf("multiline insert = %q", got)
	}
}
