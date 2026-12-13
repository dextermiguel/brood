package main

import (
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

func withANSI256(t *testing.T) {
	t.Helper()
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	t.Cleanup(func() { lipgloss.SetColorProfile(restore) })
}

func rowByID(t *testing.T, m model, id string) agentRowData {
	t.Helper()
	label := m.agentNameOrID(id)
	for _, row := range agentListRows(m.agentListData(time.Now())) {
		if strings.HasSuffix(row.label, label) {
			return row
		}
	}
	t.Fatalf("no row for %q", id)
	return agentRowData{}
}

func delegatedRoster(parentStatus, childStatus string) []agentSummary {
	return []agentSummary{
		{ID: "lead", Name: "Lead", Status: parentStatus},
		{ID: "worker", Name: "Worker", Status: childStatus, Subagent: true, ParentID: "lead"},
	}
}

func TestIdleParentWithWorkingSubagentShowsAmberSpinnerWhetherWorkersShownOrHidden(t *testing.T) {
	withANSI256(t)
	for _, childStatus := range []string{"running", "compacting"} {
		for _, show := range []bool{true, false} {
			m := testModel()
			m.width, m.height = 120, 24
			m.resize()
			m.showSubagents = show
			m.agents = delegatedRoster("idle", childStatus)
			row := rowByID(t, m, "lead")
			if !row.subagentWorking {
				t.Fatalf("child %s, showSubagents=%t: parent row not marked delegated", childStatus, show)
			}
			rendered := renderAgentRow(row, 80)
			amber := agentDelegatedStyle.Render(row.spinner)
			if !strings.Contains(rendered, amber) || strings.Contains(rendered, agentWorkingStyle.Render(row.spinner)) {
				t.Fatalf("child %s, showSubagents=%t: want amber spinner, got %q", childStatus, show, rendered)
			}
		}
	}
}

func TestRunningParentKeepsRedSpinnerEvenWithWorkingSubagent(t *testing.T) {
	withANSI256(t)
	m := testModel()
	m.width, m.height = 120, 24
	m.resize()
	m.agents = delegatedRoster("running", "running")
	row := rowByID(t, m, "lead")
	rendered := renderAgentRow(row, 80)
	if !strings.Contains(rendered, agentWorkingStyle.Render(row.spinner)) || strings.Contains(rendered, agentDelegatedStyle.Render(row.spinner)) {
		t.Fatalf("running parent should show its own red spinner, got %q", rendered)
	}
}

func TestIdleParentWithIdleSubagentShowsNoSpinner(t *testing.T) {
	m := testModel()
	m.agents = delegatedRoster("idle", "idle")
	if got := m.activeSubagentAncestors(); len(got) != 0 {
		t.Fatalf("no worker is running, got delegated ancestors %v", got)
	}
}

func TestActiveSubagentAncestorsPropagatesTransitivelyAndSurvivesCycles(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "root", Status: "idle"},
		{ID: "mid", Status: "idle", Subagent: true, ParentID: "root"},
		{ID: "leaf", Status: "running", Subagent: true, ParentID: "mid"},
		{ID: "other", Status: "idle"},
	}
	got := m.activeSubagentAncestors()
	if !got["root"] || !got["mid"] || got["leaf"] || got["other"] {
		t.Fatalf("ancestors = %v, want root and mid only", got)
	}

	// A ParentID cycle (a → b → a) and a self-link must terminate.
	m.agents = []agentSummary{
		{ID: "a", Status: "running", Subagent: true, ParentID: "b"},
		{ID: "b", Status: "idle", Subagent: true, ParentID: "a"},
		{ID: "self", Status: "running", Subagent: true, ParentID: "self"},
	}
	got = m.activeSubagentAncestors()
	if !got["b"] || got["a"] || got["self"] {
		t.Fatalf("cyclic ancestors = %v, want only b: a running agent is not its own ancestor", got)
	}
}

