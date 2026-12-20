package main

import (
	"strings"
	"testing"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

func TestComposerRendersAsABoxWithRuntimeOnTheBottomRule(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.provider, m.model, m.permissionMode, m.effort = "xai", "grok-4.6", "allow_all", "high"
	m.resize()

	plain := xansi.Strip(m.renderComposerBox())
	lines := strings.Split(plain, "\n")
	if len(lines) != 3 {
		t.Fatalf("box rows = %d, want top + input + bottom:\n%s", len(lines), plain)
	}
	if !strings.HasPrefix(lines[0], "╭") || !strings.HasSuffix(lines[0], "╮") {
		t.Fatalf("top rule = %q", lines[0])
	}
	if !strings.HasPrefix(lines[1], "│") || !strings.Contains(lines[1], "❯") || !strings.HasSuffix(lines[1], "│") {
		t.Fatalf("input row = %q", lines[1])
	}
	if !strings.HasPrefix(lines[2], "╰") || !strings.HasSuffix(lines[2], "╯") {
		t.Fatalf("bottom rule = %q", lines[2])
	}
	if !strings.Contains(lines[2], "xai · grok-4.6 · high · allow-all") {
		t.Fatalf("bottom rule missing provider/model/effort/permission: %q", lines[2])
	}
	if !strings.HasPrefix(lines[2], "╰─") {
		t.Fatalf("meta should sit on the right of the bottom rule: %q", lines[2])
	}
	if !strings.HasSuffix(lines[2], "allow-all ╯") && !strings.HasSuffix(strings.TrimRight(lines[2], " "), "allow-all ╯") {
		t.Fatalf("meta should be right-aligned on the bottom rule: %q", lines[2])
	}
	if at := strings.Index(lines[2], "xai"); at < m.contentWidth()/2 {
		t.Fatalf("meta is not on the right half of the rule (col %d): %q", at, lines[2])
	}
	if got := lipgloss.Width(lines[0]); got != m.contentWidth() {
		t.Fatalf("top rule width = %d, want %d", got, m.contentWidth())
	}
	if got := lipgloss.Width(lines[2]); got != m.contentWidth() {
		t.Fatalf("bottom rule width = %d, want %d", got, m.contentWidth())
	}

}

func TestComposerBoxHyphenatesPermissionMode(t *testing.T) {
	m := testModel()
	m.permissionMode = "allow_all"
	if got := m.composerBoxMeta(); got != "allow-all" {
		t.Fatalf("meta = %q", got)
	}
	m.provider, m.model, m.effort = "xai", "grok-4.6", "high"
	if got := m.composerBoxMeta(); got != "xai · grok-4.6 · high · allow-all" {
		t.Fatalf("meta = %q", got)
	}
}

func TestComposerBoxOmitsMetaWhenDisconnected(t *testing.T) {
	m := testModel()
	m.provider, m.model, m.permissionMode = "xai", "grok-4.6", "allow_all"
	m.backendStopped = true
	if got := m.composerBoxMeta(); got != "" {
		t.Fatalf("disconnected meta = %q", got)
	}
}

func TestComposerRowsIncludeBoxChrome(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	if m.composer.Height() != 1 {
		t.Fatalf("textarea height = %d, want 1", m.composer.Height())
	}
	if got := m.composerRows(); got != 5 {
		t.Fatalf("composerRows = %d, want 5 (textarea + box + 2-row status gap)", got)
	}
}

func TestComposerBoxMetaUsesOffsetColor(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := testModel()
	m.width, m.height = 80, 24
	m.provider, m.model, m.permissionMode = "xai", "grok-4.6", "allow_all"
	m.resize()

	box := m.renderComposerBox()
	if !strings.Contains(box, "38;5;244") {
		t.Fatalf("provider/model/permission should use the offset color: %q", box)
	}
	bottom := strings.Split(xansi.Strip(box), "\n")[2]
	if !strings.Contains(bottom, "xai · grok-4.6 · allow-all") {
		t.Fatalf("offset color must not hide the meta text: %q", bottom)
	}
}

func TestComposerBoxRendersPersistentEffortAtNarrowWidth(t *testing.T) {
	m := testModel()
	m.width = 52
	m.provider = "codex"
	m.model = "gpt-6.2-sol"
	m.effort = "persistent"
	m.composer.SetWidth(46)

	box := xansi.Strip(m.renderComposerBox())
	if !strings.Contains(box, "persistent") {
		t.Fatalf("expected composer meta to render persistent effort at narrow width, got:\n%s", box)
	}
}
