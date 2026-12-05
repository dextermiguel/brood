package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestOutsideApprovalEventAndSnapshotInApproveMode(t *testing.T) {
	for _, delivery := range []string{"event", "snapshot"} {
		t.Run(delivery, func(t *testing.T) {
			m := testModel()
			m.width, m.height = 100, 30
			m.ready = true
			m.activeAgentID = "agent-1"
			m.permissionMode = "approve"
			if delivery == "event" {
				var event protocolMessage
				if err := json.Unmarshal([]byte(`{"type":"event","event":"manual_approval.pending","agent_id":"agent-1","call_id":"call-1","reason":"outside_workdir","description":"Read external file","source":"File.read!(external_path)"}`), &event); err != nil {
					t.Fatal(err)
				}
				m.applyProtocol(event)
			} else {
				var snapshot conversationPayload
				if err := json.Unmarshal([]byte(`{"agent_id":"agent-1","permission_mode":"approve","pending_manual_approvals":[{"call_id":"call-1","reason":"outside_workdir","description":"Read external file","source":"File.read!(external_path)"}]}`), &snapshot); err != nil {
					t.Fatal(err)
				}
				m.setConversation(snapshot)
			}
			if !m.manualPanelActive() {
				t.Fatal("approve-mode request did not open panel")
			}
			view := normalizedView(m)
			for _, text := range []string{"Outside working directory", "this evaluation only", "not persistent", "Read external file", "File.read!", "enter/y allow", "n/esc deny"} {
				if !strings.Contains(view, text) {
					t.Fatalf("missing %q in %q", text, view)
				}
			}
			if m.permissionMode != "approve" || m.allowOutsideWorkdir {
				t.Fatal("pending request changed permissions")
			}
		})
	}
}

func TestOutsideApprovalDecisionsDoNotGrantPersistentAccess(t *testing.T) {
	for _, tc := range []struct {
		name     string
		key      tea.KeyMsg
		decision string
	}{
		{"enter", tea.KeyMsg{Type: tea.KeyEnter}, "allow"},
		{"y", tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("y")}, "allow"},
		{"escape", tea.KeyMsg{Type: tea.KeyEsc}, "deny"},
		{"n", tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("n")}, "deny"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m, writer := recordingModel()
			m.width, m.height = 100, 30
			m.ready, m.loading = true, false
			m.activeAgentID = "agent-1"
			m.permissionMode = "approve"
			m.defaultPermissionMode = "manual"
			m.queueManualApproval(manualApprovalPayload{CallID: "call-1", Reason: "outside_workdir", Source: "File.read!(external_path)"})
			updated, cmd := m.Update(tc.key)
			got := updated.(model)
			if cmd == nil {
				t.Fatal("decision did not send RPC")
			}
			cmd()
			var request struct {
				Params map[string]any `json:"params"`
			}
			if err := json.Unmarshal([]byte(writer.requested("conversation.manual_approval")), &request); err != nil {
				t.Fatal(err)
			}
			if len(request.Params) != 3 || request.Params["agent_id"] != "agent-1" || request.Params["call_id"] != "call-1" || request.Params["decision"] != tc.decision {
				t.Fatalf("unexpected decision params: %#v", request.Params)
			}
			if got.manualPanelActive() {
				t.Fatal("resolved entry still shown")
			}
			if got.permissionMode != "approve" || got.defaultPermissionMode != "manual" || got.allowOutsideWorkdir {
				t.Fatal("one-evaluation decision changed permissions")
			}
			if writer.requested("agents.update") != "" || writer.requested("defaults.update") != "" {
				t.Fatal("one-evaluation decision sent persistent update")
			}
		})
	}
}

func TestLegacyManualApprovalDoesNotShowOutsideNotice(t *testing.T) {
	for _, reason := range []string{"", "manual approval required"} {
		m := testModel()
		m.queueManualApproval(manualApprovalPayload{CallID: "manual", Reason: reason, Source: "1 + 1"})
		view := strings.Join(m.manualPanelLines(100), "\n")
		if strings.Contains(view, "Outside working directory") || strings.Contains(view, "not persistent") {
			t.Fatalf("manual request got scope warning: %q", view)
		}
		if !strings.Contains(view, "1 + 1") {
			t.Fatal("manual source missing")
		}
	}
}