func TestTopBarStatusIconDistinguishesDelegatedFromOwnWork(t *testing.T) {
	withANSI256(t)
	m := testModel()
	m.width = 80
	m.spinnerFrame = 1
	m.activeAgentID, m.displayedAgentID = "lead", "lead"
	m.showSubagents = false

	m.agents = delegatedRoster("idle", "running")
	d := m.topBarData()
	if !d.subagentWorking {
		t.Fatalf("idle parent with running worker should mark topbar delegated: %+v", d)
	}
	if got, want := d.statusIcon(), agentDelegatedStyle.Render(d.spinner); got != want {
		t.Fatalf("delegated icon = %q, want amber %q", got, want)
	}

	m.agents = delegatedRoster("running", "running")
	d = m.topBarData()
	if got, want := d.statusIcon(), agentWorkingStyle.Render(d.spinner); got != want {
		t.Fatalf("running parent icon = %q, want red %q", got, want)
	}

	m.agents = delegatedRoster("idle", "idle")
	d = m.topBarData()
	if d.subagentWorking || d.statusIcon() != hintStyle.Render("○") {
		t.Fatalf("settled parent should show idle glyph, got %q", d.statusIcon())
	}
}

func TestSpinnerKeepsRunningForHiddenWorkingSubagent(t *testing.T) {
	for _, status := range []string{"running", "compacting"} {
		m := testModel()
		m.showSubagents = false
		m.agents = delegatedRoster("idle", status)
		if !m.spinnerRunning() {
			t.Fatalf("hidden %s subagent should keep the spinner ticking", status)
		}
	}
	m := testModel()
	m.agents = delegatedRoster("idle", "idle")
	if m.spinnerRunning() {
		t.Fatal("settled roster should not animate")
	}
}

func delegatedTopBarModel(parentStatus, childStatus string) model {
	m := testModel()
	m.width = 80
	m.spinnerFrame = 3
	m.activeAgentID, m.displayedAgentID = "lead", "lead"
	m.agents = delegatedRoster(parentStatus, childStatus)
	return m
}

func TestRenderTopBarPaintsAmberSpinnerOnlyForIdleDelegatingParent(t *testing.T) {
	withANSI256(t)
	spinner := spinnerFrames[3]
	amber := agentDelegatedStyle.Render(spinner)

	idle := delegatedTopBarModel("idle", "running")
	bar := renderTopBar(idle.topBarData())
	if !strings.Contains(bar, amber+" ") || !strings.Contains(xansi.Strip(bar), spinner+" Lead") {
		t.Fatalf("idle parent with running worker should show amber spinner beside its name: %q", bar)
	}

	for _, parent := range []string{"compacting", "running", "blocked", "error", "failed"} {
		busy := delegatedTopBarModel(parent, "running")
		d := busy.topBarData()
		if bar := renderTopBar(d); strings.Contains(bar, amber) {
			t.Fatalf("%s parent must not show the delegated spinner: %q", parent, bar)
		}
		if strings.Contains(d.statusIcon(), amber) {
			t.Fatalf("%s parent status icon must not be amber: %q", parent, d.statusIcon())
		}
	}
	if got, want := delegatedTopBarModel("compacting", "idle").topBarData().statusIcon(), agentWorkingStyle.Render(spinner); got != want {
		t.Fatalf("compacting parent icon = %q, want red %q", got, want)
	}

	settled := delegatedTopBarModel("idle", "idle")
	if bar := xansi.Strip(renderTopBar(settled.topBarData())); strings.Contains(bar, spinner) {
		t.Fatalf("parent with no active subagents should show no spinner: %q", bar)
	}
}

func applyEnvelope(t *testing.T, m model, msg protocolMessage) (model, tea.Cmd) {
	t.Helper()
	next, cmd := m.Update(protocolEnvelopeMsg{msg})
	return next.(model), cmd
}

func TestBackgroundSubagentEventsDriveDelegatedSpinner(t *testing.T) {
	cases := []struct {
		start, finish string
		conversation  bool
	}{
		{"run.started", "assistant.completed", false},
		{"conversation.compacting", "conversation.replaced", true},
		{"conversation.compacting", "conversation.compact_skipped", false},
	}
	for _, tc := range cases {
		m := delegatedTopBarModel("idle", "idle")
		m.showSubagents = false
		m, cmd := applyEnvelope(t, m, protocolMessage{Type: "event", Event: tc.start, AgentID: "worker"})
		if !m.spinnerTicking || cmd == nil {
			t.Fatalf("%s on a hidden worker should arm the spinner ticker", tc.start)
		}
		if !m.activeSubagentAncestors()["lead"] || !m.topBarData().showsDelegatedSpinner() {
			t.Fatalf("%s on worker should light up idle parent", tc.start)
		}
		finish := protocolMessage{Type: "event", Event: tc.finish, AgentID: "worker"}
		if tc.conversation {
			finish.Conversation = &conversationPayload{AgentID: "worker"}
		}
		m, _ = applyEnvelope(t, m, finish)
		if m.activeSubagentAncestors()["lead"] || m.spinnerRunning() {
			t.Fatalf("%s should settle the worker, agents=%+v", tc.finish, m.agents)
		}
	}
}

