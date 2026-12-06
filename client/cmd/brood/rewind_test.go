package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestUserRewindChoicesNewestFirst(t *testing.T) {
	choices := userRewindChoices([]message{
		{role: "You", body: "first"},
		{role: "Brood", body: "ok"},
		{role: "You", body: "second"},
	})
	if len(choices) != 2 || choices[0].preview != "second" || choices[1].preview != "first" {
		t.Fatalf("choices = %#v", choices)
	}
}

func TestEscOpensRewindPicker(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 24
	m.resize()
	m.messages = []message{{role: "You", body: "go back here"}, {role: "Brood", body: "ok"}}
	next, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEsc})
	if !consumed || !next.showRewind {
		t.Fatalf("esc should open rewind: rewind=%t consumed=%t", next.showRewind, consumed)
	}
	if len(next.rewindChoices) != 1 || next.rewindChoices[0].preview != "go back here" {
		t.Fatalf("picker = %#v", next.rewindChoices)
	}
	view := xansi.Strip(next.rewindView())
	if !strings.Contains(view, "go back here") || !strings.Contains(view, "enter fork") {
		t.Fatalf("rewind view = %q", view)
	}
}

func TestRewindThroughCountsPersistentPrefix(t *testing.T) {
	m := testModel()
	m.historyOmitted = 4
	m.messages = []message{
		{role: "You", body: "a"},
		{role: "Brood", body: "b"},
		{role: "You", body: "c"},
	}
	choices := userRewindChoices(m.messages)
	// newest is "c" at local index 2; persistent rows through it = 3; through = 4+3-1 = 6
	if got := m.rewindThrough(choices[0]); got != 6 {
		t.Fatalf("through = %d, want 6", got)
	}
}

func TestRewindEnterRequestsFork(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.messages = []message{{role: "You", body: "start"}, {role: "Brood", body: "ok"}}
	m.openRewindPicker()
	_, cmd := m.handleRewindKey(tea.KeyMsg{Type: tea.KeyEnter})
	runCmd(cmd)
	got := writer.requested("conversation.fork")
	if !strings.Contains(got, `"agent_id":"agent-1"`) || !strings.Contains(got, `"through":`) {
		t.Fatalf("fork request = %q", got)
	}
}

func TestRewindExcludesCompactionSummaryAndPreservesServerIndices(t *testing.T) {
	m := testModel()
	m.messages = fromAPI([]apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\nEarlier work"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 80% → 10% · summarized 50 messages"},
		{Role: "user", Text: "real follow-up prompt"},
		{Role: "assistant", Text: "done"},
	})

	choices := userRewindChoices(m.messages)
	if len(choices) != 1 || choices[0].preview != "real follow-up prompt" {
		t.Fatalf("rewind choices = %#v, want only real follow-up prompt", choices)
	}
	// Server indices: 0=summary, 1=compaction marker, 2=real follow-up prompt.
	if got := m.rewindThrough(choices[0]); got != 2 {
		t.Fatalf("rewind through = %d, want 2", got)
	}
}
