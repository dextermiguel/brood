package main

import (
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// An empty inventory opens the blank terminal: launching Brood Agent must not
// manufacture an agent nobody asked for. The first message creates it.
func TestEmptyInitialAgentListOpensTheBlankTerminal(t *testing.T) {
	backend := &backend{messages: make(chan protocolMessage), pending: map[string]requestContext{
		"list":   {method: "agents.list", sequence: 1},
		"create": {method: "agents.create", sequence: 2},
	}}
	m := newModel(backend)
	m.activeAgentID, m.lastAgentFile = "", ""

	listResult, _ := json.Marshal(map[string]any{"agents": []agentSummary{}})

	updated, _ := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", ID: "list", Result: listResult}})
	blank := updated.(model)
	if blank.loading || blank.createAfterAgentList || blank.activeAgentID != "" {
		t.Fatalf("empty initial list should open blank: loading=%t create=%t active=%q", blank.loading, blank.createAfterAgentList, blank.activeAgentID)
	}
	if !blank.composer.Focused() {
		t.Fatal("the blank terminal must be typable immediately")
	}

	sent, _ := blank.sendMessage("first message")
	if !sent.creatingAgent || sent.pendingSendText != "first message" {
		t.Fatalf("first send should create lazily: creating=%t pending=%q", sent.creatingAgent, sent.pendingSendText)
	}
	createdResult, _ := json.Marshal(map[string]any{"agent": agentSummary{ID: "agent-1", Name: "agent-1"}})
	sent.applyProtocol(protocolMessage{Type: "response", ID: "create", Result: createdResult})
	if sent.activeAgentID != "agent-1" || sent.showAgentList {
		t.Fatalf("created agent should be selected: active=%q list=%t", sent.activeAgentID, sent.showAgentList)
	}
}

func TestSelectingAgentClearsPreviousRunBeforeSnapshotAndEscapeDoesNotCancelTarget(t *testing.T) {
	m, writer := recordingModel()
	m.activeAgentID = "agent-a"
	m.displayedAgentID = "agent-a"
	m.agents = []agentSummary{{ID: "agent-a", Status: "running"}, {ID: "agent-b", Status: "idle"}}
	m.selectedAgent = 1
	m.showAgentList = true
	m.loading = true
	m.generationStarted = time.Now()
	m.receiving = true
	m.reasoning = true
	m.currentThought = "old thought"
	m.toolActivity = "old tool"
	m.incomingChars = 42
	m.composer.SetValue("draft for agent a")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	selected := updated.(model)
	runCmd(cmd)
	if selected.activeAgentID != "agent-b" || selected.isGenerating() {
		t.Fatalf("selected agent/generation = %q/%t, want agent-b/not generating", selected.activeAgentID, selected.isGenerating())
	}
	if selected.composer.Value() != "" || selected.receiving || selected.reasoning || selected.currentThought != "" || selected.toolActivity != "" || selected.incomingChars != 0 {
		t.Fatalf("pending switch leaked prior terminal state: %#v", selected)
	}
	if got := writer.requested("conversation.get"); !strings.Contains(got, `"agent_id":"agent-b"`) {
		t.Fatalf("selection conversation request = %q, want agent-b", got)
	}

	updated, cmd = selected.Update(tea.KeyMsg{Type: tea.KeyEscape})
	idle := updated.(model)
	runCmd(cmd)
	if idle.status != "Loading agent…" || writer.requested("conversation.cancel") != "" {
		t.Fatalf("escape during target load should not cancel: status=%q cancel=%q", idle.status, writer.requested("conversation.cancel"))
	}
}

func TestCreateResponseWinsOverDelayedInitialResponses(t *testing.T) {
	backend := &backend{pending: map[string]requestContext{
		"1": {method: "agents.list", sequence: 1},
		"2": {method: "conversation.get", agentID: "agent-1", sequence: 2},
		"3": {method: "agents.create", sequence: 3},
	}}
	m := newModel(backend)

	created, _ := json.Marshal(map[string]any{"agent": agentSummary{ID: "agent-2", Name: "agent-2"}, "conversation": conversationPayload{AgentID: "agent-2"}})
	m.applyProtocol(protocolMessage{Type: "response", ID: "3", Result: created})
	if m.activeAgentID != "agent-2" {
		t.Fatalf("active agent after create = %q, want agent-2", m.activeAgentID)
	}

	// Startup requests are dispatched concurrently by the server and may finish
	// after create. Neither one may put the UI back on agent-1.
	oldConversation, _ := json.Marshal(map[string]any{"conversation": conversationPayload{AgentID: "agent-1", Messages: []apiMessage{{Role: "assistant", Text: "old"}}}})
	m.applyProtocol(protocolMessage{Type: "response", ID: "2", Result: oldConversation})
	oldList, _ := json.Marshal(map[string]any{"agents": []agentSummary{{ID: "agent-1", Name: "agent-1"}}})
	m.applyProtocol(protocolMessage{Type: "response", ID: "1", Result: oldList})

	if m.activeAgentID != "agent-2" || m.displayedAgentID != "agent-2" {
		t.Fatalf("delayed responses changed active/displayed agent to %q/%q", m.activeAgentID, m.displayedAgentID)
	}
}

func TestLeftArrowOnlyOpensAgentsFromTheBeginningOfTheComposer(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("draft")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
	insideDraft := updated.(model)
	if insideDraft.showAgentList || insideDraft.composer.Value() != "draft" {
		t.Fatalf("left inside draft = showAgentList:%t value:%q", insideDraft.showAgentList, insideDraft.composer.Value())
	}

	for range []rune("draft") {
		var cmd tea.Cmd
		insideDraft.composer, cmd = insideDraft.composer.Update(tea.KeyMsg{Type: tea.KeyLeft})
		_ = cmd
	}
	if !insideDraft.composerAtBeginning() {
		t.Fatal("cursor should be at the beginning after moving left across the draft")
	}

	updated, cmd := insideDraft.Update(tea.KeyMsg{Type: tea.KeyLeft})
	atBeginning := updated.(model)
	if !atBeginning.showAgentList || cmd == nil {
		t.Fatalf("left at composer start should open agents: showAgentList:%t cmd:%v", atBeginning.showAgentList, cmd != nil)
	}

	empty := testModel()
	empty.loading = false
	updated, cmd = empty.Update(tea.KeyMsg{Type: tea.KeyLeft})
	if !updated.(model).showAgentList || cmd == nil {
		t.Fatal("left with an empty composer should open agents")
	}
}

func TestLeftArrowHighlightsTheOpenAgentNotTheBrowseCursor(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "current"
	m.displayedAgentID = "current"
	m.agents = []agentSummary{
		{ID: "other", Status: "idle", Name: "other"},
		{ID: "current", Status: "running", Name: "current"},
		{ID: "third", Status: "idle", Name: "third"},
	}
	m.selectedAgent = 0

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
	got := updated.(model)
	if !got.showAgentList || cmd == nil {
		t.Fatalf("left should open agents: show=%t cmd=%v", got.showAgentList, cmd != nil)
	}
	if got.selectedAgentID() != "current" || got.activeAgentID != "current" {
		t.Fatalf("left-arrow list should highlight the open agent, selected=%q active=%q", got.selectedAgentID(), got.activeAgentID)
	}
}

func TestLeftArrowRevealsAnArchivedOpenAgent(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "archived"
	m.displayedAgentID = "archived"
	m.showArchivedAgents = false
	m.agents = []agentSummary{
		{ID: "live", Status: "idle", Name: "live"},
		{ID: "archived", Status: "inactive", Name: "archived", Archived: true},
	}
	m.selectedAgent = 0

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
	got := updated.(model)
	if !got.showAgentList || !got.showArchivedAgents {
		t.Fatalf("left on an archived conversation should reveal archives: list=%t archived=%t", got.showAgentList, got.showArchivedAgents)
	}
	if got.selectedAgentID() != "archived" {
		t.Fatalf("left-arrow list should highlight the archived open agent, selected=%q", got.selectedAgentID())
	}
}

func TestRightArrowCyclesThroughUnreadAgentsWithoutTouchingDrafts(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "open"
	m.displayedAgentID = "open"
	m.agents = []agentSummary{
		{ID: "open", Status: "idle", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "first", Status: "idle", Unread: 2, LastActiveAt: "2026-02-01T00:00:00Z"},
		{ID: "helper", Status: "idle", Subagent: true, Unread: 4, LastActiveAt: "2026-01-15T00:00:00Z"},
		{ID: "archived", Status: "inactive", Archived: true, Unread: 1, LastActiveAt: "2026-01-10T00:00:00Z"},
		{ID: "second", Status: "idle", Unread: 1, LastActiveAt: "2026-01-01T00:00:00Z"},
	}
	m.conversationCache["first"] = conversationPayload{
		AgentID:  "first",
		Messages: []apiMessage{{Role: "assistant", Text: "stale cached reply"}},
	}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRight})
	first := updated.(model)
	runCmd(cmd)
	if first.activeAgentID != "first" || !first.retrieving {
		t.Fatalf("first unread switch = active:%q retrieving:%t", first.activeAgentID, first.retrieving)
	}
	if len(first.messages) != 0 {
		t.Fatalf("unread switch rendered stale cache before fresh snapshot: %#v", first.messages)
	}
	if got := writer.requested("conversation.get"); !strings.Contains(got, `"agent_id":"first"`) {
		t.Fatalf("first unread request = %q", got)
	}

	first.setConversation(conversationPayload{AgentID: "first"})
	if first.agents[1].Unread != 0 {
		t.Fatalf("rendered snapshot should clear local unread, got %d", first.agents[1].Unread)
	}
	updated, cmd = first.Update(tea.KeyMsg{Type: tea.KeyRight})
	second := updated.(model)
	if second.activeAgentID != "second" || cmd == nil {
		t.Fatalf("second unread switch = active:%q cmd:%v (archived must not count as unread)", second.activeAgentID, cmd != nil)
	}

	draft := m
	draft.composer.SetValue("keep this")
	draft.composer, _ = draft.composer.Update(tea.KeyMsg{Type: tea.KeyLeft})
	updated, _ = draft.Update(tea.KeyMsg{Type: tea.KeyRight})
	inside := updated.(model)
	if inside.activeAgentID != "open" || inside.composer.Value() != "keep this" {
		t.Fatalf("right inside draft switched agents: active=%q draft=%q", inside.activeAgentID, inside.composer.Value())
	}

	updated, _ = inside.Update(tea.KeyMsg{Type: tea.KeyRight})
	leftDraft := updated.(model)
	if leftDraft.activeAgentID != "second" || leftDraft.conversationDrafts["open"] != "keep this" {
		t.Fatalf("right at draft end did not preserve and switch: active=%q drafts=%#v", leftDraft.activeAgentID, leftDraft.conversationDrafts)
	}
	back, _ := leftDraft.openAgent(0)
	back.setConversation(conversationPayload{AgentID: "open"})
	if back.composer.Value() != "keep this" {
		t.Fatalf("returning to agent did not restore draft: %q", back.composer.Value())
	}
}

