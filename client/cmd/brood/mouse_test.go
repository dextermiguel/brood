package main

import (
	"bytes"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

type quitModel struct{}

func (quitModel) Init() tea.Cmd                       { return tea.Quit }
func (quitModel) Update(tea.Msg) (tea.Model, tea.Cmd) { return quitModel{}, tea.Quit }
func (quitModel) View() string                        { return "" }

// The wheel can only scroll the transcript if the terminal reports mouse
// events: without reporting, the emulator turns wheel motion into arrow keys,
// which drive composer history. This drives a real Program with the exact
// options main uses and asserts mouse tracking is actually negotiated.
func TestTerminalProgramEnablesMouseReportingForWheelScroll(t *testing.T) {
	var out bytes.Buffer
	options := append(terminalProgramOptions(false),
		tea.WithInput(strings.NewReader("")),
		tea.WithOutput(&out),
		tea.WithoutSignalHandler(),
	)
	program := tea.NewProgram(quitModel{}, options...)
	done := make(chan error, 1)
	go func() { _, err := program.Run(); done <- err }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("program run: %v", err)
		}
	case <-time.After(5 * time.Second):
		program.Kill()
		t.Fatal("program did not settle")
	}
	for _, sequence := range []string{"[?1002h", "[?1006h"} {
		if !strings.Contains(out.String(), sequence) {
			t.Fatalf("mouse tracking sequence %q was not emitted; the wheel would scroll composer history", sequence)
		}
	}
	if !strings.Contains(out.String(), "[?1049h") {
		t.Fatalf("alt screen was not entered; output %q", out.String())
	}
}

func scrollableModel() model {
	m := testModel()
	m.loading = false
	m.width, m.height = 40, 12
	m.messages = []message{{role: "Brood", body: strings.Repeat("line\n", 60)}}
	m.resize()
	m.conversation.GotoBottom()
	return m
}

// PgUp/PgDn keep their page-sized scroll of the transcript.
func TestTranscriptScrollsWithPageKeys(t *testing.T) {
	m := scrollableModel()

	next, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyPgUp})
	if !consumed || next.conversation.AtBottom() {
		t.Fatalf("pgup on an empty composer must scroll the transcript up (consumed=%v offset=%d)", consumed, next.conversation.YOffset)
	}
	offset := next.conversation.YOffset
	next, _, consumed = next.handleKey(tea.KeyMsg{Type: tea.KeyPgDown})
	if !consumed || next.conversation.YOffset <= offset {
		t.Fatalf("pgdown must scroll back toward the bottom (consumed=%v offset=%d)", consumed, next.conversation.YOffset)
	}
}

// The reported bug: the wheel scrolled composer history instead of the
// conversation. A wheel event must move the transcript and leave the draft
// (and its history navigation) untouched.
func TestWheelScrollsTranscriptNotComposerHistory(t *testing.T) {
	m := scrollableModel()
	m.userHistory = []string{"an older message"}
	m.composer.SetValue("draft in progress")

	updated, _ := m.Update(tea.MouseMsg{Button: tea.MouseButtonWheelUp, Action: tea.MouseActionPress})
	scrolled := updated.(model)
	if scrolled.conversation.AtBottom() {
		t.Fatalf("wheel up must scroll the transcript, offset=%d", scrolled.conversation.YOffset)
	}
	if scrolled.pinnedToBottom {
		t.Fatal("scrolling away from the bottom must leave follow mode")
	}
	if got := scrolled.composer.Value(); got != "draft in progress" {
		t.Fatalf("wheel disturbed the draft: %q", got)
	}

	updated, _ = scrolled.Update(tea.MouseMsg{Button: tea.MouseButtonWheelDown, Action: tea.MouseActionPress})
	back := updated.(model)
	if back.conversation.YOffset <= scrolled.conversation.YOffset {
		t.Fatalf("wheel down must scroll back toward the newest output, offset=%d", back.conversation.YOffset)
	}
	if back.composer.Value() != "draft in progress" {
		t.Fatal("wheel down disturbed the draft")
	}
}

// Overlays own the whole frame; the wheel must not move the transcript behind
// one of them.
func TestWheelIgnoredWhileOverlayVisible(t *testing.T) {
	m := scrollableModel()
	m.showHelp = true
	offset := m.conversation.YOffset

	updated, _ := m.Update(tea.MouseMsg{Button: tea.MouseButtonWheelUp, Action: tea.MouseActionPress})
	if got := updated.(model).conversation.YOffset; got != offset {
		t.Fatalf("overlay wheel scrolled the transcript: %d -> %d", offset, got)
	}
}

// Arrows stay with the composer: an empty-composer up recalls history and must
// leave the viewport where it is.
func TestArrowsDoNotScrollTranscript(t *testing.T) {
	m := scrollableModel()
	m.userHistory = []string{"recall me"}

	next, _, _ := m.handleKey(tea.KeyMsg{Type: tea.KeyUp})
	if !next.conversation.AtBottom() {
		t.Fatalf("up must not scroll the transcript, offset=%d", next.conversation.YOffset)
	}
	if got := next.composer.Value(); got != "recall me" {
		t.Fatalf("up must recall history, got %q", got)
	}
}
