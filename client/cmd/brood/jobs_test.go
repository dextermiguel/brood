package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func recordedRequestID(line string) string {
	var req struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal([]byte(line), &req)
	return req.ID
}

func TestJobsDrawerOpensWithCommandAndCtrlBAndRequestsLists(t *testing.T) {
	m, writer := recordingModel()
	m.composer.SetValue("/jobs")

	got, cmd, handled := m.runSlashCommand("/jobs")
	if !handled || got.dockMode != dockDrawerOpen || cmd == nil {
		t.Fatalf("/jobs = handled:%t dockMode:%v cmd:%v", handled, got.dockMode, cmd != nil)
	}
	runCmd(cmd)
	if writer.requested("processes.list") == "" || writer.requested("schedules.list") == "" {
		t.Fatalf("/jobs should request processes.list and schedules.list, got %#v", writer.lines)
	}

	m2, writer2 := recordingModel()
	updated2, cmd2 := m2.Update(tea.KeyMsg{Type: tea.KeyCtrlB})
	got2 := updated2.(model)
	if got2.dockMode != dockDrawerOpen || cmd2 == nil {
		t.Fatalf("ctrl+b should open jobs drawer: dockMode=%v cmd=%v", got2.dockMode, cmd2 != nil)
	}
	runCmd(cmd2)
	if writer2.requested("processes.list") == "" || writer2.requested("schedules.list") == "" {
		t.Fatalf("ctrl+b should request processes.list and schedules.list, got %#v", writer2.lines)
	}
}

func TestJobsDrawerRendersInlineNavigatesCancelsAndJumpsToAgent(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 100, 24
	m.loading = false
	m.resize()
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "alpha", Status: "idle"},
		{ID: "agent-2", Name: "beta", Status: "running"},
	}
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.messages = []message{{role: "Assistant", body: "transcript stays visible"}}
	m.refreshConversation()

	m, openCmd := m.openJobsOverlay()
	runCmd(openCmd)

	procLine := writer.requested("processes.list")
	schedLine := writer.requested("schedules.list")
	if procLine == "" || schedLine == "" {
		t.Fatalf("missing initial list requests: %#v", writer.lines)
	}

	m.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     recordedRequestID(procLine),
		Result: json.RawMessage(`{"jobs":[{"id":"job-1","agent_id":"agent-2","label":"mix test","status":"running","started_at":"2026-01-01T00:00:00Z"}]}`),
	})
	m.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     recordedRequestID(schedLine),
		Result: json.RawMessage(`{"schedules":[{"id":"sched-1","name":"ci-watch","agent_id":"agent-1","kind":"watch","interval_ms":60000,"command":"gh run view","runs":2}]}`),
	})

	view := xansi.Strip(m.View())
	for _, want := range []string{"transcript stays visible", "Processes & Watches", "Background Jobs (1)", "mix test", "beta", "Scheduled Watches & Timers (1)", "ci-watch", "alpha", "gh run view"} {
		if !strings.Contains(view, want) {
			t.Fatalf("inline jobs drawer missing %q:\n%s", want, view)
		}
	}

	// Move down to the schedule row and cancel it with x.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("j")})
	moved := updated.(model)
	if moved.jobsSelected != 1 {
		t.Fatalf("jobsSelected after j = %d, want 1", moved.jobsSelected)
	}

	cancelledSched, cancelSchedCmd := moved.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("x")})
	afterSchedCancel := cancelledSched.(model)
	runCmd(cancelSchedCmd)
	stopSchedLine := writer.requested("schedules.cancel")
	if stopSchedLine == "" || !strings.Contains(stopSchedLine, `"name":"ci-watch"`) || !strings.Contains(stopSchedLine, `"agent_id":"agent-1"`) {
		t.Fatalf("expected schedules.cancel RPC, got %q", stopSchedLine)
	}
	if len(afterSchedCancel.schedules) != 0 || afterSchedCancel.jobsSelected != 0 {
		t.Fatalf("schedule should be optimistically removed: schedules=%d selected=%d", len(afterSchedCancel.schedules), afterSchedCancel.jobsSelected)
	}

	// Press Enter on the remaining job to jump to agent-2 and close the drawer.
	jumped, jumpCmd := afterSchedCancel.Update(tea.KeyMsg{Type: tea.KeyEnter})
	afterJump := jumped.(model)
	if afterJump.dockMode != dockClosed || afterJump.activeAgentID != "agent-2" || jumpCmd == nil {
		t.Fatalf("enter should jump to agent-2 and close drawer: dockMode=%v active=%q cmd=%v", afterJump.dockMode, afterJump.activeAgentID, jumpCmd != nil)
	}

	// Cancel the job directly with d and verify processes.stop payload.
	afterJump.dockMode = dockDrawerOpen
	afterJump.jobsSelected = 0
	cancelledJob, cancelJobCmd := afterJump.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("d")})
	afterJobCancel := cancelledJob.(model)
	runCmd(cancelJobCmd)
	stopJobLine := writer.requested("processes.stop")
	if stopJobLine == "" || !strings.Contains(stopJobLine, `"job_id":"job-1"`) || !strings.Contains(stopJobLine, `"agent_id":"agent-2"`) {
		t.Fatalf("expected processes.stop RPC, got %q", stopJobLine)
	}
	if len(afterJobCancel.jobsList) != 0 {
		t.Fatalf("job should be optimistically removed: %#v", afterJobCancel.jobsList)
	}

	emptyView := xansi.Strip(afterJobCancel.View())
	if !strings.Contains(emptyView, "No active background jobs or scheduled watches.") {
		t.Fatalf("empty jobs drawer missing empty-state copy:\n%s", emptyView)
	}

	closed, _ := afterJobCancel.Update(tea.KeyMsg{Type: tea.KeyEsc})
	if closed.(model).dockMode != dockClosed {
		t.Fatal("esc should close jobs drawer")
	}
}

