package main

import (
	"strings"

	xansi "github.com/charmbracelet/x/ansi"
)

// markdownCheckpoint freezes Glamour output for the completed prefix of a
// streaming assistant message so each delta only re-renders the open tail.
type markdownCheckpoint struct {
	source   string
	rendered string
	width    int
}

// markdownStablePrefix is the longest leading chunk that will not change as
// more tokens arrive: everything through the last blank line outside a fence.
// An empty result means the whole document is still mutable.
func markdownStablePrefix(source string) string {
	if source == "" {
		return ""
	}
	normalized := strings.ReplaceAll(source, "\r\n", "\n")
	inFence := false
	lastStable := 0
	offset := 0
	for offset < len(normalized) {
		nl := strings.IndexByte(normalized[offset:], '\n')
		var line string
		var next int
		if nl < 0 {
			line = normalized[offset:]
			next = len(normalized)
		} else {
			line = normalized[offset : offset+nl]
			next = offset + nl + 1
		}
		trimmed := strings.TrimLeft(line, " \t")
		if strings.HasPrefix(trimmed, "```") || strings.HasPrefix(trimmed, "~~~") {
			inFence = !inFence
		}
		if !inFence && strings.TrimSpace(line) == "" && offset > 0 {
			lastStable = next
		}
		offset = next
		if nl < 0 {
			break
		}
	}
	if lastStable <= 0 || lastStable >= len(normalized) {
		return ""
	}
	// Ignore tiny prefixes — the join cost dominates a short Glamour call.
	if lastStable < 16 {
		return ""
	}
	return normalized[:lastStable]
}

func trimRenderedMarkdownEdges(text string) string {
	lines := strings.Split(text, "\n")
	start, end := 0, len(lines)
	for start < end && strings.TrimSpace(xansi.Strip(lines[start])) == "" {
		start++
	}
	for end > start && strings.TrimSpace(xansi.Strip(lines[end-1])) == "" {
		end--
	}
	return strings.Join(lines[start:end], "\n")
}

func joinRenderedMarkdown(prefix, tail string) string {
	prefix = trimRenderedMarkdownEdges(prefix)
	tail = trimRenderedMarkdownEdges(tail)
	switch {
	case prefix == "":
		return tail
	case tail == "":
		return prefix
	default:
		return prefix + "\n\n" + tail
	}
}

func (m *model) renderMarkdownFragment(markdown string) string {
	if m.markdownRenderer == nil {
		return markdown
	}
	rendered, err := m.markdownRenderer.Render(hardBreakListParagraphs(markdown))
	if err != nil {
		return markdown
	}
	width := max(1, m.contentWidth()-transcriptAlign)
	rendered = clampOverflowingLines(trimRenderedMarkdownEdges(rendered), width)
	return attachOrphanedPunctuation(rendered, markdown, width)
}

// attachOrphanedPunctuation repairs a Glamour wrapping defect where punctuation
// immediately after a styled inline span can be emitted on a row by itself.
// It rejoins the pair when it fits, or moves the preceding ANSI-styled word
// with the punctuation when it does not. Explicit punctuation-only source
// lines (including lines in fenced code) are left untouched.
func attachOrphanedPunctuation(rendered, markdown string, width int) string {
	explicit := make(map[string]int)
	for _, line := range strings.Split(strings.ReplaceAll(markdown, "\r\n", "\n"), "\n") {
		if punctuation := standalonePunctuation(line); punctuation != "" {
			explicit[punctuation]++
		}
	}

	lines := strings.Split(rendered, "\n")
	for i := 1; i < len(lines); i++ {
		punctuation := standalonePunctuation(xansi.Strip(lines[i]))
		if punctuation == "" {
			continue
		}
		if explicit[punctuation] > 0 {
			explicit[punctuation]--
			continue
		}
		combined := lines[i-1] + strings.TrimLeft(lines[i], " \t")
		rewrapped := []string{combined}
		if xansi.StringWidth(combined) > width {
			previous, attached, ok := moveLastWordToPunctuation(lines[i-1], lines[i])
			if ok {
				rewrapped = []string{previous, attached}
			} else {
				rewrapped = []string{lines[i-1], lines[i]}
			}
		}
		lines = append(lines[:i-1], append(rewrapped, lines[i+1:]...)...)
		i += len(rewrapped) - 2
	}
	return strings.Join(lines, "\n")
}

func moveLastWordToPunctuation(previous, punctuationLine string) (string, string, bool) {
	plain := strings.TrimRight(xansi.Strip(previous), " \t")
	wordStart := strings.LastIndexAny(plain, " \t") + 1
	if wordStart <= 0 || wordStart >= len(plain) {
		return previous, punctuationLine, false
	}
	prefixWidth := xansi.StringWidth(plain[:wordStart])
	lineWidth := xansi.StringWidth(previous)
	prefix := strings.TrimRight(xansi.Cut(previous, 0, prefixWidth), " \t")
	word := xansi.Cut(previous, prefixWidth, lineWidth)
	indent := len(xansi.Strip(punctuationLine)) - len(strings.TrimLeft(xansi.Strip(punctuationLine), " \t"))
	attached := strings.Repeat(" ", indent) + word + strings.TrimLeft(punctuationLine, " \t")
	return prefix, attached, true
}

func standalonePunctuation(line string) string {
	trimmed := strings.TrimSpace(line)
	if trimmed == "" || strings.Trim(trimmed, ",.;:!?…") != "" {
		return ""
	}
	return trimmed
}

func (m *model) clearMarkdownCheckpoint() {
	m.liveMarkdown = markdownCheckpoint{}
}

func (m *model) renderMarkdownStreaming(markdown string) string {
	if m.markdownRenderer == nil || markdown == "" {
		return markdown
	}
	normalized := strings.ReplaceAll(markdown, "\r\n", "\n")
	cp := m.liveMarkdown
	if cp.width != m.contentWidth() || cp.source == "" || !strings.HasPrefix(normalized, cp.source) {
		rendered := m.renderMarkdownFragment(normalized)
		if prefix := markdownStablePrefix(normalized); prefix != "" {
			m.liveMarkdown = markdownCheckpoint{
				source:   prefix,
				rendered: m.renderMarkdownFragment(prefix),
				width:    m.contentWidth(),
			}
		} else {
			m.clearMarkdownCheckpoint()
		}
		return rendered
	}

	stable := markdownStablePrefix(normalized)
	if len(stable) > len(cp.source) {
		grown := normalized[len(cp.source):len(stable)]
		m.liveMarkdown = markdownCheckpoint{
			source:   stable,
			rendered: joinRenderedMarkdown(cp.rendered, m.renderMarkdownFragment(grown)),
			width:    m.contentWidth(),
		}
		cp = m.liveMarkdown
	}
	tail := strings.TrimPrefix(normalized, cp.source)
	return joinRenderedMarkdown(cp.rendered, m.renderMarkdownFragment(tail))
}