func TestCompactionEndDoesNotClobberAStartedRun(t *testing.T) {
	m := delegatedTopBarModel("idle", "idle")
	m, _ = applyEnvelope(t, m, protocolMessage{Type: "event", Event: "conversation.compacting", AgentID: "worker"})
	m, _ = applyEnvelope(t, m, protocolMessage{Type: "event", Event: "run.started", AgentID: "worker"})
	m, _ = applyEnvelope(t, m, protocolMessage{Type: "event", Event: "conversation.compact_skipped", AgentID: "worker"})
	if m.agents[1].Status != "running" {
		t.Fatalf("compact_skipped must not reset a running worker, got %q", m.agents[1].Status)
	}
}

func TestActiveAgentCompactionUpdatesRosterStatus(t *testing.T) {
	m := delegatedTopBarModel("idle", "idle")
	m, _ = applyEnvelope(t, m, protocolMessage{Type: "event", Event: "conversation.compacting", AgentID: "lead"})
	if m.agents[0].Status != "compacting" || m.runningAgentCount() != 1 {
		t.Fatalf("open agent compaction should show in roster and fleet count, agents=%+v", m.agents)
	}
	m, _ = applyEnvelope(t, m, protocolMessage{Type: "event", Event: "conversation.compact_skipped", AgentID: "lead"})
	if m.agents[0].Status != "idle" {
		t.Fatalf("compact_skipped should settle the open agent, got %q", m.agents[0].Status)
	}
}

func TestBackendExitClearsCompactingStatus(t *testing.T) {
	m := delegatedTopBarModel("idle", "compacting")
	m.applyProtocol(protocolMessage{Type: "error", Event: "backend.exited", Error: "Elixir backend stopped"})
	if m.agents[1].Status != "inactive" || m.spinnerRunning() || m.activeSubagentAncestors()["lead"] {
		t.Fatalf("disconnect should freeze no spinner, agents=%+v", m.agents)
	}
}

func TestDelegatedSpinnerNeverMasksStrongerRowSignals(t *testing.T) {
	withANSI256(t)
	render := func(row agentRowData) string { return renderAgentRow(row, 80) }
	amber := agentDelegatedStyle.Render("⠋")
	for _, status := range []string{"blocked", "error", "failed"} {
		got := render(agentRowData{status: status, spinner: "⠋", label: "Lead", subagentWorking: true})
		if !strings.Contains(got, toolFailureStyle.Render("!")) || strings.Contains(got, amber) {
			t.Fatalf("%s parent should keep its ! marker: %q", status, got)
		}
	}
	unread := render(agentRowData{status: "idle", spinner: "⠋", label: "Lead", unread: 1, subagentWorking: true})
	if !strings.Contains(unread, agentUnreadStyle.Render("●")) || strings.Contains(unread, amber) {
		t.Fatalf("unread parent should keep its ● marker: %q", unread)
	}
	compacting := render(agentRowData{status: "compacting", spinner: "⠋", label: "Lead", subagentWorking: true})
	if !strings.Contains(compacting, agentWorkingStyle.Render("⠋")) || strings.Contains(compacting, amber) {
		t.Fatalf("compacting parent should keep its red spinner: %q", compacting)
	}
}

func TestArchivedAndNonSubagentLineageDoNotLightParents(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "lead", Status: "idle"},
		{ID: "old", Status: "running", Subagent: true, ParentID: "lead", Archived: true},
		{ID: "root", Status: "idle"},
		// A fork carries ParentID but is not a subagent: its link must not
		// carry a grandchild's activity up to root.
		{ID: "fork", Status: "idle", ParentID: "root"},
		{ID: "worker", Status: "running", Subagent: true, ParentID: "fork"},
	}
	got := m.activeSubagentAncestors()
	if got["lead"] || got["root"] || !got["fork"] {
		t.Fatalf("ancestors = %v, want only fork", got)
	}
}