func TestJobsDrawerToleratesUnknownSchedulesListMethod(t *testing.T) {
	m, writer := recordingModel()
	m, cmd := m.openJobsOverlay()
	runCmd(cmd)
	schedLine := writer.requested("schedules.list")
	if schedLine == "" {
		t.Fatal("expected schedules.list request")
	}
	m.status = "Connected"
	m.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     recordedRequestID(schedLine),
		Result: json.RawMessage(`{"error":"unknown method: schedules.list"}`),
	})
	if m.status != "Connected" || m.jobsLoading {
		t.Fatalf("unknown schedules.list should be ignored cleanly: status=%q loading=%t", m.status, m.jobsLoading)
	}
}

func TestInitRequestsSchedulesListAndSchedulesChangedUpdatesFooter(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 100, 24
	m.projectRoot = "/repo/a"
	m.agents = []agentSummary{
		{ID: "agent-a", ProjectRoot: "/repo/a", Status: "idle"},
		{ID: "agent-b", ProjectRoot: "/repo/b", Status: "idle"},
	}
	m.resize()

	runCmd(m.Init())
	if writer.requested("schedules.list") == "" {
		t.Fatalf("Init() should request schedules.list, got %#v", writer.lines)
	}

	m.applyProtocol(protocolMessage{
		Type:  "event",
		Event: "schedules.changed",
		Schedules: []scheduleItem{
			{ID: "s1", Name: "ci-watch", AgentID: "agent-a", Kind: "watch"},
			{ID: "s2", Name: "other-watch", AgentID: "agent-b", Kind: "watch"},
		},
	})
	if got := m.watchCount(); got != 1 {
		t.Fatalf("watchCount() = %d, want 1 in-scope watch", got)
	}
	plain := xansi.Strip(m.View())
	if !strings.Contains(plain, "1 watch") {
		t.Fatalf("footer should show project-scoped 1 watch after schedules.changed:\n%s", plain)
	}
}

