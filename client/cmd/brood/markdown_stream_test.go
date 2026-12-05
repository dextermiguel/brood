package main

import (
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"
)

func TestMarkdownStablePrefixStopsAtLastBlankLineOutsideFence(t *testing.T) {
	source := "A title line that is long enough.\n\nfirst paragraph also long enough\n\nsecond paragraph still growing"
	got := markdownStablePrefix(source)
	if !strings.HasSuffix(got, "first paragraph also long enough\n\n") {
		t.Fatalf("prefix = %q", got)
	}
	if strings.Contains(got, "second paragraph") {
		t.Fatalf("prefix included the open tail: %q", got)
	}
}

func TestMarkdownStablePrefixDoesNotSplitAnOpenFence(t *testing.T) {
	source := "An introduction long enough to freeze.\n\n```go\nfunc main() {\n\nfmt.Println(1)\n"
	got := markdownStablePrefix(source)
	if got != "An introduction long enough to freeze.\n\n" {
		t.Fatalf("prefix = %q", got)
	}
}

func TestMarkdownStablePrefixEmptyWhenNothingHasSettled(t *testing.T) {
	if got := markdownStablePrefix("still one paragraph"); got != "" {
		t.Fatalf("prefix = %q", got)
	}
}

func TestStreamingMarkdownFreezesPrefixAndKeepsVisibleText(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.receiving = true

	parts := []string{
		"# Hello there friends\n\n",
		"first paragraph is complete now.\n\n",
		"second paragraph begins",
		" and continues to grow.\n\n",
		"```elixir\nIO.puts(:ok)\n```\n",
	}
	var source string
	var last string
	for _, part := range parts {
		source += part
		last = m.renderMarkdown(source)
		settled := testModel()
		settled.width, settled.height = m.width, m.height
		settled.resize()
		want := renderedGeometry(settled.renderMarkdown(source))
		if got := renderedGeometry(last); got != want {
			t.Fatalf("streamed geometry differs from full render after %q:\n got %q\nwant %q", part, got, want)
		}
		if blankRows := maxConsecutiveBlankRows(xansi.Strip(last)); blankRows > 1 {
			t.Fatalf("streamed render grew %d consecutive blank rows after %q: %q", blankRows, part, xansi.Strip(last))
		}
	}
	visible := xansi.Strip(last)
	for _, want := range []string{"Hello", "first paragraph", "second paragraph", "IO.puts"} {
		if !strings.Contains(visible, want) {
			t.Fatalf("missing %q in streamed output:\n%s", want, visible)
		}
	}
	if m.liveMarkdown.source == "" {
		t.Fatal("expected a frozen prefix after completed paragraphs")
	}
	if !strings.HasPrefix(source, m.liveMarkdown.source) {
		t.Fatalf("checkpoint %q is not a prefix of the source", m.liveMarkdown.source)
	}
	if strings.Contains(m.liveMarkdown.source, "IO.puts") {
		t.Fatal("open tail was frozen into the checkpoint")
	}
}

func renderedGeometry(text string) string {
	lines := strings.Split(xansi.Strip(text), "\n")
	for index := range lines {
		lines[index] = strings.TrimRight(lines[index], " \t")
	}
	return strings.Join(lines, "\n")
}

func maxConsecutiveBlankRows(text string) int {
	maxBlank, blank := 0, 0
	for _, line := range strings.Split(text, "\n") {
		if strings.TrimSpace(line) == "" {
			blank++
			if blank > maxBlank {
				maxBlank = blank
			}
		} else {
			blank = 0
		}
	}
	return maxBlank
}
