package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// Reproduces the report: a boot target that is not in this project's roster
// must never adopt an arbitrary roster row (an archived subagent sorted first).
func TestBootWithUnknownTargetDoesNotAdoptRosterIndexZero(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-2"
	m.agents = []agentSummary{{ID: "eval-env-audit", Subagent: true, Archived: true}, {ID: "mine"}}
	m.selectActiveAgent()
	if m.activeAgentID != "" {
		t.Fatalf("stale boot target adopted %q; want a blank conversation", m.activeAgentID)
	}
}

// The pre-scoping global record has no root attribution, so it must not
// resurrect an agent in a project that has never recorded one.
func TestLegacyLastAgentDoesNotLeakIntoNewRoots(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	if err := os.WriteFile(filepath.Join(state, "last-agent"), []byte("agent-2\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := loadLastAgentForRoot("/work/fresh"); got != "" {
		t.Fatalf("fresh project opened %q from the legacy record", got)
	}
}

// A recorded agent that the daemon no longer has falls back to blank.
func TestDeletedRecordedAgentFallsBackToBlank(t *testing.T) {
	m := testModel()
	m.activeAgentID = "gone"
	m.agents = []agentSummary{{ID: "first"}, {ID: "second"}}
	payload, _ := json.Marshal(map[string]any{"error": "unknown agent"})
	m.applyResponse(protocolMessage{Type: "response", Result: payload}, requestContext{method: "conversation.get", agentID: "gone"})
	if m.activeAgentID != "" || m.createAfterAgentList {
		t.Fatalf("gone agent should open blank, got id=%q create=%v", m.activeAgentID, m.createAfterAgentList)
	}
}

// The recorded project agent opens even though other projects' agents and
// unscoped subagents share the roster.
func TestRecordedRootOpensItsOwnAgent(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	root := "/work/one"
	saveLastAgent(lastAgentPathFor(root), "mine")

	m := testModel()
	m.projectRoot = root
	m.lastAgentFile = lastAgentPathFor(root)
	m.activeAgentID = loadLastAgentForRoot(root)
	m.agents = []agentSummary{{ID: "eval-env-audit", Subagent: true}, {ID: "mine", ProjectRoot: root}}
	m.selectActiveAgent()
	if m.activeAgentID != "mine" || m.selectedAgent != 1 {
		t.Fatalf("recorded agent = %q at row %d, want mine at row 1", m.activeAgentID, m.selectedAgent)
	}
}

// The legacy record is claimed only by the project that owns the agent, and
// exactly once: an unscoped agent is ambiguous and must be ignored.
func TestLegacyRecordIsClaimedOnlyByItsOwnProject(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	root := "/work/one"
	if err := os.WriteFile(filepath.Join(state, "last-agent"), []byte("legacy\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	ambiguous := testModel()
	ambiguous.projectRoot = root
	ambiguous.lastAgentFile = lastAgentPathFor(root)
	ambiguous.legacyAgentID = legacyLastAgentCandidate(root)
	ambiguous.agents = []agentSummary{{ID: "legacy"}}
	ambiguous.adoptLegacyLastAgent()
	if ambiguous.activeAgentID != "" {
		t.Fatalf("an unscoped legacy agent must stay ambiguous, opened %q", ambiguous.activeAgentID)
	}

	owner := testModel()
	owner.projectRoot = root
	owner.lastAgentFile = lastAgentPathFor(root)
	owner.legacyAgentID = legacyLastAgentCandidate(root)
	owner.agents = []agentSummary{{ID: "legacy", ProjectRoot: root}}
	owner.adoptLegacyLastAgent()
	if owner.activeAgentID != "legacy" {
		t.Fatalf("the owning project should claim the legacy agent, got %q", owner.activeAgentID)
	}
	if got := loadLastAgentForRoot(root); got != "legacy" {
		t.Fatalf("claim should be recorded per project, got %q", got)
	}
	if _, err := os.Stat(filepath.Join(state, "last-agent")); !os.IsNotExist(err) {
		t.Fatal("a claimed legacy record must be superseded so no second project inherits it")
	}
}

// Boot in a project with no record: the roster is full of other projects'
// conversations and none of them may be adopted, nor may one be created.
func TestFreshRootWithNoRecordOpensBlank(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	root := "/work/fresh"

	m := testModel()
	m.projectRoot = root
	m.lastAgentFile = lastAgentPathFor(root)
	m.activeAgentID = loadLastAgentForRoot(root)
	m.legacyAgentID = legacyLastAgentCandidate(root)
	m.backend.pending = map[string]requestContext{"1": {method: "agents.list", sequence: 1}}
	payload, _ := json.Marshal(map[string]any{"agents": []agentSummary{{ID: "eval-env-audit", Subagent: true}, {ID: "other", ProjectRoot: "/work/other"}}})

	updated, _ := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", ID: "1", Result: payload}})
	got := updated.(model)
	if got.activeAgentID != "" || got.loadAfterAgentList || got.createAfterAgentList {
		t.Fatalf("fresh project should stay blank: active=%q load=%t create=%t", got.activeAgentID, got.loadAfterAgentList, got.createAfterAgentList)
	}
	if !got.composer.Focused() {
		t.Fatal("blank state must be typable")
	}
}

// A record whose agent the daemon no longer lists falls back to blank and
// stops chasing the dead id on every later boot.
func TestDeletedRecordedAgentIsForgottenNotReplacedByRosterIndexZero(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	root := "/work/one"
	saveLastAgent(lastAgentPathFor(root), "gone")

	m := testModel()
	m.projectRoot = root
	m.lastAgentFile = lastAgentPathFor(root)
	m.activeAgentID = loadLastAgentForRoot(root)
	m.agents = []agentSummary{{ID: "eval-env-audit", Subagent: true}, {ID: "other"}}
	m.selectActiveAgent()
	if m.activeAgentID != "" {
		t.Fatalf("deleted record adopted %q", m.activeAgentID)
	}
	if got := loadLastAgentForRoot(root); got != "" {
		t.Fatalf("dead record should be forgotten, still %q", got)
	}
}
