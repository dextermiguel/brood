package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestOrchestratorCommandTogglesActiveConversationAndSurfacesBadge(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.provider = "antigravity"
	m.model = "gemini-4-neon"
	m.effort = "high"
	m.permissionMode = "manual"

	if strings.Contains(m.composerBoxMeta(), "orchestrator") {
		t.Fatalf("composerBoxMeta should omit orchestrator when off: %q", m.composerBoxMeta())
	}
	if strings.Contains(m.statusSummary(), "orchestrator") {
		t.Fatalf("statusSummary should omit orchestrator when off: %q", m.statusSummary())
	}

	m.composer.SetValue("/orchestrator")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil {
		t.Fatalf("expected agents.update cmd on /orchestrator toggle")
	}
	cmd()

	if !got.orchestrator || got.status != "Orchestrator Mode on" {
		t.Fatalf("/orchestrator on = orchestrator:%t status:%q", got.orchestrator, got.status)
	}
	meta := got.composerBoxMeta()
	if !strings.Contains(meta, "orchestrator") {
		t.Fatalf("composerBoxMeta missing orchestrator badge: %q", meta)
	}
	// Safety-critical permission mode must appear before orchestrator so narrow terminals never clip permission first.
	if strings.Index(meta, "manual") > strings.Index(meta, "orchestrator") {
		t.Fatalf("expected permission mode before orchestrator in composerBoxMeta: %q", meta)
	}

	if !strings.Contains(got.statusSummary(), "orchestrator") {
		t.Fatalf("statusSummary missing orchestrator: %q", got.statusSummary())
	}
	wire := strings.Join(writer.lines, "\n")
	if !strings.Contains(wire, `"method":"agents.update"`) || !strings.Contains(wire, `"orchestrator":true`) {
		t.Fatalf("expected agents.update orchestrator:true on wire, got: %s", wire)
	}

	writer.lines = nil
	got.composer.SetValue("/orchestrator off")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil {
		t.Fatalf("expected agents.update cmd on /orchestrator off")
	}
	cmd()

	if got.orchestrator || got.status != "Orchestrator Mode off" {
		t.Fatalf("/orchestrator off = orchestrator:%t status:%q", got.orchestrator, got.status)
	}
	if strings.Contains(got.composerBoxMeta(), "orchestrator") {
		t.Fatalf("composerBoxMeta should hide orchestrator when off: %q", got.composerBoxMeta())
	}
	wire = strings.Join(writer.lines, "\n")
	if !strings.Contains(wire, `"method":"agents.update"`) || !strings.Contains(wire, `"orchestrator":false`) {
		t.Fatalf("expected agents.update orchestrator:false on wire, got: %s", wire)
	}
}

func TestOrchestratorCommandRejectsInvalidArgument(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/orchestrator maybe")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.orchestrator || got.status != "Use /orchestrator on or /orchestrator off" {
		t.Fatalf("invalid /orchestrator = orchestrator:%t status:%q cmd:%v", got.orchestrator, got.status, cmd != nil)
	}
	if len(writer.lines) != 0 {
		t.Fatalf("invalid /orchestrator should not emit wire requests: %v", writer.lines)
	}
}

func TestBlankTerminalOrchestratorPassesFlagOnLazyCreateWithoutMutatingDefaults(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.enterBlankConversation("")

	m.composer.SetValue("/orchestrator")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil {
		t.Fatalf("blank /orchestrator should stay local until conversation exists")
	}
	if !got.orchestrator {
		t.Fatalf("expected blank terminal orchestrator=true")
	}
	if len(writer.lines) != 0 {
		t.Fatalf("blank /orchestrator must not touch defaults.update or agents.update: %v", writer.lines)
	}

	got.composer.SetValue("coordinate a refactor")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil {
		t.Fatalf("expected lazy agents.create batch on first send")
	}
	// Execute batch commands to record wire output.
	if batch, ok := cmd().(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub != nil {
				sub()
			}
		}
	}
	wire := strings.Join(writer.lines, "\n")
	if !strings.Contains(wire, `"method":"agents.create"`) || !strings.Contains(wire, `"orchestrator":true`) {
		t.Fatalf("expected lazy agents.create with orchestrator:true, got: %s", wire)
	}
}

