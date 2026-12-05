package main

import (
	"strings"
	"testing"
	"unicode/utf8"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func mentionTestFiles() []projectFile {
	return []projectFile{
		{Path: "README.md", Kind: "file"},
		{Path: "lib", Kind: "dir"},
		{Path: "lib/prompt.ex", Kind: "file"},
		{Path: "lib/notes.txt", Kind: "file"},
		{Path: "server/lib/brood/server/prompt.ex", Kind: "file"},
	}
}

func mentionModel(files []projectFile, draft string) model {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 24
	m.projectFiles = files
	m.composer.SetValue(draft)
	m.composer.SetCursor(utf8.RuneCountInString(draft))
	m.syncComposerHeight()
	m.resize()
	return m
}

func TestMentionTokenAtCursorIgnoresEmails(t *testing.T) {
	if got := mentionTokenAt("alice@x.ai", utf8.RuneCountInString("alice@x.ai")); got.ok {
		t.Fatalf("email triggered a mention: %+v", got)
	}
	got := mentionTokenAt("look at @prompt.ex", utf8.RuneCountInString("look at @prompt.ex"))
	if !got.ok || got.query != "prompt.ex" {
		t.Fatalf("path mention = %+v", got)
	}
	mid := mentionTokenAt("see @lib/prompt.ex please", utf8.RuneCountInString("see @lib/pro"))
	if !mid.ok || mid.query != "lib/prompt.ex" {
		t.Fatalf("cursor inside token = %+v", mid)
	}
}

func TestMentionRankingPrefersBasenamePrefix(t *testing.T) {
	got := rankMentionMatches(mentionTestFiles(), "prompt", 8)
	if len(got) < 2 || got[0].Path != "lib/prompt.ex" {
		t.Fatalf("rank = %#v, want basename lib/prompt.ex first", got)
	}
}

func TestSlashMenuWinsOverMentionTrigger(t *testing.T) {
	m := mentionModel(mentionTestFiles(), "/help")
	if m.showingMentionMenu() {
		t.Fatal("slash draft must not open the mention menu")
	}
	if !m.showingCommandMenu() {
		t.Fatal("slash draft should still open the command menu")
	}
}

func TestTabInsertsMentionWithoutSending(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.projectFiles = mentionTestFiles()
	m.composer.SetValue("look at @pro")
	m.composer.SetCursor(utf8.RuneCountInString("look at @pro"))
	if !m.showingMentionMenu() {
		t.Fatal("expected mention menu for @pro")
	}
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyTab})
	got := updated.(model)
	runCmd(cmd)
	if got.composer.Value() != "look at @lib/prompt.ex" {
		t.Fatalf("composer = %q", got.composer.Value())
	}
	if writer.requested("conversation.send") != "" {
		t.Fatalf("tab sent a message: %s", writer.requested("conversation.send"))
	}
}

func TestEnterInsertsMentionInsteadOfSending(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.projectFiles = mentionTestFiles()
	m.composer.SetValue("look at @pro")
	m.composer.SetCursor(utf8.RuneCountInString("look at @pro"))
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	runCmd(cmd)
	if got.composer.Value() != "look at @lib/prompt.ex" {
		t.Fatalf("composer = %q", got.composer.Value())
	}
	if writer.requested("conversation.send") != "" {
		t.Fatalf("enter sent while the mention menu was open: %s", writer.requested("conversation.send"))
	}
}

func TestEscapeDismissesMentionMenuAndKeepsDraft(t *testing.T) {
	m := mentionModel(mentionTestFiles(), "look at @pro")
	if !m.showingMentionMenu() {
		t.Fatal("expected mention menu")
	}
	updated, cmd, ok := m.handleKey(tea.KeyMsg{Type: tea.KeyEsc})
	if !ok {
		t.Fatal("esc should dismiss the mention menu")
	}
	_ = cmd
	if updated.composer.Value() != "look at @pro" {
		t.Fatalf("esc cleared the draft: %q", updated.composer.Value())
	}
	if updated.showingMentionMenu() {
		t.Fatal("esc should hide the mention menu")
	}
	if view := xansi.Strip(updated.mentionMenu()); strings.TrimSpace(view) != "" {
		t.Fatalf("dismissed menu still rendered: %q", view)
	}
}

func TestBareAtListsShortestPaths(t *testing.T) {
	got := rankMentionMatches(mentionTestFiles(), "", 3)
	if len(got) == 0 || got[0].Path != "lib" {
		t.Fatalf("bare @ rank = %#v, want shortest path first", got)
	}
}