func TestDownArrowFocusesBottomDockPillAndOpensInlineDrawer(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 100, 24
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.agents = []agentSummary{{ID: "agent-1", Name: "alpha", Status: "idle"}}
	m.schedules = []scheduleItem{{ID: "s1", Name: "nightly", AgentID: "agent-1", Kind: "watch", Command: "echo ok"}}
	m.messages = []message{{role: "Assistant", body: "hello from transcript"}}
	m.resize()
	m.refreshConversation()

	// Down on the last line of composer focuses the dock pill.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
	pill := updated.(model)
	if pill.dockMode != dockPillFocused {
		t.Fatalf("dockMode after ↓ = %v, want dockPillFocused", pill.dockMode)
	}
	pillView := xansi.Strip(pill.View())
	if !strings.Contains(pillView, "Agents") || !strings.Contains(pillView, "1 watch") || !strings.Contains(pillView, "←/→ select · enter open · ↑ back") {
		t.Fatalf("focused pill missing calm brand or hint bar:\n%s", pillView)
	}
	if pill.dockPillIndex != 1 {
		t.Fatalf("down from composer should focus first activity pill (index 1), got %d", pill.dockPillIndex)
	}
	// Left from the left-most activity pill opens the agent list directly instead of selecting Agents ←.
	openList, listCmd := pill.Update(tea.KeyMsg{Type: tea.KeyLeft})
	openListModel := openList.(model)
	if !openListModel.showAgentList || openListModel.dockMode != dockClosed || listCmd == nil {
		t.Fatalf("← from leftmost activity pill should open agent list: showAgentList=%v dockMode=%v cmd=%v", openListModel.showAgentList, openListModel.dockMode, listCmd != nil)
	}
	// Right stays on the last activity pill and never wraps to Agents ←.
	rightMsg, _ := pill.Update(tea.KeyMsg{Type: tea.KeyRight})
	if rightMsg.(model).dockPillIndex != 1 {
		t.Fatalf("→ on only activity pill should stay at index 1, got %d", rightMsg.(model).dockPillIndex)
	}
	// With two activity pills (job + watch), → moves to index 2, ← moves back to 1, and ← from 1 opens Agents.
	multi := pill
	multi.agents = []agentSummary{{ID: "agent-1", Name: "alpha", Status: "idle", BackgroundJobCount: 1}}
	multiRight, _ := multi.Update(tea.KeyMsg{Type: tea.KeyRight})
	if multiRight.(model).dockPillIndex != 2 {
		t.Fatalf("→ from pill 1 with 2 activity pills should move to index 2, got %d", multiRight.(model).dockPillIndex)
	}
	multiClamp, _ := multiRight.(model).Update(tea.KeyMsg{Type: tea.KeyRight})
	if multiClamp.(model).dockPillIndex != 2 {
		t.Fatalf("→ at rightmost pill should stay at index 2 (not wrap to Agents), got %d", multiClamp.(model).dockPillIndex)
	}
	multiBack, _ := multiClamp.(model).Update(tea.KeyMsg{Type: tea.KeyLeft})
	if multiBack.(model).dockPillIndex != 1 || multiBack.(model).showAgentList {
		t.Fatalf("← from pill 2 should move to pill 1 without opening Agents: idx=%d showAgentList=%v", multiBack.(model).dockPillIndex, multiBack.(model).showAgentList)
	}
	multiAgents, multiCmd := multiBack.(model).Update(tea.KeyMsg{Type: tea.KeyLeft})
	if !multiAgents.(model).showAgentList || multiAgents.(model).dockMode != dockClosed || multiCmd == nil {
		t.Fatalf("← from pill 1 should open agent list: showAgentList=%v dockMode=%v cmd=%v", multiAgents.(model).showAgentList, multiAgents.(model).dockMode, multiCmd != nil)
	}

	// Up returns to composer.
	back, _ := pill.Update(tea.KeyMsg{Type: tea.KeyUp})
	if back.(model).dockMode != dockClosed {
		t.Fatalf("↑ from pill should return to dockClosed, got %v", back.(model).dockMode)
	}

	// Typing from pill exits pill and forwards rune into composer.
	typed, _ := pill.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("a")})
	typedModel := typed.(model)
	if typedModel.dockMode != dockClosed || typedModel.composer.Value() != "a" {
		t.Fatalf("typing from pill: dockMode=%v composer=%q", typedModel.dockMode, typedModel.composer.Value())
	}

	// Enter from pill opens inline drawer while keeping transcript visible.
	opened, openCmd := pill.Update(tea.KeyMsg{Type: tea.KeyEnter})
	drawer := opened.(model)
	if drawer.dockMode != dockDrawerOpen || openCmd == nil {
		t.Fatalf("Enter from pill: dockMode=%v cmd=%v", drawer.dockMode, openCmd != nil)
	}
	runCmd(openCmd)
	if writer.requested("processes.list") == "" || writer.requested("schedules.list") == "" {
		t.Fatalf("opening drawer from pill should refresh processes & schedules")
	}
	drawer.todos = []todoItem{{Task: "build release"}}
	if drawer.renderTodos() != "" {
		t.Fatalf("renderTodos() should be empty while dockDrawerOpen, got %q", drawer.renderTodos())
	}
	drawerView := xansi.Strip(drawer.View())
	if !strings.Contains(drawerView, "hello from transcript") || !strings.Contains(drawerView, "Processes & Watches") ||
		!strings.Contains(drawerView, "╭─ Processes & Watches") || !strings.Contains(drawerView, "╰") {
		t.Fatalf("inline drawer should render rounded box and keep transcript visible:\n%s", drawerView)
	}
	if lines := strings.Split(drawer.jobsDrawerView(drawer.jobsDrawerRows()), "\n"); len(lines) != drawer.jobsDrawerRows() {
		t.Fatalf("jobsDrawerView line count = %d, want %d", len(lines), drawer.jobsDrawerRows())
	}

	// Up at row 0 closes drawer back to composer and restores todos.
	closed, _ := drawer.Update(tea.KeyMsg{Type: tea.KeyUp})
	closedModel := closed.(model)
	if closedModel.dockMode != dockClosed {
		t.Fatalf("↑ at row 0 should close drawer, got %v", closedModel.dockMode)
	}
	if closedModel.renderTodos() == "" {
		t.Fatalf("renderTodos() should restore once drawer closes")
	}
}
