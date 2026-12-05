package main

import (
	"strings"
	"testing"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// proseLines renders markdown, strips styling, and returns the trimmed
// non-empty lines so tests can reason about wrap geometry in display cells.
func proseLines(t *testing.T, width int, markdown string) []string {
	t.Helper()
	m := testModel()
	m.width, m.height = width, 24
	m.resize()
	if m.markdownRenderer == nil {
		t.Fatal("markdown renderer failed to initialize")
	}
	lines := make([]string, 0)
	for _, line := range strings.Split(xansi.Strip(m.renderMarkdown(markdown)), "\n") {
		line = strings.TrimSpace(line)
		if line != "" {
			lines = append(lines, line)
		}
	}
	return lines
}

// Pre-wrapping raw markdown before glamour pinned newlines glamour could not
// reflow, spilling the last word of many lines onto orphan one-word lines.
// With exactly one wrapper, greedy word wrap guarantees no line ends while the
// next line's first word would still have fit beside it.
func TestProseWrapsGreedilyWithoutOrphanWords(t *testing.T) {
	prose := "The supervisor restarts each worker with an exponential backoff so transient " +
		"failures never cascade into a full restart of the runtime, and the transcript " +
		"store keeps every settled message durable across daemon restarts without any " +
		"database or migration tooling being adopted along the way."
	for _, width := range []int{40, 60, 80} {
		lines := proseLines(t, width, prose)
		if len(lines) < 3 {
			t.Fatalf("width %d: expected multi-line prose, got %d lines", width, len(lines))
		}
		limit := 0
		for _, line := range lines {
			limit = max(limit, lipgloss.Width(line))
		}
		for i := 0; i+1 < len(lines); i++ {
			firstWord := strings.Fields(lines[i+1])[0]
			if lipgloss.Width(lines[i])+1+lipgloss.Width(firstWord) <= limit {
				t.Fatalf("width %d: line %d %q wrapped early — next word %q still fit within %d",
					width, i, lines[i], firstWord, limit)
			}
		}
	}
}

// hardWrap used to cut raw markdown mid-link ("[org\nsettings](url)"), which
// stops goldmark from parsing the link at all. Narrow widths must keep link
// markup parsed: no literal brackets survive into the rendered output.
func TestNarrowWidthKeepsLinksParsed(t *testing.T) {
	rendered := strings.Join(proseLines(t, 30,
		"Update the [org settings](https://example.com/org/settings) before inviting anyone."), "\n")
	if strings.Contains(rendered, "](") || strings.Contains(rendered, "[org") {
		t.Fatalf("link markup leaked unparsed into rendered output: %q", rendered)
	}
	if !strings.Contains(rendered, "org settings") {
		t.Fatalf("link text missing from rendered output: %q", rendered)
	}
}

// Long unbreakable lines — code, diagrams, bare URLs — are the one case the
// old pre-wrap protected. The post-render clamp must keep every rendered line
// within the viewport without touching normal prose.
func TestOverlongUnbreakableLinesClampToViewport(t *testing.T) {
	m := testModel()
	m.width, m.height = 40, 24
	m.resize()

	markdown := "See https://example.com/an/extremely/long/path/that/never/breaks/organically/into/pieces/at/all\n\n" +
		"```text\n" + strings.Repeat("─", 120) + "\n```"
	for _, line := range strings.Split(m.renderMarkdown(markdown), "\n") {
		if width := lipgloss.Width(line); width > m.width {
			t.Fatalf("rendered line width %d exceeds viewport width %d: %q", width, m.width, line)
		}
	}
}

// glamour v2 emits OSC 8 hyperlinks, re-opened per wrapped segment, so links
// stay cmd-clickable in iTerm2 even when a URL is visually broken across
// lines. The escape must survive our render pipeline end to end.
func TestRenderedLinksCarryOSC8Hyperlinks(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	rendered := m.renderMarkdown("Open the [org settings](https://example.com/org/settings) page.")
	if !strings.Contains(rendered, "\x1b]8;") {
		t.Fatalf("rendered link output lacks OSC 8 hyperlink escapes: %q", rendered)
	}
	opens := strings.Count(rendered, "\x1b]8;;https://") + strings.Count(rendered, "\x1b]8;id=")
	closes := strings.Count(rendered, "\x1b]8;;\x1b\\") + strings.Count(rendered, "\x1b]8;;\a")
	if opens == 0 || closes < opens {
		t.Fatalf("OSC 8 spans unbalanced: %d opens, %d closes in %q", opens, closes, rendered)
	}
}

// Truncation can cut between an OSC 8 open and its close; an unterminated
// hyperlink makes the terminal treat everything after it as the link. Every
// truncated line containing an open must still terminate the hyperlink.
func TestTruncateNeverLeavesAnUnterminatedHyperlink(t *testing.T) {
	line := "prefix \x1b]8;;https://example.com/very/long/target\x1b\\org settings page for the team\x1b]8;;\x1b\\ suffix trailing text"
	for width := 5; width <= lipgloss.Width(xansi.Strip(line)); width++ {
		truncated := xansi.Truncate(line, width, "…")
		opens := strings.Count(truncated, "\x1b]8;;https://")
		closes := strings.Count(truncated, "\x1b]8;;\x1b\\") + strings.Count(truncated, "\x1b]8;;\a")
		if opens > closes {
			t.Fatalf("width %d: truncation left an unterminated hyperlink: %q", width, truncated)
		}
	}
}

// glamour#167 (still in v2.0.1) fuses sibling paragraphs inside a loose list
// item with no separator, gluing prose to URLs. The preprocessor turns those
// paragraph breaks into hard line breaks. Shape from a real transcript: an
// ordered item with a bold intro, a URL paragraph, and a prose paragraph.
func TestListItemParagraphsStaySeparatedWithIntactURLs(t *testing.T) {
	lines := proseLines(t, 60,
		"1. **Level:** org-wide setting\n\n"+
			"   https://example.com/org/settings\n\n"+
			"   Under the settings page, toggle the flag.\n\n"+
			"2. Second item")
	url := "https://example.com/org/settings"
	urlLine := -1
	for i, line := range lines {
		if strings.Contains(line, url) {
			urlLine = i
		}
	}
	if urlLine == -1 {
		t.Fatalf("URL broken or missing in rendered list: %q", lines)
	}
	if strings.Contains(lines[urlLine], "setting ") || strings.Contains(lines[urlLine], "Level") || strings.Contains(lines[urlLine], "Under") {
		t.Fatalf("URL line glued to neighboring paragraph text: %q", lines[urlLine])
	}
	joined := strings.Join(lines, "\n")
	if strings.Contains(joined, "setting"+url) || strings.Contains(joined, url+"Under") {
		t.Fatalf("list paragraphs fused around the URL: %q", joined)
	}
	if !strings.Contains(joined, "Under the settings page") || !strings.Contains(joined, "Second item") {
		t.Fatalf("list content lost in preprocessing: %q", joined)
	}
}

// Glamour can place punctuation immediately following a styled span on its own
// row at a list wrap boundary. Punctuation must remain attached to a word even
// when the preceding text and punctuation use different ANSI styles.
func TestStyledListPunctuationNeverOccupiesItsOwnLine(t *testing.T) {
	markdown := "1. That produced **genuinely duplicated rows**, while the persisted Markdown remained correct and readable in the transcript."
	for _, width := range []int{21, 31, 100} {
		lines := proseLines(t, width, markdown)
		for _, line := range lines {
			if strings.Trim(line, ",.;:!?…") == "" {
				t.Fatalf("width %d: punctuation orphaned on its own line: %q in %q", width, line, lines)
			}
		}
	}
}

func TestIntentionalStandalonePunctuationIsPreserved(t *testing.T) {
	m := testModel()
	m.width, m.height = 31, 24
	m.resize()

	markdown := "Before.\n\n```text\n,\n```\n\nAfter."
	rendered := xansi.Strip(m.renderMarkdown(markdown))
	found := false
	for _, line := range strings.Split(rendered, "\n") {
		if strings.TrimSpace(line) == "," {
			found = true
		}
	}
	if !found {
		t.Fatalf("intentional punctuation-only code line was rewritten: %q", rendered)
	}
}

// The preprocessor must leave paragraph structure outside list items alone,
// and never rewrite blank lines inside fenced code blocks.
func TestHardBreakListParagraphsLeavesNonListContentAlone(t *testing.T) {
	plain := "First paragraph.\n\nSecond paragraph.\n\n```text\n- not a list\n\nstill code\n```"
	if got := hardBreakListParagraphs(plain); got != plain {
		t.Fatalf("non-list markdown rewritten:\n got %q\nwant %q", got, plain)
	}
	loose := "- alpha\n\n- beta"
	if got := hardBreakListParagraphs(loose); got != loose {
		t.Fatalf("blank line before a new bullet rewritten: %q", got)
	}
}