func TestNarrowTopBarRespectsWidthAndOnlyIdleParentsShowAmber(t *testing.T) {
	withANSI256(t)
	amber := agentDelegatedStyle.Render(spinnerFrames[3])
	for _, parent := range []string{"running", "compacting", "blocked", "idle"} {
		m := delegatedTopBarModel(parent, "running")
		m.workingDir = "~/dev/some/long/project/path"
		m.agents[0].Name = "a-rather-long-parent-agent-name"
		d := m.topBarData()
		d.width = 24
		bar := renderTopBar(d)
		if got := lipgloss.Width(bar); got != 24 {
			t.Fatalf("%s parent: narrow bar width = %d, want 24: %q", parent, got, bar)
		}
		if strings.Contains(bar, amber) {
			t.Fatalf("%s parent: narrow bar should not carry the amber spinner: %q", parent, bar)
		}
		if strings.Contains(xansi.Strip(bar), spinnerFrames[3]) {
			t.Fatalf("%s parent: narrow bar leaked a spinner glyph: %q", parent, bar)
		}
	}
	// With room, the idle parent still shows it.
	if !strings.Contains(renderTopBar(delegatedTopBarModel("idle", "running").topBarData()), amber) {
		t.Fatal("roomy idle parent lost its amber spinner")
	}
}

func TestDelegatedSpinnerRequiresSettledStatus(t *testing.T) {
	d := topBarData{subagentWorking: true, spinner: "⠋"}
	if d.showsDelegatedSpinner() {
		t.Fatal("unknown/empty status must not enable the amber spinner")
	}
	for _, status := range []string{"idle", "inactive"} {
		d.agentStatus = status
		if !d.showsDelegatedSpinner() {
			t.Fatalf("%s parent with busy worker should show amber", status)
		}
	}
}

func TestOpeningCompactingSnapshotOverridesStaleIdleRoster(t *testing.T) {
	m := delegatedTopBarModel("idle", "running")
	m.setConversation(conversationPayload{AgentID: "lead", Status: "compacting"})
	if m.agents[0].Status != "compacting" {
		t.Fatalf("roster status = %q, want compacting synced from snapshot", m.agents[0].Status)
	}
	d := m.topBarData()
	if d.agentStatus != "compacting" || d.showsDelegatedSpinner() {
		t.Fatalf("compacting parent must not show delegated spinner: %+v", d)
	}

	m.setConversation(conversationPayload{AgentID: "lead", Status: "running"})
	if m.agents[0].Status != "running" {
		t.Fatalf("running snapshot after compacting must sync roster to running, got %q", m.agents[0].Status)
	}
	if d := m.topBarData(); d.agentStatus != "working" || d.showsDelegatedSpinner() {
		t.Fatalf("running parent must not show delegated amber spinner: %+v", d)
	}

	m.setConversation(conversationPayload{AgentID: "lead", Status: "idle"})
	if m.agents[0].Status != "idle" || !m.topBarData().showsDelegatedSpinner() {
		t.Fatalf("idle snapshot should settle the parent back to delegated amber, agents=%+v", m.agents)
	}
}

func TestStaleIdleRosterYieldsToLocalCompaction(t *testing.T) {
	m := delegatedTopBarModel("idle", "running")
	m.startCompacting("lead")
	if got := m.activeAgentStatusLabel(); got != "compacting" {
		t.Fatalf("status label = %q, want compacting", got)
	}
	if !m.activeAgentIsRunning() {
		t.Fatal("locally compacting open agent should count as running")
	}
}

func TestCompactingAgentsCountAsWorkingInBadgeAndPill(t *testing.T) {
	m := delegatedTopBarModel("idle", "compacting")
	if got, want := m.agentRuntimeSummary(), formatAgentRuntime(1, 1); got != want {
		t.Fatalf("badge = %q, want %q", got, want)
	}
	if got := m.runningAgentCount(); got != 1 {
		t.Fatalf("runningAgentCount = %d, want 1", got)
	}
	m.agents[0].Status = "compacting"
	if !m.activeAgentIsRunning() {
		t.Fatal("compacting open agent should drive the working pill")
	}
}
