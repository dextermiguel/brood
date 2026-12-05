package main

import (
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestPrefixTranscriptIndentsContinuationsAndKeepsGlyphs(t *testing.T) {
	user := xansi.Strip(wrapPrefixedTranscript(userGlyph, "alpha bravo charlie delta echo", 20))
	lines := strings.Split(user, "\n")
	if len(lines) < 2 {
		t.Fatalf("expected wrapped user message, got %q", user)
	}
	if !strings.HasPrefix(lines[0], "  ❯ ") {
		t.Fatalf("user first line = %q", lines[0])
	}
	for i, line := range lines[1:] {
		if strings.TrimSpace(line) == "" {
			continue
		}
		if !strings.HasPrefix(line, "    ") || strings.HasPrefix(strings.TrimSpace(line), "❯") {
			t.Fatalf("user continuation %d = %q", i, line)
		}
		if textCol(lines[0], "alpha") != leadingSpaces(line) {
			t.Fatalf("user continuation %d text col %d, want %d: %q", i, leadingSpaces(line), textCol(lines[0], "alpha"), line)
		}
	}

	assistant := xansi.Strip(prefixTranscript(assistantGlyph, "first paragraph\n\nsecond paragraph"))
	aLines := strings.Split(assistant, "\n")
	if !strings.HasPrefix(aLines[0], "  ◆ ") {
		t.Fatalf("assistant first line = %q", aLines[0])
	}
	if aLines[0] == aLines[len(aLines)-1] {
		t.Fatalf("assistant should keep both paragraphs: %q", assistant)
	}
	last := aLines[len(aLines)-1]
	if !strings.HasPrefix(last, "    second") {
		t.Fatalf("assistant second paragraph = %q", last)
	}
	if strings.Contains(assistant, userGlyph) {
		t.Fatal("assistant block used the user glyph")
	}
}

func TestConversationTextAlignsWithComposerText(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.provider, m.model, m.permissionMode = "xai", "grok-4.6", "ask"
	m.messages = []message{
		{role: "You", body: "hello from the user side of the glass"},
		{role: "Brood", body: "hello from the assistant side of the glass"},
	}
	m.composer.SetValue("typed draft")
	m.resize()

	frame := xansi.Strip(m.View())
	rows := strings.Split(frame, "\n")
	composerCol := columnOf(rows, "typed draft")
	userCol := columnOf(rows, "hello from the user")
	assistantCol := columnOf(rows, "hello from the assistant")
	if composerCol < 0 || userCol < 0 || assistantCol < 0 {
		t.Fatalf("missing row in frame (composer=%d user=%d assistant=%d):\n%s", composerCol, userCol, assistantCol, frame)
	}
	if userCol != composerCol || assistantCol != composerCol {
		t.Fatalf("text columns: composer=%d user=%d assistant=%d", composerCol, userCol, assistantCol)
	}

	userGlyphCol := columnOf(rows, "❯ hello from the user")
	assistantGlyphCol := columnOf(rows, "◆ hello from the assistant")
	composerGlyphCol := columnOf(rows, "❯ typed draft")
	if userGlyphCol < 0 || assistantGlyphCol < 0 || composerGlyphCol < 0 {
		t.Fatalf("missing glyph (user=%d assistant=%d composer=%d):\n%s", userGlyphCol, assistantGlyphCol, composerGlyphCol, frame)
	}
	if userGlyphCol != composerGlyphCol || assistantGlyphCol != composerGlyphCol {
		t.Fatalf("glyph columns: composer=%d user=%d assistant=%d", composerGlyphCol, userGlyphCol, assistantGlyphCol)
	}
	if userGlyphCol == userCol {
		t.Fatal("glyph and text share a column; prose should sit after the prefix")
	}
}

func TestMultilineTurnsIndentToTheComposerTextColumn(t *testing.T) {
	m := testModel()
	m.width, m.height = 48, 28
	m.messages = []message{
		{role: "You", body: "a user message long enough that it must wrap onto a second transcript line"},
		{role: "Brood", body: "an assistant reply long enough that it must wrap onto a second transcript line"},
	}
	m.composer.SetValue("draft")
	m.resize()

	frame := xansi.Strip(m.View())
	rows := strings.Split(frame, "\n")
	textCol := columnOf(rows, "draft")
	if textCol < 0 {
		t.Fatalf("composer draft missing:\n%s", frame)
	}
	userRows := blockFrom(rows, "user message")
	assistantRows := blockFrom(rows, "assistant reply")
	if len(userRows) < 2 || len(assistantRows) < 2 {
		t.Fatalf("expected wrapped turns, user=%q assistant=%q\n%s", userRows, assistantRows, frame)
	}
	for _, row := range append(append([]string{}, userRows...), assistantRows...) {
		got := firstProseColumn(row)
		if got != textCol {
			t.Fatalf("row %q text col %d, want composer col %d", row, got, textCol)
		}
	}
}

func TestAssistantAndUserUseDifferentPrefixGlyphs(t *testing.T) {
	user := xansi.Strip(renderTranscriptEntryData(transcriptEntryData{kind: transcriptUser, body: "hi"}, 40))
	m := testModel()
	m.width, m.height = 60, 24
	m.resize()
	assistant := xansi.Strip(m.renderTranscriptEntryKind(message{role: "Brood", body: "hi"}))
	if !strings.Contains(user, "❯ hi") {
		t.Fatalf("user = %q", user)
	}
	if !strings.Contains(assistant, "◆ hi") {
		t.Fatalf("assistant = %q", assistant)
	}
	if strings.Contains(user, "◆") || strings.Contains(assistant, "❯ hi") {
		t.Fatalf("glyphs crossed: user=%q assistant=%q", user, assistant)
	}
}

func columnOf(rows []string, needle string) int {
	for _, row := range rows {
		if at := strings.Index(row, needle); at >= 0 {
			return lipgloss.Width(row[:at])
		}
	}
	return -1
}

func blockFrom(rows []string, needle string) []string {
	start := -1
	for i, row := range rows {
		if strings.Contains(row, needle) {
			start = i
			break
		}
	}
	if start < 0 {
		return nil
	}
	out := []string{rows[start]}
	for _, row := range rows[start+1:] {
		trim := strings.TrimSpace(row)
		if trim == "" || strings.Contains(row, "◆") || strings.Contains(row, "────") || strings.Contains(row, "╭") {
			break
		}
		out = append(out, row)
	}
	return out
}

func firstProseColumn(row string) int {
	trim := strings.TrimLeft(row, " ")
	at := strings.Index(row, trim)
	if at < 0 {
		return 0
	}
	for _, glyph := range []string{"❯ ", "◆ "} {
		if strings.HasPrefix(trim, glyph) {
			return lipgloss.Width(row[:at]) + lipgloss.Width(glyph)
		}
	}
	return lipgloss.Width(row[:at])
}

func textCol(row, needle string) int {
	at := strings.Index(row, needle)
	if at < 0 {
		return firstProseColumn(row)
	}
	return lipgloss.Width(row[:at])
}

func leadingSpaces(row string) int {
	return lipgloss.Width(row[:len(row)-len(strings.TrimLeft(row, " "))])
}

func TestPrefixedUserLinesStayWithinWidth(t *testing.T) {
	for _, width := range []int{12, 20, 40} {
		out := renderTranscriptEntryData(transcriptEntryData{
			kind: transcriptUser, body: "a user message long enough to wrap at narrow widths",
		}, width)
		for _, line := range strings.Split(out, "\n") {
			if got := lipgloss.Width(line); got > width {
				t.Fatalf("width %d: user line rendered %d cols: %q", width, got, line)
			}
		}
	}
}

func TestConversationChromeGlyphsShareOneColumn(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 28
	m.loading = true
	m.generationStarted = time.Now()
	m.messages = []message{
		{role: "You", body: "do the thing"},
		{role: "Brood", body: "on it"},
		{role: "ToolRunning", toolDescription: "Calculating value", code: "1 + 1"},
	}
	m.todos = []todoItem{{Task: "wire supervisor"}, {Task: "add tests"}}
	m.composer.SetValue("draft")
	m.resize()

	rows := strings.Split(xansi.Strip(m.View()), "\n")
	cols := map[string]int{
		"user":      displayIndex(rows, "❯ do the thing"),
		"assistant": displayIndex(rows, "◆ on it"),
		"tool":      displayIndex(rows, "● Calculating"),
		"todo":      displayIndex(rows, "● wire supervisor"),
		"pending":   displayIndex(rows, "○ add tests"),
		"ticker":    displayIndex(rows, spinnerFrames[m.spinnerFrame%len(spinnerFrames)]),
		"composer":  displayIndex(rows, "❯ draft"),
	}
	want := cols["composer"]
	if want < 0 {
		t.Fatalf("composer glyph missing:\n%s", strings.Join(rows, "\n"))
	}
	for name, col := range cols {
		if col < 0 {
			t.Fatalf("%s glyph missing:\n%s", name, strings.Join(rows, "\n"))
		}
		if col != want {
			t.Fatalf("%s glyph col %d, want composer col %d\n%s", name, col, want, strings.Join(rows, "\n"))
		}
	}
}

func displayIndex(rows []string, needle string) int {
	for _, row := range rows {
		if at := strings.Index(row, needle); at >= 0 {
			return lipgloss.Width(row[:at])
		}
	}
	return -1
}