func TestOrchestratorToggleWhileCreatingAgentFlushesBeforePendingSend(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = ""
	m.creatingAgent = true
	m.pendingSendText = "plan the migration"

	m.composer.SetValue("/orchestrator on")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || !got.orchestrator || got.pendingOrchestrator == nil || !*got.pendingOrchestrator {
		t.Fatalf("expected pendingOrchestrator=true while creatingAgent, got orch=%t pending=%v", got.orchestrator, got.pendingOrchestrator)
	}

	// Simulate agents.create response returning orchestrator:false.
	if got.backend.pending == nil {
		got.backend.pending = map[string]requestContext{}
	}
	got.backend.pending["req-create"] = requestContext{method: "agents.create", sequence: 1}
	createdResult, _ := json.Marshal(map[string]any{
		"agent": agentSummary{ID: "agent-new", Orchestrator: false, Provider: "codex", Model: "gpt-5.6-luna"},
	})
	updated, cmd = got.Update(protocolEnvelopeMsg{protocolMessage{
		Type:   "response",
		ID:     "req-create",
		Result: createdResult,
	}})
	got = updated.(model)
	if !got.orchestrator {
		t.Fatalf("agents.create response must not clobber pending orchestrator=true")
	}
	if got.pendingOrchestrator != nil {
		t.Fatalf("expected pendingOrchestrator flushed once agent ID arrived")
	}
	if got.pendingSendText != "plan the migration" {
		t.Fatalf("expected pendingSendText to wait for agents.update before sending, got %q", got.pendingSendText)
	}
	if batch, ok := cmd().(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub != nil {
				sub()
			}
		}
	}
	wire := strings.Join(writer.lines, "\n")
	if !strings.Contains(wire, `"method":"agents.update"`) || !strings.Contains(wire, `"orchestrator":true`) {
		t.Fatalf("expected agents.update orchestrator:true flushed after create, got: %s", wire)
	}
}

func TestPartialMetadataUpdateDoesNotClobberOrchestratorFlag(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.orchestrator = true

	// Partial metadata.updated with nil Orchestrator must preserve true.
	m.applyMetadata(conversationPayload{Provider: "codex", Model: "gpt-5.6-luna"})
	if !m.orchestrator {
		t.Fatalf("partial metadata.updated clobbered orchestrator=true")
	}

	// Explicit false updates it.
	off := false
	m.applyMetadata(conversationPayload{Provider: "codex", Model: "gpt-5.6-luna", Orchestrator: &off})
	if m.orchestrator {
		t.Fatalf("explicit Orchestrator=false did not update model")
	}
}

func TestAgentSwitchSyncsOrchestratorState(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "a-orch", Orchestrator: true},
		{ID: "a-plain", Orchestrator: false},
	}

	m.openPendingAgent("a-orch", "Loading…")
	if !m.orchestrator {
		t.Fatalf("switching to orchestrator agent should set m.orchestrator=true")
	}

	m.openPendingAgent("a-plain", "Loading…")
	if m.orchestrator {
		t.Fatalf("switching to plain agent should reset m.orchestrator=false")
	}
}

func TestCreateErrorClearsStuckPendingOrchestrator(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = ""
	m.creatingAgent = true
	m.backend.pending = map[string]requestContext{
		"req-fail": {method: "agents.create", sequence: 1},
	}

	// User enables orchestrator while agents.create is in flight.
	m.composer.SetValue("/orchestrator on")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.pendingOrchestrator == nil || !*got.pendingOrchestrator {
		t.Fatalf("expected pendingOrchestrator=true while creatingAgent")
	}

	// Create fails -> pendingOrchestrator must be cleared.
	updated, _ = got.Update(protocolEnvelopeMsg{protocolMessage{
		Type:  "error",
		ID:    "req-fail",
		Error: "agent limit reached",
	}})
	got = updated.(model)
	if got.pendingOrchestrator != nil {
		t.Fatalf("expected pendingOrchestrator cleared on create error")
	}

	// User then turns orchestrator off and retries; next create must stay off.
	got.composer.SetValue("/orchestrator off")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.orchestrator || got.pendingOrchestrator != nil {
		t.Fatalf("expected orchestrator=false and nil pending, got orch=%t pending=%v", got.orchestrator, got.pendingOrchestrator)
	}

	got.backend.pending["req-ok"] = requestContext{method: "agents.create", sequence: 2}
	createdResult, _ := json.Marshal(map[string]any{
		"agent": agentSummary{ID: "agent-ok", Orchestrator: false},
	})
	updated, _ = got.Update(protocolEnvelopeMsg{protocolMessage{
		Type:   "response",
		ID:     "req-ok",
		Result: createdResult,
	}})
	got = updated.(model)
	if got.orchestrator {
		t.Fatalf("subsequent create must not re-enable orchestrator after error + off")
	}
	wire := strings.Join(writer.lines, "\n")
	if strings.Contains(wire, `"method":"agents.update"`) {
		t.Fatalf("unexpected agents.update after pending was cleared: %s", wire)
	}
}