func TestRightArrowDoesNothingWithoutUnreadOrDuringRetrieval(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "open"
	m.displayedAgentID = "open"
	m.agents = []agentSummary{{ID: "open", Status: "idle"}, {ID: "other", Status: "idle"}}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRight})
	if got := updated.(model); got.activeAgentID != "open" || cmd != nil {
		t.Fatalf("right without unread switched agents: active=%q cmd=%v", got.activeAgentID, cmd != nil)
	}

	m.agents[1].Unread = 1
	m.retrieving = true
	updated, cmd = m.Update(tea.KeyMsg{Type: tea.KeyRight})
	if got := updated.(model); got.activeAgentID != "open" || cmd != nil {
		t.Fatalf("right during retrieval switched agents: active=%q cmd=%v", got.activeAgentID, cmd != nil)
	}
}

func TestAgentListShowsIconsOnlyForMeaningfulStatus(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "idle", Status: "idle"},
		{ID: "live", Status: "running"},
		{ID: "offline", Status: "inactive"},
		{ID: "blocked", Status: "blocked"},
	}
	m.selectedAgent = 1
	m.spinnerFrame = 3
	view := xansi.Strip(m.agentListView())

	if !strings.Contains(view, spinnerFrames[3]+" live") || !strings.Contains(view, "! blocked") {
		t.Fatalf("meaningful status icons missing: %q", view)
	}
	if strings.Contains(view, "○ idle") || strings.Contains(view, "◇ offline") || strings.Contains(view, "✓ idle") {
		t.Fatalf("settled conversations must stay unmarked: %q", view)
	}
}

