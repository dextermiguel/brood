package main

import (
	"bytes"
	"encoding/base64"
	"testing"
)

func TestNewHerdrReporterFromEnvNilWithoutTTY(t *testing.T) {
	// In go test, stderr is a pipe rather than a terminal, so the TTY check
	// must keep the reporter nil without needing HERDR_ENV.
	if r := newHerdrReporterFromEnv(); r != nil {
		r.Close()
		t.Fatal("expected nil reporter when stderr is not a terminal")
	}
}

func TestHerdrStateSwarmAwarePriority(t *testing.T) {
	m := testModel()
	m.activeAgentID = "lead"
	m.agents = []agentSummary{
		{ID: "lead", Status: "idle"},
		{ID: "child", Status: "idle", Subagent: true, ParentID: "lead"},
		{ID: "grandchild", Status: "running", Subagent: true, ParentID: "child"},
		{ID: "unrelated", Status: "running"},
	}

	// Descendant subagent running makes active branch working.
	if got := m.herdrState(); got.state != "working" {
		t.Fatalf("descendant running state = %+v, want working", got)
	}

	// Unrelated running agent does not make idle active branch working.
	m.agents[2].Status = "idle"
	if got := m.herdrState(); got.state != "idle" || got.message != "" {
		t.Fatalf("idle branch state = %+v, want idle", got)
	}

	// Error status on active agent.
	m.agents[0].Status = "error"
	if got := m.herdrState(); got.state != "error" {
		t.Fatalf("error status state = %+v, want error", got)
	}

	// Blocked agent status.
	m.agents[0].Status = "blocked"
	if got := m.herdrState(); got.state != "blocked" || got.kind != "question" {
		t.Fatalf("blocked agent state = %+v, want blocked/question", got)
	}
	m.agents[0].Status = "idle"

	// Pending user prompts override working.
	m.agents[1].Status = "running"
	m.pendingSecret = &secretPayload{Name: "API_KEY"}
	if got := m.herdrState(); got.state != "blocked" || got.kind != "auth" || got.message != "Waiting for secret" {
		t.Fatalf("secret prompt state = %+v, want blocked/auth", got)
	}
	m.pendingSecret = nil

	m.pendingQuestion = &questionPayload{}
	if got := m.herdrState(); got.state != "blocked" || got.kind != "question" || got.message != "Waiting for input" {
		t.Fatalf("question prompt state = %+v, want blocked/question", got)
	}
	m.pendingQuestion = nil

	m.pendingManualApprovals = []manualApprovalPayload{{CallID: "c-1"}}
	if got := m.herdrState(); got.state != "blocked" || got.kind != "permission" || got.message != "Waiting for approval" {
		t.Fatalf("approval prompt state = %+v, want blocked/permission", got)
	}
}

func TestOSC7501FormattingDeduplicationAndClear(t *testing.T) {
	var buf bytes.Buffer
	r := newHerdrReporter(&buf)
	if r == nil {
		t.Fatal("expected reporter when writer is provided")
	}

	r.Report(herdrReportState{state: "idle"})
	// Duplicate state must not re-emit.
	r.Report(herdrReportState{state: "idle"})
	r.Report(herdrReportState{state: "working"})
	r.Report(herdrReportState{state: "blocked", kind: "permission", message: "Waiting for approval"})
	r.Report(herdrReportState{state: "blocked", kind: "question", message: "Waiting for input"})
	r.Report(herdrReportState{state: "blocked", kind: "auth", message: "Waiting for secret"})
	r.Report(herdrReportState{state: "error"})
	r.Close()
	// Repeated Close/Report after Close must be no-ops.
	r.Report(herdrReportState{state: "idle"})
	r.Close()

	want := "" +
		"\x1b]7501;state=idle:app=brood\x1b\\" +
		"\x1b]7501;state=working:app=brood\x1b\\" +
		"\x1b]7501;state=blocked:app=brood:kind=permission:msg=" + base64.StdEncoding.EncodeToString([]byte("Waiting for approval")) + "\x1b\\" +
		"\x1b]7501;state=blocked:app=brood:kind=question:msg=" + base64.StdEncoding.EncodeToString([]byte("Waiting for input")) + "\x1b\\" +
		"\x1b]7501;state=blocked:app=brood:kind=auth:msg=" + base64.StdEncoding.EncodeToString([]byte("Waiting for secret")) + "\x1b\\" +
		"\x1b]7501;state=error:app=brood\x1b\\" +
		"\x1b]7501;state=clear:app=brood\x1b\\"

	if got := buf.String(); got != want {
		t.Fatalf("OSC 7501 output mismatch:\ngot:  %q\nwant: %q", got, want)
	}
}

func TestHerdrStateDoesNotPingOnRetrievingOrDisconnect(t *testing.T) {
	m := testModel()
	m.activeAgentID = "trailer"
	m.agents = []agentSummary{{ID: "trailer", Status: "idle"}}

	// Loading a conversation snapshot / reconnecting is not agent work and must
	// not flip Herdr working -> idle.
	m.retrieving = true
	if got := m.herdrState(); got.state != "idle" {
		t.Fatalf("retrieving state = %+v, want idle", got)
	}

	// Losing the backend connection reports error rather than an idle turn ping.
	m.backendStopped = true
	if got := m.herdrState(); got.state != "error" {
		t.Fatalf("backendStopped state = %+v, want error", got)
	}
}
