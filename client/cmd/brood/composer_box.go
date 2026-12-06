package main

import (
	"strings"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// composerBoxRows is the box chrome around the textarea: one top rule and
// one bottom rule. The input rows themselves stay on model.composer.Height.
const composerBoxRows = 2

// composerStatusGap is the two rows between the composer/drawer box and the
// footer: one row for the contextual hint bar and one blank breathing row.
const composerStatusGap = 2

// composerBoxGutter is the one-column pad inside each vertical border so
// the prompt is not flush against the box.
const composerBoxGutter = 1

// transcriptGutter lines conversation glyphs up with the composer ❯: the
// box border plus the inner gutter. transcriptAlign is the content-area
// column where prose starts, matching the first character after "❯ ".
const (
	transcriptGutter = 1 + composerBoxGutter
	transcriptAlign  = transcriptGutter + 2
)

func composerInnerWidth(width int) int {
	return max(1, width-2-2*composerBoxGutter)
}

func (m model) composerBoxMeta() string {
	if m.beamStatus() != "" {
		return ""
	}
	parts := make([]string, 0, 5)
	if m.provider != "" {
		parts = append(parts, m.provider)
	}
	if m.model != "" {
		parts = append(parts, m.model)
	}
	if m.effort != "" {
		parts = append(parts, m.effort)
	}
	if m.permissionMode != "" {
		parts = append(parts, strings.ReplaceAll(m.permissionMode, "_", "-"))
	}
	if m.orchestrator {
		parts = append(parts, "orchestrator")
	}
	return strings.Join(parts, " · ")
}

func (m model) renderComposerBox() string {
	return wrapComposerBox(m.composer.View(), m.contentWidth(), m.composerBoxMeta())
}

func wrapComposerBox(view string, width int, meta string) string {
	inner := composerInnerWidth(width)
	lines := strings.Split(view, "\n")
	if len(lines) == 0 {
		lines = []string{""}
	}
	var b strings.Builder
	b.WriteString(divider.Render("╭" + strings.Repeat("─", max(0, width-2)) + "╮"))
	gutter := strings.Repeat(" ", composerBoxGutter)
	bar := divider.Render("│")
	for _, line := range lines {
		b.WriteByte('\n')
		b.WriteString(bar)
		b.WriteString(gutter)
		b.WriteString(fitLine(line, inner))
		b.WriteString(gutter)
		b.WriteString(bar)
	}
	b.WriteByte('\n')
	b.WriteString(renderComposerBoxBottom(width, meta))
	return b.String()
}

func renderComposerBoxBottom(width int, meta string) string {
	if strings.TrimSpace(meta) == "" {
		return divider.Render("╰" + strings.Repeat("─", max(0, width-2)) + "╯")
	}
	label := styleComposerBoxMeta(strings.TrimSpace(meta), max(1, width-4))
	rest := width - 2 - lipgloss.Width(label)
	return divider.Render("╰"+strings.Repeat("─", max(0, rest))) + label + divider.Render("╯")
}

func styleComposerBoxMeta(meta string, budget int) string {
	if lipgloss.Width(meta) > budget {
		meta = xansi.Truncate(meta, budget, "…")
	}
	parts := strings.Split(meta, " · ")
	styled := make([]string, 0, len(parts))
	for _, part := range parts {
		if part == "" {
			continue
		}
		styled = append(styled, offsetStyle.Render(part))
	}
	if len(styled) == 0 {
		return ""
	}
	return " " + strings.Join(styled, divider.Render(" · ")) + " "
}

func fitLine(s string, width int) string {
	if width <= 0 {
		return ""
	}
	if lipgloss.Width(s) > width {
		return xansi.Truncate(s, width, "…")
	}
	return s + strings.Repeat(" ", max(0, width-lipgloss.Width(s)))
}