func TestAgentListSpinnerAnimatesWithoutAnActiveRun(t *testing.T) {
	m := testModel()
	m.showAgentList = true
	m.agents = []agentSummary{{ID: "live", Status: "running"}}
	if m.isGenerating() {
		t.Fatal("precondition: no run should be in flight")
	}

	next, cmd := m.Update(spinnerTickMsg(time.Now()))
	updated := next.(model)
	if updated.spinnerFrame != 1 {
		t.Fatalf("spinnerFrame = %d, want the next frame", updated.spinnerFrame)
	}
	if cmd == nil {
		t.Fatal("the agent list spinner must schedule the next tick")
	}
	if !updated.spinnerTicking {
		t.Fatal("the rescheduled ticker should be recorded so it stays single")
	}

	// A second request while a tick is pending must not add a second ticker.
	if extra := (&updated).startSpinner(); extra != nil {
		t.Fatal("startSpinner should be a no-op while a tick is already pending")
	}

	// With the list closed and nothing running, the ticker must stop.
	idle := testModel()
	if _, cmd := idle.Update(spinnerTickMsg(time.Now())); cmd != nil {
		t.Fatal("an idle client should not keep ticking")
	}
}

func TestAgentListNestsSubagentsUnderParentAndKeepsOrphansSelectable(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "parent", Name: "Planner", Status: "idle", LastActiveAt: "2026-01-01T00:00:00Z"},
		{ID: "child", Name: "Researcher", Status: "running", Subagent: true, ParentID: "parent", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "orphan", Name: "orphan", Status: "running", Subagent: true, ParentID: "missing", LastActiveAt: "2026-02-01T00:00:00Z"},
	}
	m.selectedAgent = 1

	view := xansi.Strip(m.agentListView())
	oIdx := strings.Index(view, "↳ orphan (missing)")
	// Planner is idle but its Researcher is running, so it carries the
	// delegated spinner in the status gutter.
	pIdx := strings.Index(view, "\n  "+spinnerFrames[m.spinnerFrame%len(spinnerFrames)]+" Planner")
	rIdx := strings.Index(view, "└─ Researcher")
	if oIdx == -1 || pIdx == -1 || rIdx == -1 || oIdx > pIdx || pIdx > rIdx {
		t.Fatalf("tree order should put orphan first by recency, then Planner, then nested Researcher: %q", view)
	}
	if strings.Contains(view, "Researcher (Planner)") {
		t.Fatalf("nested child should omit redundant parent suffix: %q", view)
	}
	if !strings.Contains(view, "❯ "+spinnerFrames[m.spinnerFrame%len(spinnerFrames)]+" └─ Researcher") {
		t.Fatalf("selected subagent is not independently selectable: %q", view)
	}
}

func TestAgentListCountsWorkersAndNestsTreeRows(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "lead", Name: "Lead", Status: "idle"},
		{ID: "research", Name: "Research", Status: "running", Subagent: true, ParentID: "lead"},
		{ID: "verify", Name: "Verify", Status: "running", Subagent: true, ParentID: "lead"},
	}
	view := xansi.Strip(m.agentListView())
	if !strings.Contains(view, "2 working") || !strings.Contains(view, "├─ Research") || !strings.Contains(view, "└─ Verify") {
		t.Fatalf("tree worker roster/count = %q", view)
	}
}

func TestAgentListKeepsRowsToOneLineAndIgnoresLifecycleForOrdering(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "worker", Status: "running", Preview: "compiling", LastActiveAt: "2026-01-01T00:00:00Z"},
		{ID: "sleeper", Status: "inactive", Preview: "old research", LastActiveAt: "2026-03-01T00:00:00Z"},
	}
	view := xansi.Strip(m.agentListView())
	if strings.Index(view, "sleeper") > strings.Index(view, "worker") {
		t.Fatalf("newer inactive conversation was sunk by status: %q", view)
	}
	if strings.Contains(view, " · inactive") || strings.Contains(view, " · working") {
		t.Fatalf("lifecycle labels leaked into flat rows: %q", view)
	}
}

func TestAgentListScrollsToKeepTheSelectionVisible(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 10
	m.resize()
	for i := 0; i < 30; i++ {
		m.agents = append(m.agents, agentSummary{ID: fmt.Sprintf("agent-%02d", i), Status: "idle"})
	}
	m.selectedAgent = 29
	m.showAgentList = true

	view := xansi.Strip(m.agentListView())
	if lines := strings.Count(view, "\n") + 1; lines > 10 {
		t.Fatalf("agent list overflows the terminal height: %d lines", lines)
	}
	if !strings.Contains(view, "❯   agent-29") {
		t.Fatalf("selected agent scrolled out of view: %q", view)
	}
}

func TestAgentListNavigationFollowsDisplayOrder(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "sleeper", Status: "inactive"},
		{ID: "worker", Status: "running"},
	}
	m.selectedAgent = 1
	m.showAgentList = true

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
	got := updated.(model)
	if got.agents[got.selectedAgent].ID != "sleeper" {
		t.Fatalf("down should move to the next displayed agent, got %q", got.agents[got.selectedAgent].ID)
	}
}

func TestAgentListSelectionOpensTheChosenAgent(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{{ID: "agent-1", Status: "idle"}, {ID: "agent-2", Status: "running"}}
	m.showAgentList = true
	m.selectedAgent = 1

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRight})
	got := updated.(model)
	if got.showAgentList || got.activeAgentID != "agent-2" || cmd == nil {
		t.Fatalf("agent selection failed: %#v", got)
	}
}

