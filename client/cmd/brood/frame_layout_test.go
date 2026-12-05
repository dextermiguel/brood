package main

import (
	"fmt"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// frameRows renders the alt-screen frame as plain rows.
func frameRows(m model) []string { return strings.Split(xansi.Strip(m.View()), "\n") }

// longTranscriptModel is a filled 80x20 alt-screen frame: the transcript is
// longer than the viewport, so every row of the window is accounted for.
func longTranscriptModel() model {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 20
	body := make([]string, 0, 40)
	for i := 0; i < 40; i++ {
		body = append(body, fmt.Sprintf("line %d", i))
	}
	m.messages = []message{{role: "You", body: strings.Join(body, "\n")}}
	m.resize()
	m.conversation.GotoBottom()
	return m
}

func rowIndex(rows []string, text string) int {
	for at, row := range rows {
		if strings.TrimSpace(row) == text {
			return at
		}
	}
	return -1
}

func typeIntoComposer(m model, text string) model {
	for _, r := range text {
		next, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}})
		m = next.(model)
	}
	return m
}

// A command that fails must not move the transcript. Submitting closes the
// command menu, and the rows it occupied belong to the transcript again — but
// the frame is still exactly one window tall and every transcript row sits
// where it sat before the command was typed. Regression: the submit path skips
// layoutConversation, so the frame lost the menu's rows and the whole screen
// shifted up.
func TestFailedSlashCommandLeavesTheFrameAndTranscriptUnmoved(t *testing.T) {
	for _, text := range []string{"/effort bogus", "/permission nope", "/fast maybe", "/stop", "/copy", "/goal"} {
		idle := longTranscriptModel()
		before := frameRows(idle)
		if len(before) != idle.height {
			t.Fatalf("%s: idle frame = %d rows, want the window height %d", text, len(before), idle.height)
		}

		typed := typeIntoComposer(idle, text)
		if got := len(frameRows(typed)); got != typed.height {
			t.Fatalf("%s: frame while typing = %d rows, want %d", text, got, typed.height)
		}

		submitted, _ := typed.Update(tea.KeyMsg{Type: tea.KeyEnter})
		after := frameRows(submitted.(model))
		if len(after) != idle.height {
			t.Fatalf("%s: frame after the failed command = %d rows, want %d", text, len(after), idle.height)
		}
		// The navbar stays put; the failure is a top-right toast that
		// overwrites only the transcript corner under the bar.
		if after[0] != before[0] {
			t.Fatalf("%s: failed command moved the navbar\nbefore %q\nafter  %q", text, before[0], after[0])
		}
		toastAt := toastRowOf(after, "Use ")
		if toastAt < 0 {
			toastAt = toastRowOf(after, "No ")
		}
		if toastAt < topBarHeight {
			t.Fatalf("%s: the failure belongs in the toast overlay: %q", text, after[0])
		}
		end := lastChangedRow(before, after, topBarHeight)
		if end < toastAt {
			t.Fatalf("%s: toast overwrite ended before the notice: text=%d end=%d", text, toastAt, end)
		}
		if strings.Join(after[end+1:], "\n") != strings.Join(before[end+1:], "\n") {
			t.Fatalf("%s: failed command moved the frame below the toast\nbefore:\n%s\nafter:\n%s", text,
				strings.Join(before, "\n"), strings.Join(after, "\n"))
		}
	}
}

// The command menu is clamped to the rows the window can spare. Regression:
// it reserved 23 rows in a 20-row window and the frame scrolled the screen away.
func TestCommandMenuNeverBuildsAFrameTallerThanTheWindow(t *testing.T) {
	m := typeIntoComposer(longTranscriptModel(), "/")
	rows := frameRows(m)
	if len(rows) != m.height {
		t.Fatalf("frame with the command menu = %d rows, want %d", len(rows), m.height)
	}
	if m.commandMenuRows() > m.commandMenuHeight() {
		t.Fatalf("menu rows = %d, want at most the %d suggestions", m.commandMenuRows(), m.commandMenuHeight())
	}
	if m.transcriptRows() < 1 {
		t.Fatalf("the transcript must keep at least one row, got %d", m.transcriptRows())
	}
	if got := len(strings.Split(m.transcriptFrame(), "\n")); got != m.transcriptRows() {
		t.Fatalf("transcript rendered %d rows, want the budgeted %d", got, m.transcriptRows())
	}
}

