package main

import (
	tea "github.com/charmbracelet/bubbletea"
	"strings"
	"testing"
)

func TestNewAgentKeyFromRoster(t *testing.T) {
	for _, key := range []rune{'n', 'N'} {
		for _, panel := range []string{"none", "manual", "question", "secret"} {
			t.Run(string(key)+"/"+panel, func(t *testing.T) {
				m, writer := recordingModel()
				m.loading = false
				m.showAgentList = true
				switch panel {
				case "manual":
					m.manualPanelOpen = true
					m.pendingManualApprovals = []manualApprovalPayload{{CallID: "call"}}
				case "question":
					m.questionPanelOpen = true
					m.pendingQuestion = &questionPayload{}
				case "secret":
					m.secretPanelOpen = true
					m.pendingSecret = &secretPayload{Name: "KEY"}
				}
				next, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{key}})
				got := next.(model)
				if got.showAgentList || !got.creatingAgent {
					t.Fatal("new-agent key did not leave roster and begin creation")
				}
				runCmd(cmd)
				if !strings.Contains(strings.Join(writer.lines, "\n"), `"method":"agents.create"`) {
					t.Fatalf("missing create request: %v", writer.lines)
				}
			})
		}
	}
}