func TestAgentListLowercaseNCreatesANewAgent(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.showAgentList = true
	m.agents = []agentSummary{{ID: "agent-1", Name: "backend", Status: "idle"}, {ID: "agent-2", Status: "running"}}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("n")})
	got := updated.(model)
	if !got.loading || got.status != connectingStatusLabel || cmd == nil {
		t.Fatalf("lowercase n should create a new agent: %#v", got)
	}
	if got.showAgentList || got.activeAgentID != "" || got.displayedAgentID != "" {
		t.Fatalf("n should immediately open a blank terminal: list=%t active=%q displayed=%q", got.showAgentList, got.activeAgentID, got.displayedAgentID)
	}
	// The handshake used to toast twice (creatingAgent + stamped status).
	// It belongs once, on the top-bar idle/active slot.
	rows := frameRows(got)
	joined := strings.Join(rows, "\n")
	if count := strings.Count(joined, connectingStatusLabel); count != 1 {
		t.Fatalf("Connecting… should render once after n, got %d:\n%s", count, joined)
	}
	if !strings.Contains(rows[0], connectingStatusLabel) {
		t.Fatalf("Connecting… belongs on the top bar after n: %q", rows[0])
	}
	if toastRowOf(rows[topBarHeight:], connectingStatusLabel) >= 0 {
		t.Fatalf("Connecting… must not toast after n:\n%s", joined)
	}
	if strings.Contains(rows[0], "idle") || strings.Contains(rows[0], "active") {
		t.Fatalf("Connecting… should replace idle/active after n: %q", rows[0])
	}
}

func TestEmptyAgentListCreatesAnAgentInsteadOfTrappingTheUser(t *testing.T) {
	m := testModel()
	m.showAgentList = true

	for _, key := range []tea.KeyType{tea.KeyEnter, tea.KeyRight} {
		updated, cmd := m.Update(tea.KeyMsg{Type: key})
		got := updated.(model)
		if !got.loading || cmd == nil {
			t.Fatalf("empty agent list should create an agent: %#v", got)
		}
	}
}

func TestAgentUpdateResponseReplacesTheSummaryInsteadOfDuplicating(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "agent-1", Model: "gpt-5.6-luna"}}
	m.activeAgentID = "agent-1"

	payload, _ := json.Marshal(map[string]any{"agent": agentSummary{ID: "agent-1", Provider: "codex", Model: "gpt-5.6-terra"}})
	m.applyProtocol(protocolMessage{Type: "response", Result: payload})

	if len(m.agents) != 1 || m.agents[0].Model != "gpt-5.6-terra" {
		t.Fatalf("agents = %#v, want one updated summary", m.agents)
	}
	if m.model != "gpt-5.6-terra" {
		t.Fatalf("footer model = %q, want the updated model", m.model)
	}
}

func TestEmptyAgentListBlanksADeletedRememberedAgent(t *testing.T) {
	m := testModel()
	m.activeAgentID = "deleted-agent"
	m.displayedAgentID = "deleted-agent"
	m.backend.pending = map[string]requestContext{
		"1": {method: "agents.list", sequence: 1},
	}

	payload, _ := json.Marshal(map[string]any{"agents": []agentSummary{}})
	updated, cmd := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", ID: "1", Result: payload}})
	got := updated.(model)

	_ = cmd
	if got.createAfterAgentList || got.loading {
		t.Fatalf("empty inventory should open blank: create=%t loading=%t", got.createAfterAgentList, got.loading)
	}
	if got.activeAgentID != "" || got.displayedAgentID != "" {
		t.Fatalf("deleted selection was retained: active=%q displayed=%q", got.activeAgentID, got.displayedAgentID)
	}
}

func TestAgentListNAlwaysCreatesAnAgent(t *testing.T) {
	m := testModel()
	m.showAgentList = true
	m.agents = []agentSummary{{ID: "agent-1", Status: "idle"}}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("n")})
	got := updated.(model)
	if cmd == nil || !got.loading || got.status != "Connecting…" {
		t.Fatalf("n from the agent list should create an agent: loading=%t status=%q", got.loading, got.status)
	}
}

func TestFooterIsOneLineWithAnAgentListHintAndNoBreakdown(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.agents = []agentSummary{{ID: "agent-1", Status: "idle"}}
	m.resize()

	view := xansi.Strip(m.View())
	footer := strings.Split(view, "\n")
	last := footer[len(footer)-2]
	if !strings.Contains(last, "Agents") {
		t.Fatalf("footer should show Agents pill: %q", last)
	}
	if strings.Contains(view, "0 working · 1 idle") || strings.Contains(view, "Connected to BEAM") {
		t.Fatalf("footer should drop the agent breakdown and BEAM badge: %q", view)
	}
	if strings.Contains(view, "normal") {
		t.Fatalf("footer should omit the normal service tier: %q", view)
	}
}

// A recording backend captures the requests a keypress or event produces, so
// read markers can be asserted by method instead of "some command was
// returned".
type recordingWriter struct {
	mu    sync.Mutex
	lines []string
}

func (w *recordingWriter) Write(payload []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.lines = append(w.lines, strings.TrimSpace(string(payload)))
	return len(payload), nil
}

func (w *recordingWriter) Close() error { return nil }

func (w *recordingWriter) requested(method string) string {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, line := range w.lines {
		if strings.Contains(line, `"method":"`+method+`"`) {
			return line
		}
	}
	return ""
}

func recordingModel() (model, *recordingWriter) {
	writer := &recordingWriter{}
	// A closed channel keeps waitForProtocol from blocking the test when a
	// batched command is executed to inspect the requests it sends.
	messages := make(chan protocolMessage)
	close(messages)
	m := newModel(&backend{messages: messages, stdin: writer})
	m.activeAgentID, m.lastAgentFile = "", ""
	return m, writer
}

func runCmd(cmd tea.Cmd) {
	if cmd == nil {
		return
	}
	if msg := cmd(); msg != nil {
		if batch, ok := msg.(tea.BatchMsg); ok {
			for _, sub := range batch {
				runCmd(sub)
			}
		}
	}
}

func applyCmds(m model, cmd tea.Cmd) model {
	if cmd == nil {
		return m
	}
	msg := cmd()
	if msg == nil {
		return m
	}
	if batch, ok := msg.(tea.BatchMsg); ok {
		for _, sub := range batch {
			m = applyCmds(m, sub)
		}
		return m
	}
	next, nextCmd := m.Update(msg)
	return applyCmds(next.(model), nextCmd)
}

