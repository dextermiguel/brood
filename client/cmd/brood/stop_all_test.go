package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestAgentListStopAllRequestsASwarmWideStop(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{
		{ID: "busy", Status: "running"},
		{ID: "quiet", Status: "idle"},
	}
	m.showAgentList = true

	next, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("s")})
	if !ok || cmd == nil {
		t.Fatalf("s should issue a stop-all request: ok=%t cmd=%v", ok, cmd != nil)
	}
	if next.status == "" || strings.Contains(next.status, "Nothing") {
		t.Fatalf("pending stop status = %q", next.status)
	}
	runCmd(cmd)
	if writer.requested("agents.stop_all") == "" {
		t.Fatalf("expected agents.stop_all, requests: %#v", writer.lines)
	}
	// A swarm-wide stop must not degrade into a single-agent cancel.
	if writer.requested("conversation.cancel") != "" {
		t.Fatalf("stop-all must not cancel one agent: %#v", writer.lines)
	}
}

func TestAgentListStopAllStopsBackgroundJobsWithoutARunningAgent(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{{ID: "worker", Status: "idle", BackgroundJobCount: 2}}
	m.showAgentList = true

	_, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("s")})
	if !ok || cmd == nil {
		t.Fatal("background jobs alone should still be stoppable")
	}
	runCmd(cmd)
	if writer.requested("agents.stop_all") == "" {
		t.Fatalf("expected agents.stop_all, requests: %#v", writer.lines)
	}
}

func TestAgentListStopAllIsANoOpWhenNothingIsRunning(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{{ID: "quiet", Status: "idle"}, {ID: "asleep", Status: "inactive"}}
	m.showAgentList = true

	next, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("s")})
	if !ok {
		t.Fatal("s should always be handled by the agent list")
	}
	runCmd(cmd)
	if writer.requested("agents.stop_all") != "" {
		t.Fatalf("idle roster must not issue a stop: %#v", writer.lines)
	}
	if next.status == "" {
		t.Fatal("a no-op stop should still explain itself")
	}
}

func TestAgentListStopAllIgnoresJobCountsWhileBackendIsDown(t *testing.T) {
	m, writer := recordingModel()
	m.backendStopped = true
	m.agents = []agentSummary{{ID: "stale", Status: "idle", BackgroundJobCount: 3}}
	m.showAgentList = true

	_, cmd, _ := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("s")})
	runCmd(cmd)
	if writer.requested("agents.stop_all") != "" {
		t.Fatalf("stale job counts must not drive a request: %#v", writer.lines)
	}
}

func TestStopAllResponseReportsWhatStoppedAndRefreshesTheRoster(t *testing.T) {
	m, _ := recordingModel()
	m.agents = []agentSummary{{ID: "busy", Status: "running", BackgroundJobCount: 1}}
	m.status = "Stopping all runs…"

	result := json.RawMessage(`{"stopped_runs":1,"stopped_jobs":2,"agents":[{"id":"busy","status":"idle","background_job_count":0}]}`)
	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "agents.stop_all", sequence: 9})

	if !strings.Contains(m.status, "1") || !strings.Contains(m.status, "2") {
		t.Fatalf("status should report both counts, got %q", m.status)
	}
	if len(m.agents) != 1 || m.agents[0].Status != "idle" || m.agents[0].BackgroundJobCount != 0 {
		t.Fatalf("roster was not refreshed from the stop response: %#v", m.agents)
	}
}

func TestStopAllResponseDistinguishesAnEmptyStop(t *testing.T) {
	m, _ := recordingModel()
	m.status = "Stopping all runs…"

	m.applyResponse(protocolMessage{Result: json.RawMessage(`{"stopped_runs":0,"stopped_jobs":0}`)},
		requestContext{method: "agents.stop_all"})

	if m.status == "Stopping all runs…" || strings.Contains(m.status, "1") {
		t.Fatalf("an empty stop should say so, got %q", m.status)
	}
}

// The legend has to name a key that really stops the swarm, so the test
// presses whatever key the hint advertises instead of pinning its wording.
func TestAgentListHintAdvertisesAWorkingStopKeyAtEveryWidth(t *testing.T) {
	for _, width := range []int{80, 120} {
		m, writer := recordingModel()
		m.width, m.height = width, 30
		m.resize()
		m.agents = []agentSummary{{ID: "busy", Status: "running"}}
		m.showAgentList = true

		hint := m.agentListData(time.Now()).footerHint
		if xansi.StringWidth(hint) > width {
			t.Fatalf("width %d: legend %q overflows and would lose its last entries", width, hint)
		}
		key := ""
		for _, segment := range strings.Split(hint, "·") {
			fields := strings.Fields(segment)
			if len(fields) >= 2 && strings.Contains(strings.ToLower(segment), "stop") {
				key = fields[0]
			}
		}
		if key == "" {
			t.Fatalf("width %d: legend %q does not advertise a stop keybind", width, hint)
		}

		_, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(key)})
		if !ok || cmd == nil {
			t.Fatalf("width %d: advertised stop key %q did nothing", width, key)
		}
		runCmd(cmd)
		if writer.requested("agents.stop_all") == "" {
			t.Fatalf("width %d: advertised stop key %q did not stop the swarm: %#v", width, key, writer.lines)
		}
	}
}