func TestPendingSendWaitsForOrchestratorUpdateReplyAcrossAgentsChanged(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = ""
	m.creatingAgent = true
	m.pendingSendText = "delegate everything"
	m.backend.pending = map[string]requestContext{
		"req-create": {method: "agents.create", sequence: 1},
	}

	m.composer.SetValue("/orchestrator on")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)

	createdResult, _ := json.Marshal(map[string]any{
		"agent": agentSummary{ID: "agent-new", Orchestrator: false},
	})
	updated, cmd := got.Update(protocolEnvelopeMsg{protocolMessage{
		Type:   "response",
		ID:     "req-create",
		Result: createdResult,
	}})
	got = updated.(model)
	if !got.orchestratorUpdateInFlight || got.pendingSendText != "delegate everything" {
		t.Fatalf("expected orchestratorUpdateInFlight=true and pendingSendText preserved")
	}
	if batch, ok := cmd().(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub != nil {
				sub()
			}
		}
	}

	// An intervening agents.changed broadcast must NOT flush pendingSendText early.
	updated, _ = got.Update(protocolEnvelopeMsg{protocolMessage{
		Type:  "event",
		Event: "agents.changed",
	}})
	got = updated.(model)
	if got.pendingSendText != "delegate everything" {
		t.Fatalf("agents.changed flushed pendingSendText before agents.update finished")
	}

	// Once agents.update replies, pendingSendText is dispatched.
	got.backend.pending["req-upd"] = requestContext{method: "agents.update", sequence: 2}
	updResult, _ := json.Marshal(map[string]any{
		"agent": agentSummary{ID: "agent-new", Orchestrator: true},
	})
	updated, cmd = got.Update(protocolEnvelopeMsg{protocolMessage{
		Type:   "response",
		ID:     "req-upd",
		Result: updResult,
	}})
	got = updated.(model)
	if got.orchestratorUpdateInFlight || got.pendingSendText != "" {
		t.Fatalf("expected pendingSendText flushed after agents.update reply, inflight=%t pending=%q", got.orchestratorUpdateInFlight, got.pendingSendText)
	}
	if batch, ok := cmd().(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub != nil {
				sub()
			}
		}
	}
	wire := strings.Join(writer.lines, "\n")
	if !strings.Contains(wire, `"method":"conversation.send"`) {
		t.Fatalf("expected conversation.send after agents.update reply, got: %s", wire)
	}
}

func TestBlankTerminalWorktreeCreateCarriesOrchestratorFlag(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.enterBlankConversation("")
	m.orchestrator = true
	m.worktreeConfirm = &worktreeConfirm{Branch: "feat/orch"}

	got, cmd := m.handleWorktreeKey(tea.KeyMsg{Type: tea.KeyEnter})
	if !got.orchestrator {
		t.Fatalf("expected blank-terminal orchestrator=true preserved on worktree create")
	}
	if batch, ok := cmd().(tea.BatchMsg); ok {
		for _, sub := range batch {
			if sub != nil {
				sub()
			}
		}
	}
	wire := strings.Join(writer.lines, "\n")
	if !strings.Contains(wire, `"method":"worktree.create"`) || !strings.Contains(wire, `"orchestrator":true`) {
		t.Fatalf("expected worktree.create to carry orchestrator:true, got: %s", wire)
	}
}