func TestAgentListOrdersByRecentActivity(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "older-unread", Status: "inactive", Unread: 2, LastActiveAt: "2026-01-01T00:00:00Z"},
		{ID: "newest", Status: "idle", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "middle-running", Status: "running", LastActiveAt: "2026-02-01T00:00:00Z"},
	}
	m.showAgentList = true

	entries := m.agentListEntries()
	got := make([]string, 0, len(entries))
	for _, entry := range entries {
		got = append(got, m.agents[entry.index].ID)
	}
	want := []string{"newest", "middle-running", "older-unread"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("conversation order = %v, want %v", got, want)
	}

	view := xansi.Strip(m.agentListView())
	if strings.Contains(view, "── active ──") || strings.Contains(view, "── idle ──") || strings.Contains(view, "── inactive ──") || strings.Contains(view, " · idle") || strings.Contains(view, " · inactive") {
		t.Fatalf("flat conversation list leaked lifecycle grouping: %q", view)
	}
	// Unread conversation renders with unread badge (●) while strictly respecting recency order
	if strings.Index(view, "newest") > strings.Index(view, "older-unread") {
		t.Fatalf("recency order violated: %q", view)
	}
	if !strings.Contains(view, "● older-unread") {
		t.Fatalf("unread badge missing: %q", view)
	}
}

func TestAgentListNestsChildDirectlyUnderParent(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "parent", Status: "idle", LastActiveAt: "2026-01-01T00:00:00Z"},
		{ID: "child", Status: "idle", Subagent: true, ParentID: "parent", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "peer", Status: "idle", LastActiveAt: "2026-02-01T00:00:00Z"},
	}

	entries := m.agentListEntries()
	got := make([]string, 0, len(entries))
	for _, entry := range entries {
		got = append(got, m.agents[entry.index].ID)
	}
	want := []string{"peer", "parent", "child"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("tree conversation order = %v, want %v", got, want)
	}
	if !entries[2].nested || entries[2].treePrefix != "└─ " {
		t.Fatalf("child entry = %+v, want nested with └─ ", entries[2])
	}
}

func TestAgentListUsesStableIDOrderWhenActivityIsUnknown(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "zeta", Status: "inactive"},
		{ID: "alpha", Status: "idle"},
	}

	entries := m.agentListEntries()
	if got := []string{m.agents[entries[0].index].ID, m.agents[entries[1].index].ID}; !reflect.DeepEqual(got, []string{"alpha", "zeta"}) {
		t.Fatalf("timestamp-free order = %v", got)
	}
}

func TestAgentListHidesArchivedUnread(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "terminal", Status: "idle", Unread: 2},
		{ID: "archived", Status: "inactive", Archived: true, Unread: 5},
	}
	m.showAgentList = true
	m.showArchivedAgents = true

	if got := m.unreadMessageCount(); got != 1 {
		t.Fatalf("archived unread should not reach the status UI, got %d", got)
	}
	view := xansi.Strip(m.agentListView())
	if strings.Contains(view, "archived · inactive · unread") {
		t.Fatalf("archived agents must not render an unread badge: %q", view)
	}
	if strings.Contains(view, "● archived") {
		t.Fatalf("archived agents must not render an unread icon: %q", view)
	}
	if index, ok := m.nextUnreadAgent(); !ok || m.agents[index].ID != "terminal" {
		t.Fatalf("next-unread shortcut = %v/%q, want the live agent", ok, m.agents[index].ID)
	}
}

func TestAgentListHidesTelegramOwnedUnread(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "terminal", Status: "idle", Unread: 2},
		{ID: "telegram", Status: "inactive", ChannelOwner: "telegram", Unread: 5},
	}
	m.showAgentList = true

	if got := m.unreadMessageCount(); got != 1 {
		t.Fatalf("only terminal-owned unread should reach the status UI, got %d", got)
	}
	if view := xansi.Strip(m.agentListView()); strings.Contains(view, "5 unread") {
		t.Fatalf("Telegram-owned unread must not render or promote the row: %q", view)
	}
}

func TestAgentListHidesUnreadForTheConversationOnScreen(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.displayedAgentID = "open"
	m.agents = []agentSummary{{ID: "open", Status: "idle", Unread: 3}, {ID: "other", Status: "idle"}}
	m.showAgentList = true

	if view := xansi.Strip(m.agentListView()); strings.Contains(view, "unread") {
		t.Fatalf("the displayed conversation is read by definition: %q", view)
	}
}

func TestAgentListDoesNotShowOrPrioritizeSubagentUnreads(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "other", Status: "idle"},
		{ID: "parent", Status: "idle"},
		{ID: "worker", Status: "inactive", Subagent: true, ParentID: "parent", Unread: 2},
	}
	m.showAgentList = true

	view := xansi.Strip(m.agentListView())
	if strings.Contains(view, "● worker") {
		t.Fatalf("subagent replies should not render as terminal unreads: %q", view)
	}
	if parent, other := strings.Index(view, "parent"), strings.Index(view, "other"); parent < 0 || other < 0 || parent < other {
		t.Fatalf("a subagent unread must not promote its parent: %q", view)
	}
}

func TestAgentListHidesSubagentUnreads(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "helper", Status: "idle", Unread: 4},
		{ID: "worker", Status: "idle", Subagent: true, Unread: 3},
	}
	m.showAgentList = true

	if got := m.unreadMessageCount(); got != 1 {
		t.Fatalf("only one regular unread agent should reach the status UI, got %d", got)
	}
	view := xansi.Strip(m.agentListView())
	if strings.Count(view, "●") != 1 || strings.Contains(view, "● worker") {
		t.Fatalf("only the regular agent unread icon should render: %q", view)
	}
}

func TestAgentListNavigationWrapsAtBothEnds(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "first", Status: "idle", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "middle", Status: "idle", LastActiveAt: "2026-02-01T00:00:00Z"},
		{ID: "last", Status: "idle", LastActiveAt: "2026-01-01T00:00:00Z"},
	}
	m.showAgentList = true

	m.selectedAgent = 2
	down, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
	wrapped := down.(model)
	if wrapped.agents[wrapped.selectedAgent].ID != "first" {
		t.Fatalf("down on the last agent should wrap to the first, got %q", wrapped.agents[wrapped.selectedAgent].ID)
	}

	up, _ := wrapped.Update(tea.KeyMsg{Type: tea.KeyUp})
	back := up.(model)
	if back.agents[back.selectedAgent].ID != "last" {
		t.Fatalf("up on the first agent should wrap to the last, got %q", back.agents[back.selectedAgent].ID)
	}
}