// An unmatched command reserves no menu rows, so it must render none: a
// phantom blank row above the composer separator made the frame one row taller
// than the window and scrolled the screen up.
func TestUnmatchedCommandRendersNoMenuRow(t *testing.T) {
	idle := longTranscriptModel()
	typed := typeIntoComposer(idle, "/bogus")
	if got := typed.commandMenuRows(); got != 0 {
		t.Fatalf("unmatched command reserved %d menu rows, want 0", got)
	}
	rows := frameRows(typed)
	if len(rows) != idle.height {
		t.Fatalf("frame while typing an unmatched command = %d rows, want %d", len(rows), idle.height)
	}
	// The composer box sits immediately below the conversation rule: no blank menu row.
	inputRow := len(rows) - 6
	if !strings.Contains(rows[inputRow], "❯ /bogus") {
		t.Fatalf("row %d = %q, want the composer input inside the box", inputRow, rows[inputRow])
	}
	if !strings.HasPrefix(strings.TrimSpace(rows[inputRow-1]), "╭") {
		t.Fatalf("row %d = %q, want the box top below the conversation rule", inputRow-1, rows[inputRow-1])
	}
	if strings.TrimSpace(rows[inputRow-2]) != "" {
		t.Fatalf("row %d = %q, want the conversation rule above the composer box", inputRow-2, rows[inputRow-2])
	}
	if strings.Contains(rows[inputRow-3], "─") {
		t.Fatalf("row %d = %q, want a blank between the transcript and the rule", inputRow-3, rows[inputRow-3])
	}
}

// Chrome that changes without a relayout — the model's stored viewport height
// going stale — can never change the frame's height: the frame budgets the
// transcript's rows itself and bottom-anchors them.
func TestStaleViewportHeightCannotResizeTheFrame(t *testing.T) {
	m := longTranscriptModel()
	want := frameRows(m)
	for _, drift := range []int{-3, -1, 2, 5} {
		stale := m
		stale.conversation.Height = max(1, m.conversation.Height+drift)
		rows := frameRows(stale)
		if len(rows) != m.height {
			t.Fatalf("drift %d: frame = %d rows, want %d", drift, len(rows), m.height)
		}
		if rows[len(rows)-4] != want[len(want)-4] {
			t.Fatalf("drift %d: last transcript row moved: %q vs %q", drift, rows[len(rows)-4], want[len(want)-4])
		}
	}
}

// The pinned plan hangs directly off the conversation rule: no header, and
// the composer box sits immediately under the last plan item.
func TestPinnedPlanSitsDirectlyBelowTheConversation(t *testing.T) {
	m := longTranscriptModel()
	m.todos = []todoItem{{Task: "shipped", Done: true}, {Task: "current"}, {Task: "next"}}
	m.layoutConversation()
	rows := frameRows(m)
	if len(rows) != m.height {
		t.Fatalf("frame with a pinned plan = %d rows, want %d", len(rows), m.height)
	}

	plan := -1
	for at, row := range rows {
		if strings.HasPrefix(strings.TrimSpace(row), "✓ shipped") {
			plan = at
			break
		}
	}
	if plan < 0 {
		t.Fatalf("no plan items in the frame:\n%s", strings.Join(rows, "\n"))
	}
	if !strings.Contains(rows[plan+2], "1/3 done") {
		t.Fatalf("missing tally beside last item: %q", rows[plan+2])
	}
	if strings.TrimSpace(rows[plan-1]) != "" {
		t.Fatalf("missing transcript gap: %q", rows[plan-1])
	}
	if got := strings.TrimSpace(rows[plan-2]); got != "line 39" {
		t.Fatalf("last transcript row = %q", got)
	}
	if strings.TrimSpace(rows[plan+1]) != "● current" && !strings.HasPrefix(strings.TrimSpace(rows[plan+1]), "●") {
		t.Fatalf("row %d = %q, want the current item under the completed one", plan+1, rows[plan+1])
	}
	tail := rows[plan+3:]
	if len(tail) != 7 || !strings.HasPrefix(strings.TrimSpace(tail[0]), "╭") || !strings.Contains(tail[1], "❯") || !strings.HasPrefix(strings.TrimSpace(tail[2]), "╰") {
		t.Fatalf("rows below the plan = %q, want the composer box, hint/gap, the footer, and the bottom gutter", tail)
	}
	if strings.TrimSpace(tail[3]) != "" || strings.TrimSpace(tail[4]) != "" {
		t.Fatalf("rows after the box = %q, want hint/blank gap before the footer", tail[3:5])
	}
}

