package main

import (
	"bytes"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func testModel() model {
	m := newModel(&backend{messages: make(chan protocolMessage)})
	m.activeAgentID, m.lastAgentFile = "", ""
	return m
}

type terminalInputProbe struct {
	text string
}

func (m terminalInputProbe) Init() tea.Cmd { return nil }
func (m terminalInputProbe) View() string  { return "" }
func (m terminalInputProbe) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	key, ok := msg.(tea.KeyMsg)
	if !ok {
		return m, nil
	}
	if key.Type == tea.KeyEnter {
		return m, tea.Quit
	}
	m.text += string(key.Runes)
	return m, nil
}

func TestTerminalProgramPreservesTypedInput(t *testing.T) {
	for _, inline := range []bool{false, true} {
		t.Run(map[bool]string{false: "fullscreen", true: "inline"}[inline], func(t *testing.T) {
			var output bytes.Buffer
			program := newTerminalProgram(terminalInputProbe{}, inline, strings.NewReader("ewe\r"), &output)
			final, err := program.Run()
			if err != nil {
				t.Fatal(err)
			}
			if got := final.(terminalInputProbe).text; got != "ewe" {
				t.Fatalf("typed input = %q, want %q", got, "ewe")
			}
		})
	}
}

func TestCloseSummaryCountsRunningAgentsAndKeepsBackgroundNotice(t *testing.T) {
	none := closeSummary(nil)
	if !strings.HasPrefix(none, "No agents are running.\n") ||
		!strings.Contains(none, "Agents continue running in the background even if the terminal is closed.") {
		t.Fatalf("empty roster summary = %q", none)
	}

	one := closeSummary([]agentSummary{
		{ID: "idle", Status: "idle"},
		{ID: "live", Status: "running"},
		{ID: "archived", Status: "inactive"},
	})
	if !strings.HasPrefix(one, "1 agent is running.\n") {
		t.Fatalf("one running summary = %q", one)
	}

	many := closeSummary([]agentSummary{
		{ID: "a", Status: "running"},
		{ID: "b", Status: "running"},
		{ID: "c", Status: "idle"},
	})
	if !strings.HasPrefix(many, "2 agents are running.\n") {
		t.Fatalf("two running summary = %q", many)
	}

	fromModel := closeSummaryFrom(model{agents: []agentSummary{{ID: "live", Status: "running"}}})
	if fromModel != one {
		t.Fatalf("closeSummaryFrom = %q, want %q", fromModel, one)
	}
}