// The read marker is durable server state, so watching a reply arrive and
// leaving the list both have to tell the server — otherwise the agent the user
// just read comes back highlighted after a restart.
func TestWatchedRepliesAndClosingTheListMarkTheAgentRead(t *testing.T) {
	m, writer := recordingModel()
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"

	envelope := protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1", Message: &apiMessage{Role: "assistant", Text: "done"}}
	updated, cmd := m.Update(protocolEnvelopeMsg{envelope})
	watching := updated.(model)
	if watching.markReadAgentID != "" {
		t.Fatalf("the pending read marker should be consumed by the envelope handler: %q", watching.markReadAgentID)
	}
	runCmd(cmd)
	if line := writer.requested("conversation.read"); !strings.Contains(line, `"agent_id":"agent-1"`) {
		t.Fatalf("a watched reply should mark the agent read, requests: %#v", writer.lines)
	}

	// The overlay covers the conversation but does not detach it: the reply
	// lands in the transcript the user is attached to, so it is read.
	listed, writer := recordingModel()
	listed.activeAgentID, listed.displayedAgentID = "agent-1", "agent-1"
	listed.showAgentList = true
	updated, listCmd := listed.Update(protocolEnvelopeMsg{envelope})
	listed = updated.(model)
	runCmd(listCmd)
	if line := writer.requested("conversation.read"); !strings.Contains(line, `"agent_id":"agent-1"`) {
		t.Fatalf("a reply arriving under the agent list should still mark the open conversation read, requests: %#v", writer.lines)
	}
	closing, cmd, ok := listed.handleAgentListKey(tea.KeyMsg{Type: tea.KeyEsc})
	if !ok || closing.showAgentList {
		t.Fatalf("esc should close the agent list: ok=%t open=%t", ok, closing.showAgentList)
	}
	runCmd(cmd)
	if line := writer.requested("conversation.read"); !strings.Contains(line, `"agent_id":"agent-1"`) {
		t.Fatalf("closing the list should mark the open conversation read, requests: %#v", writer.lines)
	}
}

func TestAgentListXDeletesIdleAgentWithoutExposingProcessLifecycle(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{{ID: "live", PID: "#PID<0.1.0>", Status: "idle"}, {ID: "asleep", Status: "inactive"}}
	m.selectedAgent = 0
	m.showAgentList = true

	next, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("x")})
	if !ok || cmd == nil {
		t.Fatal("x on idle agent should issue a delete request")
	}
	if next.status != "Deleting agent…" || next.deleteAgentID != "live" {
		t.Fatalf("delete status/id = %q %q", next.status, next.deleteAgentID)
	}
	runCmd(cmd)
	line := writer.requested("agents.delete")
	if line == "" || !strings.Contains(line, `"agent_id":"live"`) {
		t.Fatalf("expected agents.delete for live idle agent, requests: %#v", writer.lines)
	}
	if writer.requested("agents.close") != "" {
		t.Fatalf("x must not expose process closing: %#v", writer.lines)
	}
}

func TestAgentListXDeletesInactiveAgent(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{{ID: "live", PID: "#PID<0.1.0>", Status: "idle"}, {ID: "asleep", Status: "inactive"}}
	m.selectedAgent = 1
	m.showAgentList = true

	next, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("x")})
	if !ok || cmd == nil {
		t.Fatal("x on inactive agent should issue a delete request")
	}
	if next.status != "Deleting agent…" || next.deleteAgentID != "asleep" {
		t.Fatalf("delete status/id = %q %q", next.status, next.deleteAgentID)
	}
	runCmd(cmd)
	line := writer.requested("agents.delete")
	if line == "" || !strings.Contains(line, `"agent_id":"asleep"`) {
		t.Fatalf("expected agents.delete for asleep, requests: %#v", writer.lines)
	}
	if writer.requested("agents.close") != "" {
		t.Fatalf("inactive agent must not be closed on x: %#v", writer.lines)
	}
}

func TestAgentListXDeletesClosedAgentWithIdleSemanticStatus(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{{ID: "closed", Status: "idle"}}
	m.showAgentList = true

	next, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("x")})
	if !ok || cmd == nil || next.status != "Deleting agent…" {
		t.Fatalf("closed idle agent was not deleted: ok=%t cmd=%v status=%q", ok, cmd != nil, next.status)
	}
	runCmd(cmd)
	if line := writer.requested("agents.delete"); !strings.Contains(line, `"agent_id":"closed"`) {
		t.Fatalf("expected agents.delete for closed agent, requests: %#v", writer.lines)
	}
}

func TestAgentDeleteWaitsForItsOwnResponse(t *testing.T) {
	m, writer := recordingModel()
	m.deleteAgentID = "closed"
	if err := m.backend.request("agents.delete", map[string]string{"agent_id": "closed"}); err != nil {
		t.Fatal(err)
	}
	if err := m.backend.request("models.list", nil); err != nil {
		t.Fatal(err)
	}

	updated, _ := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", ID: "2", Result: json.RawMessage(`{"models":[]}`)}})
	waiting := updated.(model)
	if waiting.deleteAgentID != "closed" {
		t.Fatalf("unrelated response cleared pending deletion: %q", waiting.deleteAgentID)
	}

	updated, cmd := waiting.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", ID: "1", Result: json.RawMessage(`{"ok":true}`)}})
	done := updated.(model)
	if done.deleteAgentID != "" {
		t.Fatalf("delete response left pending id: %q", done.deleteAgentID)
	}
	runCmd(cmd)
	if writer.requested("agents.list") == "" {
		t.Fatalf("delete response did not refresh agent list: %#v", writer.lines)
	}
}

func TestAgentListXRefusesRunningAgent(t *testing.T) {
	m, writer := recordingModel()
	m.agents = []agentSummary{{ID: "busy", Status: "running"}}
	m.selectedAgent = 0
	m.showAgentList = true

	next, cmd, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("x")})
	if !ok || cmd != nil {
		t.Fatalf("x on running agent should not send a request: ok=%t cmd=%v", ok, cmd != nil)
	}
	if next.status != "Stop the run before deleting" || next.deleteAgentID != "" {
		t.Fatalf("running refusal = status %q id %q", next.status, next.deleteAgentID)
	}
	runCmd(cmd)
	if len(writer.lines) != 0 {
		t.Fatalf("running agent must not emit requests: %#v", writer.lines)
	}
}

