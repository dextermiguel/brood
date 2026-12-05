package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func secretFixture() *secretPayload {
	return &secretPayload{
		Name:   "EXA_API_KEY",
		Prompt: "Exa API key for web search",
		Hint:   "https://dashboard.exa.ai/api-keys",
	}
}

func secretModel() model {
	m := testModel()
	m.loading = false
	m.activeAgentID = "a1"
	m.agents = []agentSummary{{ID: "a1"}, {ID: "a2"}}
	return m
}

func framedSecretModel() model {
	m := secretModel()
	m.width, m.height = 80, 24
	m.messages = []message{{role: "You", body: "set up exa"}}
	m.resize()
	return m
}

func TestSnapshotWithPendingSecretOpensPanel(t *testing.T) {
	m := secretModel()
	snapshot := `{"conversation":{"agent_id":"a1","messages":[],"status":"idle","pending_secret":{"name":"EXA_API_KEY","prompt":"Exa search"}}}`
	m.applyProtocol(protocolMessage{Type: "response", Result: []byte(snapshot)})
	if m.pendingSecret == nil || !m.secretPanelActive() {
		t.Fatalf("snapshot with pending_secret should open the panel: pending=%v open=%v", m.pendingSecret, m.secretPanelOpen)
	}
	if m.pendingSecret.Name != "EXA_API_KEY" {
		t.Fatalf("pending name = %q", m.pendingSecret.Name)
	}
}

func TestPendingSecretRendersMaskedAndOmitsValue(t *testing.T) {
	m := framedSecretModel()
	m.setPendingSecret(secretFixture())
	m.secretValue = "sk-exa-never-on-screen"
	view := m.View()
	plain := xansi.Strip(view)
	if !strings.Contains(plain, "EXA_API_KEY") {
		t.Fatalf("panel should name the secret:\n%s", plain)
	}
	if !strings.Contains(plain, "never shown to the agent") {
		t.Fatalf("panel should promise agent-blind storage:\n%s", plain)
	}
	if strings.Contains(plain, "sk-exa-never-on-screen") {
		t.Fatalf("typed secret leaked into the view:\n%s", plain)
	}
	if !strings.Contains(plain, "•") {
		t.Fatalf("typed secret should render as bullets:\n%s", plain)
	}
}

func TestSecretEnterSubmitsWithoutTranscriptLeak(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "a1"
	m.width, m.height = 80, 24
	m.resize()
	m.setPendingSecret(secretFixture())
	m.secretValue = "sk-exa-never-on-screen"

	next, cmd := m.handleSecretKey(tea.KeyMsg{Type: tea.KeyEnter})
	runCmd(cmd)
	if next.secretPanelActive() || next.pendingSecret != nil {
		t.Fatal("submit should close the panel and drop pending state")
	}
	if next.secretValue != "" {
		t.Fatal("submit must clear the in-memory value")
	}
	line := writer.requested("secret.submit")
	if line == "" {
		t.Fatal("submit should send secret.submit")
	}
	if !strings.Contains(line, `"name":"EXA_API_KEY"`) || !strings.Contains(line, `"value":"sk-exa-never-on-screen"`) {
		t.Fatalf("submit request missing name/value: %s", line)
	}
	if strings.Contains(xansi.Strip(next.View()), "sk-exa-never-on-screen") {
		t.Fatal("value leaked into the view after submit")
	}
	if strings.Contains(messageBodies(next.messages), "sk-exa-never-on-screen") {
		t.Fatal("value leaked into the transcript")
	}
}

func TestSecretEscPostponesAndAnswerReopens(t *testing.T) {
	m := secretModel()
	m.setPendingSecret(secretFixture())
	next, _ := m.handleSecretKey(tea.KeyMsg{Type: tea.KeyEsc})
	if next.secretPanelOpen || next.pendingSecret == nil {
		t.Fatal("esc should close the panel but keep the secret pending")
	}
	reopened, _, ok := next.runSlashCommand("/answer")
	if !ok || !reopened.secretPanelActive() {
		t.Fatal("/answer should reopen the secret form while one is pending")
	}
}

func TestSecretCtrlDCancels(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "a1"
	m.setPendingSecret(secretFixture())
	m.secretValue = "sk-should-not-be-sent"
	next, cmd := m.handleSecretKey(tea.KeyMsg{Type: tea.KeyCtrlD})
	runCmd(cmd)
	if next.pendingSecret != nil || next.secretValue != "" {
		t.Fatal("decline should drop pending state and the typed value")
	}
	line := writer.requested("secret.cancel")
	if line == "" {
		t.Fatal("decline should send secret.cancel")
	}
	if strings.Contains(line, "sk-should-not-be-sent") {
		t.Fatalf("decline must not send the typed value: %s", line)
	}
}

func TestSecretPendingEventOpensAndClearedCloses(t *testing.T) {
	m := secretModel()
	m.applyProtocol(protocolMessage{Event: "secret.pending", AgentID: "a1", Secret: secretFixture()})
	if !m.secretPanelActive() {
		t.Fatal("secret.pending should open the panel for the active agent")
	}
	m.applyProtocol(protocolMessage{Event: "secret.cleared", AgentID: "a1"})
	if m.secretPanelOpen || m.pendingSecret != nil {
		t.Fatal("secret.cleared should close the panel and clear pending state")
	}
}

func TestSnapshotWithoutPendingSecretClearsPanel(t *testing.T) {
	m := secretModel()
	m.setPendingSecret(secretFixture())
	m.applyProtocol(protocolMessage{Type: "response", Result: []byte(`{"conversation":{"agent_id":"a1","messages":[],"status":"idle"}}`)})
	if m.pendingSecret != nil || m.secretPanelOpen {
		t.Fatal("a snapshot without pending_secret must clear secret state")
	}
}