// The plan appearing and disappearing must not move the text the user is
// reading: the transcript stays bottom-anchored against the plan's gridline.
func TestPlanAppearingKeepsTheNewestTranscriptRowAgainstIt(t *testing.T) {
	m := longTranscriptModel()
	before := frameRows(m)
	planned := m
	planned.todos = []todoItem{{Task: "current"}}
	planned.layoutConversation()
	rows := frameRows(planned)
	if len(rows) != m.height {
		t.Fatalf("frame = %d rows, want %d", len(rows), m.height)
	}
	// The plan takes two rows (gridline + header): the transcript gives up its
	// two oldest rows and its newest line still ends the transcript, now
	// directly above the plan's gridline.
	newest, was := rowIndex(rows, "line 39"), rowIndex(before, "line 39")
	if newest < 0 || was < 0 {
		t.Fatalf("newest transcript row missing: with plan %d, without %d", newest, was)
	}
	wantShift := planned.todoHeight() + planned.activityRows() - m.activityRows()
	if got := was - newest; got != wantShift {
		t.Fatalf("the plan moved the newest transcript row by %d rows, want exactly its %d chrome rows", got, wantShift)
	}
	if strings.TrimSpace(rows[newest-1]) != "line 38" {
		t.Fatalf("transcript is not bottom-anchored: %q", rows[newest-1:newest+2])
	}
	if strings.TrimSpace(rows[newest+1]) != "" || !strings.Contains(rows[newest+2], "● current") {
		t.Fatalf("want a blank then the conversation rule under the newest line: %q", rows[newest:newest+3])
	}
}

// A backend failure surfaces in the footer's system slot. However long the
// notice is, and whatever plan is pinned, it must not add a row: the frame
// stays one window tall and the transcript does not move.
func TestBackendErrorNoticeNeverMovesTheTranscript(t *testing.T) {
	m := longTranscriptModel()
	m.todos = []todoItem{{Task: "current"}, {Task: "next"}}
	m.layoutConversation()
	before := frameRows(m)

	failed := m
	failed.status = strings.Repeat("daemon request failed: connection reset by peer; ", 4)
	failed.statusChangedAt = time.Now()
	rows := frameRows(failed)
	if len(rows) != m.height {
		t.Fatalf("frame with a backend error = %d rows, want %d", len(rows), m.height)
	}
	if rows[0] != before[0] {
		t.Fatalf("backend error moved the navbar:\nbefore %q\nafter  %q", before[0], rows[0])
	}
	toastAt := toastRowOf(rows, "daemon request failed")
	if toastAt < topBarHeight {
		t.Fatalf("the error belongs in the toast overlay: %q", rows[0])
	}
	end := lastChangedRow(before, rows, topBarHeight)
	if end < toastAt {
		t.Fatalf("toast overwrite ended before the notice: text=%d end=%d", toastAt, end)
	}
	if strings.Join(rows[end+1:], "\n") != strings.Join(before[end+1:], "\n") {
		t.Fatalf("backend error moved the frame below the toast:\n%s", strings.Join(rows, "\n"))
	}
	if !strings.Contains(strings.Join(rows, "\n"), "connection reset by peer") {
		t.Fatalf("wrapped error toast lost its copy: %q", strings.Join(rows, "\n"))
	}
}