func TestNewAgentTerminalIgnoresRepeatedNWhileCreating(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.showAgentList = true
	m.activeAgentID = "old"
	m.displayedAgentID = "old"
	m.messages = []message{{role: "Brood", body: "old transcript"}}

	first, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("n")})
	creating := first.(model)
	runCmd(cmd)
	second, cmd := creating.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("n")})
	blocked := second.(model)
	runCmd(cmd)

	requests := 0
	for _, line := range writer.lines {
		if strings.Contains(line, `"method":"agents.create"`) {
			requests++
		}
	}
	if requests != 1 {
		t.Fatalf("agents.create requests = %d, want 1: %#v", requests, writer.lines)
	}
	if blocked.showAgentList || blocked.status != "Connecting…" || len(blocked.messages) != 0 {
		t.Fatalf("new terminal state = list:%t status:%q messages:%#v", blocked.showAgentList, blocked.status, blocked.messages)
	}
}

func TestAgentListShowsConfiguredAgentLimit(t *testing.T) {
	m := testModel()
	m.showAgentList = true
	m.agentLimit, m.liveAgentCount = 100, 100
	view := xansi.Strip(m.agentListView())
	// The banner truncates to the terminal width rather than wrapping.
	if !strings.Contains(view, "Agent limit reached (100/100 active). Set BROOD_MAX_AGENTS") {
		t.Fatalf("agent limit banner missing: %q", view)
	}
}

func TestRelativeTimeBuckets(t *testing.T) {
	now := time.Date(2026, 8, 8, 12, 0, 0, 0, time.UTC)
	cases := []struct {
		iso  string
		want string
	}{
		{"", ""},
		{"not-a-date", ""},
		{"2026-08-08T11:59:30Z", "just now"},
		{"2026-08-08T11:45:00Z", "15m ago"},
		{"2026-08-08T09:00:00Z", "3h ago"},
		{"2026-08-06T12:00:00Z", "2d ago"},
		{"2026-06-08T12:00:00Z", "2mo ago"},
		{"2024-08-08T12:00:00Z", "2y ago"},
	}
	for _, tc := range cases {
		if got := relativeTime(tc.iso, now); got != tc.want {
			t.Fatalf("relativeTime(%q) = %q, want %q", tc.iso, got, tc.want)
		}
	}
}

func TestAgentListShowsRelativeActivityOnTheRight(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "fresh", Name: "fresh", Status: "idle", LastActiveAt: time.Now().UTC().Add(-2 * time.Hour).Format(time.RFC3339Nano)},
		{ID: "busy", Name: "busy", Status: "running", LastActiveAt: time.Now().UTC().Format(time.RFC3339Nano)},
	}
	m.showAgentList = true

	view := xansi.Strip(m.agentListView())
	if !strings.Contains(view, "2h ago") {
		t.Fatalf("idle agent should show relative activity: %q", view)
	}
	if !strings.Contains(view, "now") {
		t.Fatalf("running agent should show now: %q", view)
	}
	// Right column: the activity label should appear after the agent name on the same visual row.
	for _, line := range strings.Split(view, "\n") {
		if strings.Contains(line, "fresh") && strings.Contains(line, "2h ago") {
			if strings.Index(line, "fresh") > strings.Index(line, "2h ago") {
				t.Fatalf("activity should sit to the right of the name: %q", line)
			}
			return
		}
	}
	t.Fatalf("expected a single row with fresh and 2h ago: %q", view)
}

func TestInactiveConversationsSortByDurableLastActivityNewestFirst(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		// This deliberately matches the server's stable ID ordering rather than
		// recency; the archive must not preserve that transport order.
		{ID: "a-old", Status: "inactive", LastActiveAt: "2026-01-01T00:00:00Z"},
		{ID: "z-new", Status: "inactive", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "m-middle", Status: "inactive", LastActiveAt: "2026-02-01T00:00:00Z"},
	}

	entries := m.agentListEntries()
	got := make([]string, 0, len(entries))
	for _, entry := range entries {
		got = append(got, m.agents[entry.index].ID)
	}
	want := []string{"z-new", "m-middle", "a-old"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("inactive list order = %v, want durable activity order %v", got, want)
	}
}

func TestAgentListHidesArchivedAgentsUntilToggled(t *testing.T) {
	m := testModel()
	m.width = 120
	m.agents = []agentSummary{
		{ID: "active", Name: "active", Status: "idle"},
		{ID: "archived", Name: "archived", Status: "inactive", Archived: true},
	}
	m.selectedAgent = 1

	view := xansi.Strip(m.agentListView())
	if strings.Contains(view, "\n    archived\n") || !strings.Contains(view, "a show archived") {
		t.Fatalf("default roster should hide archived agents and advertise the toggle: %q", view)
	}
	if entries := m.agentListEntries(); len(entries) != 1 || m.agents[entries[0].index].ID != "active" {
		t.Fatalf("default roster entries = %#v, want only active", entries)
	}

	next, _, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("a")})
	if !ok || !next.showArchivedAgents || next.agents[next.selectedAgent].ID != "active" {
		t.Fatalf("archive toggle = shown:%t selected:%d", next.showArchivedAgents, next.selectedAgent)
	}
	view = xansi.Strip(next.agentListView())
	if !strings.Contains(view, "\n    archived\n") || !strings.Contains(view, "a hide archived") {
		t.Fatalf("toggled roster should show archived agents and the inverse toggle: %q", view)
	}

	hidden, _, ok := next.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("a")})
	if !ok || hidden.showArchivedAgents || hidden.agents[hidden.selectedAgent].ID != "active" {
		t.Fatalf("hiding archives should clamp selection to a visible agent: shown:%t selected:%d", hidden.showArchivedAgents, hidden.selectedAgent)
	}
}

func TestAgentListAllArchivedExplainsHowToRevealThem(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "archived", Status: "inactive", Archived: true}}

	view := xansi.Strip(m.agentListView())
	if !strings.Contains(view, "No active agents. Press a to show archived agents.") {
		t.Fatalf("all-archived roster should explain the toggle: %q", view)
	}
}

