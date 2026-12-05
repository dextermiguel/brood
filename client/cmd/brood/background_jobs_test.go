package main

import (
	"encoding/json"
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"
)

func TestAgentsListDecodesBackgroundJobCount(t *testing.T) {
	backend := &backend{pending: map[string]requestContext{
		"list": {method: "agents.list", sequence: 1},
	}}
	m := testModel()
	m.backend = backend
	payload := json.RawMessage(`{"agents":[{"id":"worker","status":"idle","background_job_count":3}]}`)

	m.applyProtocol(protocolMessage{Type: "response", ID: "list", Result: payload})

	if len(m.agents) != 1 || m.agents[0].BackgroundJobCount != 3 {
		t.Fatalf("agents.list background jobs = %#v, want worker count 3", m.agents)
	}
}

func TestAgentUpdatedReplacesBackgroundJobCount(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "worker", Status: "idle", BackgroundJobCount: 1}}

	m.applyProtocol(protocolMessage{
		Type:  "event",
		Event: "agent.updated",
		Agent: &agentSummary{ID: "worker", Status: "idle", BackgroundJobCount: 4},
	})

	if got := m.agents[0].BackgroundJobCount; got != 4 {
		t.Fatalf("agent.updated background jobs = %d, want 4", got)
	}
}

func TestBackgroundJobCountsRenderInSummaryNavbarAndAgentRow(t *testing.T) {
	m := testModel()
	m.width, m.height = 120, 24
	m.agents = []agentSummary{
		{ID: "worker", Name: "worker", Status: "idle", QueueCount: 2, BackgroundJobCount: 3},
		{ID: "helper", Name: "helper", Status: "idle", BackgroundJobCount: 2},
	}
	m.resize()

	if summary := m.agentRuntimeSummary(); !strings.Contains(summary, "2 queued · 5 jobs") {
		t.Fatalf("runtime summary = %q, want aggregate queue and job counts", summary)
	}
	if view := xansi.Strip(m.agentListView()); !strings.Contains(view, "worker · 2 queued · 3 jobs") {
		t.Fatalf("agent row missing job count beside queue pressure: %q", view)
	}
	if view := xansi.Strip(m.View()); !strings.Contains(view, "Agents ← · 5 jobs") {
		t.Fatalf("navbar missing static aggregate job count: %q", view)
	}
}

func TestBackendStopClearsAndSuppressesBackgroundJobCounts(t *testing.T) {
	m := testModel()
	m.width, m.height = 120, 24
	m.agents = []agentSummary{{ID: "worker", Name: "worker", Status: "idle", BackgroundJobCount: 3}}
	m.resize()

	m.applyProtocol(protocolMessage{Type: "error", Error: "Elixir backend stopped"})

	if !m.backendStopped || m.agents[0].BackgroundJobCount != 0 {
		t.Fatalf("backend stop left cached jobs: stopped=%t agents=%#v", m.backendStopped, m.agents)
	}
	if summary := m.agentRuntimeSummary(); strings.Contains(summary, "jobs") {
		t.Fatalf("stopped runtime summary advertises stale jobs: %q", summary)
	}
	if view := xansi.Strip(m.agentListView()); strings.Contains(view, "jobs") {
		t.Fatalf("stopped agent row advertises stale jobs: %q", view)
	}
	if view := xansi.Strip(m.View()); strings.Contains(view, "jobs") {
		t.Fatalf("stopped navbar advertises stale jobs: %q", view)
	}
}