// While a run is live the ticker sits between the conversation rule and the
// plan — above the composer — and gives that row back the moment the run ends.
func TestTickerSitsBetweenTranscriptAndPlanWhileGenerating(t *testing.T) {
	m := longTranscriptModel()
	m.todos = []todoItem{{Task: "current"}}
	m.loading = true
	m.generationStarted = time.Now().Add(-2 * time.Second)
	m.layoutConversation()
	rows := frameRows(m)
	if len(rows) != m.height {
		t.Fatalf("generating frame = %d rows, want %d", len(rows), m.height)
	}
	plan := -1
	for at, row := range rows {
		if strings.HasPrefix(strings.TrimSpace(row), "● current") {
			plan = at
			break
		}
	}
	if plan < 0 {
		t.Fatalf("no plan item in the frame:\n%s", strings.Join(rows, "\n"))
	}
	if ticker := strings.TrimSpace(rows[plan-2]); ticker == "" || strings.Contains(ticker, "─") {
		t.Fatalf("missing ticker: %q", rows[plan-2])
	}
	if strings.TrimSpace(rows[plan-1]) != "" {
		t.Fatalf("missing ticker/plan gap")
	}
	if !strings.Contains(rows[plan], "0/1 done") {
		t.Fatalf("missing last-item tally")
	}
	if strings.TrimSpace(rows[plan-3]) != "" || strings.TrimSpace(rows[plan-4]) != "line 39" {
		t.Fatalf("unexpected transcript spacing: %q", rows[:plan])
	}

	idle := m
	idle.loading = false
	idle.layoutConversation()
	idleRows := frameRows(idle)
	if len(idleRows) != m.height {
		t.Fatalf("idle frame = %d rows, want %d", len(idleRows), m.height)
	}
	for at, row := range idleRows {
		if strings.HasPrefix(strings.TrimSpace(row), "● current") {
			if !strings.Contains(row, "0/1 done") {
				t.Fatal("missing idle tally")
			}
			if strings.TrimSpace(idleRows[at-1]) != "" || strings.TrimSpace(idleRows[at-2]) != "line 39" {
				t.Fatalf("idle ticker left extra rows: %q", idleRows[:at])
			}
			if !strings.HasPrefix(strings.TrimSpace(idleRows[at+1]), "╭") || !strings.Contains(idleRows[at+2], "❯") {
				t.Fatalf("idle rows below the plan = %q, want the composer box", idleRows[at+1:at+3])
			}
			return
		}
	}
	t.Fatalf("no plan item in the idle frame:\n%s", strings.Join(idleRows, "\n"))
}

func TestFrameHasOneCellGutterOnLeftRightAndBottom(t *testing.T) {
	m := longTranscriptModel()
	rows := frameRows(m)
	if len(rows) != m.height {
		t.Fatalf("frame = %d rows, want %d", len(rows), m.height)
	}
	if strings.TrimSpace(rows[len(rows)-1]) != "" {
		t.Fatalf("bottom gutter = %q, want a blank row", rows[len(rows)-1])
	}
	footer := rows[len(rows)-2]
	if !strings.Contains(footer, "Agents") {
		t.Fatalf("footer should sit above the bottom gutter: %q", footer)
	}
	for at, row := range rows[:len(rows)-1] {
		if !strings.HasPrefix(row, " ") || !strings.HasSuffix(row, " ") {
			t.Fatalf("row %d is not inset: %q", at, row)
		}
		if got := len([]rune(row)); got != m.width {
			t.Fatalf("row %d width = %d, want %d", at, got, m.width)
		}
	}
}