func TestAgentListKeepsVisibleChildrenOfHiddenArchivedParentsSelectable(t *testing.T) {
	m := testModel()
	m.showSubagents = true
	m.agents = []agentSummary{
		{ID: "parent", Name: "parent", Status: "inactive", Archived: true},
		{ID: "child", Name: "child", Status: "idle", Subagent: true, ParentID: "parent"},
	}

	entries := m.agentListEntries()
	if len(entries) != 1 || m.agents[entries[0].index].ID != "child" {
		t.Fatalf("visible child should remain selectable when its archived parent is hidden: %#v", entries)
	}
}

func TestSelectingCachedConversationRendersImmediatelyAndStillRefreshes(t *testing.T) {
	m, writer := recordingModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{{ID: "agent-a", Status: "idle"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(conversationPayload{AgentID: "agent-a", Messages: []apiMessage{{Role: "assistant", Text: "cached transcript"}}})
	m.activeAgentID = "agent-b"
	m.displayedAgentID = "agent-b"
	m.selectedAgent = 0
	m.showAgentList = true

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	selected := updated.(model)
	runCmd(cmd)
	if selected.activeAgentID != "agent-a" || selected.displayedAgentID != "agent-a" || selected.retrieving || selected.loading {
		t.Fatalf("cached switch should render synchronously: active=%q displayed=%q retrieving=%t loading=%t", selected.activeAgentID, selected.displayedAgentID, selected.retrieving, selected.loading)
	}
	if len(selected.messages) != 1 || selected.messages[0].body != "cached transcript" {
		t.Fatalf("cached switch transcript = %#v", selected.messages)
	}
	if view := xansi.Strip(selected.View()); strings.Contains(view, "Retrieving…") {
		t.Fatalf("cached switch should not flash retrieval UI: %q", view)
	}
	if got := writer.requested("conversation.get"); !strings.Contains(got, `"agent_id":"agent-a"`) {
		t.Fatalf("cached switch must still refresh from the server: %q", got)
	}

	payload, _ := json.Marshal(map[string]any{"conversation": conversationPayload{AgentID: "agent-a", Messages: []apiMessage{{Role: "assistant", Text: "fresh transcript"}}}})
	selected.applyProtocol(protocolMessage{Type: "response", Result: payload})
	if len(selected.messages) != 1 || selected.messages[0].body != "fresh transcript" {
		t.Fatalf("refresh should reconcile cached transcript: %#v", selected.messages)
	}
}

func TestDeletingBackgroundAgentPreservesOpenConversationAndMovesCursorToNeighbor(t *testing.T) {
	m := testModel()
	m.activeAgentID = "current"
	m.displayedAgentID = "current"
	m.agents = []agentSummary{
		{ID: "current", Status: "idle"},
		{ID: "remove", Status: "idle"},
		{ID: "next", Status: "idle"},
	}
	m.selectedAgent = 1
	m.prepareDelete("remove")

	m.applyResponse(protocolMessage{Result: json.RawMessage(`{"ok":true}`)}, requestContext{method: "agents.delete", agentID: "remove"})
	if !m.refreshAgentsAfterDelete || !m.deleteFallbackPending {
		t.Fatalf("delete response did not retain its pending roster transition: refresh=%t pending=%t", m.refreshAgentsAfterDelete, m.deleteFallbackPending)
	}

	result, err := json.Marshal(map[string]any{"agents": []agentSummary{
		{ID: "current", Status: "idle"},
		{ID: "next", Status: "idle"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "agents.list"})

	if m.activeAgentID != "current" || m.displayedAgentID != "current" {
		t.Fatalf("background deletion changed the open conversation: active=%q displayed=%q", m.activeAgentID, m.displayedAgentID)
	}
	if got := m.agents[m.selectedAgent].ID; got != "next" {
		t.Fatalf("cursor = %q, want the deleted row's next neighbor", got)
	}
	if m.loadAfterAgentList {
		t.Fatal("preserved current conversation must not reload an unrelated fallback")
	}
}

func TestDeletingCurrentAgentLoadsDeterministicNextNeighbor(t *testing.T) {
	m := testModel()
	m.activeAgentID = "current"
	m.displayedAgentID = "current"
	m.agents = []agentSummary{
		{ID: "before", Status: "idle"},
		{ID: "current", Status: "idle"},
		{ID: "next", Status: "idle"},
	}
	m.selectedAgent = 1
	m.prepareDelete("current")

	m.applyResponse(protocolMessage{Result: json.RawMessage(`{"ok":true}`)}, requestContext{method: "agents.delete", agentID: "current"})
	result, err := json.Marshal(map[string]any{"agents": []agentSummary{
		{ID: "before", Status: "idle"},
		{ID: "next", Status: "idle"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "agents.list"})

	if m.activeAgentID != "next" || m.displayedAgentID != "" {
		t.Fatalf("current deletion fallback = active:%q displayed:%q, want next and a pending snapshot", m.activeAgentID, m.displayedAgentID)
	}
	if got := m.agents[m.selectedAgent].ID; got != "next" {
		t.Fatalf("cursor = %q, want next fallback", got)
	}
	if !m.loadAfterAgentList {
		t.Fatal("current deletion must request the fallback conversation snapshot")
	}
}

// Roster broadcasts arrive constantly while agents run and re-sort the list;
// they must not yank the user's up/down navigation back to the active agent.
func TestRosterRefreshPreservesNavigatedSelection(t *testing.T) {
	m := &model{
		agents:        []agentSummary{{ID: "a"}, {ID: "b"}, {ID: "c"}},
		activeAgentID: "a",
		selectedAgent: 2, // user navigated to "c"
	}
	m.onAgentsUpdated(protocolMessage{Agents: []agentSummary{{ID: "c"}, {ID: "a"}, {ID: "b"}}})
	if got := m.agents[m.selectedAgent].ID; got != "c" {
		t.Fatalf("selection should follow the navigated agent across refreshes, got %q", got)
	}
}

func TestRosterRefreshFallsBackToActiveWhenSelectionVanishes(t *testing.T) {
	m := &model{
		agents:        []agentSummary{{ID: "a"}, {ID: "b"}, {ID: "c"}},
		activeAgentID: "a",
		selectedAgent: 2,
	}
	m.onAgentsUpdated(protocolMessage{Agents: []agentSummary{{ID: "a"}, {ID: "b"}}})
	if got := m.agents[m.selectedAgent].ID; got != "a" {
		t.Fatalf("vanished selection should fall back to the active agent, got %q", got)
	}
}
