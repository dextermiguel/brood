package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// A paused stream must already be visible: no later tool event or tick should
// be necessary to render the most recently received text or tool arguments.
func TestStreamingDeltaVisibleBeforeFollowingEvent(t *testing.T) {
	for _, inline := range []bool{false, true} {
		name := "fullscreen"
		if inline {
			name = "inline"
		}
		t.Run(name, func(t *testing.T) {
			m := testModel()
			m.inline = inline
			next, _ := m.Update(tea.WindowSizeMsg{Width: 80, Height: 30})
			m = next.(model)
			for _, step := range []struct {
				event protocolMessage
				want  string
			}{
				{protocolMessage{Type: "event", Event: "assistant.delta", Text: "First streaming fragment"}, "First streaming fragment"},
				{protocolMessage{Type: "event", Event: "assistant.delta", Text: " plus another"}, "plus another"},
				{protocolMessage{Type: "event", Event: "assistant.completed", Text: "First streaming fragment plus another"}, ""},
				{protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "call-1", Code: `{"description":"Inspecting live","code":"1`}, "Inspecting live"},
				{protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "call-1", Code: ` + 2","description":"Inspecting live stream"}`}, "Inspecting live stream"},
			} {
				next, _ = m.Update(protocolEnvelopeMsg{message: step.event})
				m = next.(model)
				if got := xansi.Strip(m.View()); step.want != "" && !strings.Contains(got, step.want) {
					t.Fatalf("%s not visible immediately after %s: %q", step.want, step.event.Event, got)
				}
			}
		})
	}
}
