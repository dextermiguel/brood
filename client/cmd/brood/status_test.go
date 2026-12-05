package main

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

func TestFormatAgentRuntimeMatchesSharedVocabulary(t *testing.T) {
	if got, want := formatAgentRuntime(1, 2), "1 working · 2 idle"; got != want {
		t.Fatalf("formatAgentRuntime(1, 2) = %q, want %q", got, want)
	}
	if got, want := formatWorkingCount(3), "3 working"; got != want {
		t.Fatalf("formatWorkingCount(3) = %q, want %q", got, want)
	}
}

func TestAgentRuntimeSummaryShowsWorkingAndIdleWithoutATotal(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "active", Status: "running"},
		{ID: "idle-1", Status: "idle"},
		{ID: "idle-2", Status: "idle"},
		{ID: "retired", Status: "inactive"},
	}

	if got, want := m.agentRuntimeSummary(), "1 working · 2 idle"; got != want {
		t.Fatalf("agentRuntimeSummary() = %q, want %q", got, want)
	}
}

func TestRuntimeDetailsReportsContextAndFastMode(t *testing.T) {
	m := testModel()
	m.displayedAgentID = "agent-1"
	m.applyMetadata(conversationPayload{Provider: "codex", Model: "gpt-5.6-luna", ContextLimit: 200_000, InputTokens: 50_000, Effort: "high", ServiceTier: "priority"})

	if got, want := m.topBarData().details(), "codex/gpt-5.6-luna · 50k / 200k · high · fast"; got != want {
		t.Fatalf("topBarData().details() = %q, want %q", got, want)
	}
}

func TestStatusSummaryReportsAgentModelAndContext(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider = "claude_code"
	m.model = "claude-opus-4-8"
	m.permissionMode = "allow_all"
	m.effort = "high"
	m.fastMode = false
	m.contextLimit = 1_000_000
	m.contextUsed = 50_000
	m.contextUsedKnown = true
	m.contextUsedPct = 5
	m.contextUsedPctKnown = true

	want := "agent-1 · claude_code/claude-opus-4-8 · permission allow-all · effort high · fast off · 50k/1000k (5%)"
	if got := m.statusSummary(); got != want {
		t.Fatalf("statusSummary() = %q, want %q", got, want)
	}
}

func TestStatusSummaryWithoutActiveAgentSaysNoAgent(t *testing.T) {
	m := testModel()
	m.activeAgentID = ""

	if got, want := m.statusSummary(), "No active agent"; got != want {
		t.Fatalf("statusSummary() = %q, want %q", got, want)
	}
}

func TestGenerationStatusDropsTheLabelWhileTheReplyStreams(t *testing.T) {
	now := time.Date(2026, 8, 7, 12, 0, 0, 0, time.UTC)
	m := testModel()
	m.loading = true
	m.receiving = true
	m.generationStarted = now.Add(-1500 * time.Millisecond)
	m.incomingChars = 11

	if got, want := m.generationStatus(now), "⠋ · 2s · ↓ 3 tokens"; got != want {
		t.Fatalf("generationStatus() = %q, want %q", got, want)
	}
}

func TestStatusBarSpinnerAnimatesForBackgroundRun(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "open"
	m.agents = []agentSummary{{ID: "open", Status: "idle"}, {ID: "background", Status: "idle"}}

	started, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{
		Type: "event", Event: "run.started", AgentID: "background",
	}})
	if cmd == nil || !started.spinnerTicking {
		t.Fatal("a background run shown in the status bar must start the spinner")
	}

	updated, cmd := started.Update(spinnerTickMsg(time.Now()))
	got := updated.(model)
	if got.spinnerFrame != 1 {
		t.Fatalf("spinnerFrame = %d, want the next frame", got.spinnerFrame)
	}
	if cmd == nil || !got.spinnerTicking {
		t.Fatal("a background run shown in the status bar must keep the spinner ticking")
	}
}

func TestRunningConversationSnapshotStartsTheSpinner(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	m.setConversation(conversationPayload{AgentID: "agent-1", Status: "running"})
	if !m.isGenerating() {
		t.Fatal("a running conversation snapshot should activate the spinner")
	}

	updated, _ := m.Update(spinnerTickMsg(time.Now()))
	if got := updated.(model).spinnerFrame; got != 1 {
		t.Fatalf("spinnerFrame = %d, want the next frame", got)
	}
}

// The ticker never narrates what the agent is doing — it reports coarse
// state: Thinking… while reasoning, Coding… while a tool call is drafted or
// running, and back to Thinking… once the tool settles.
func TestGenerationStatusShowsCoarseStatesNotActivityDetails(t *testing.T) {
	now := time.Date(2026, 8, 7, 12, 0, 0, 0, time.UTC)
	m := testModel()
	m.loading = true
	m.generationStarted = now.Add(-2 * time.Second)

	m.applyProtocol(protocolMessage{Type: "event", Event: "reasoning.delta", Text: "**Tracing the supervisor tree**\n\nLooking at"})
	if got := m.generationStatus(now); !strings.Contains(got, "Thinking…") || strings.Contains(got, "Tracing") {
		t.Fatalf("generationStatus() = %q, want Thinking… without the reasoning headline", got)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "item-1", Code: `{"code":`})
	if got := m.generationStatus(now); !strings.Contains(got, "Coding…") || strings.Contains(got, "elixir_repl") {
		t.Fatalf("generationStatus() = %q, want Coding… without the tool name", got)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1"})
	if got := m.generationStatus(now); !strings.Contains(got, "Coding…") {
		t.Fatalf("generationStatus() = %q, want Coding… while the tool runs", got)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1", Status: "success", Output: "2"})
	if got := m.generationStatus(now); !strings.Contains(got, "Thinking…") {
		t.Fatalf("generationStatus() = %q, want to fall back to Thinking…", got)
	}
}

func TestPermissionClassifierKeepsTheGlobalTickerCoarse(t *testing.T) {
	now := time.Date(2026, 8, 7, 12, 0, 0, 0, time.UTC)
	m := testModel()
	m.loading = true
	m.generationStarted = now.Add(-time.Second)
	m.activeAgentID = "agent-1"

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Code: `{"code":"1 + 1"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1"})

	if got := m.generationStatus(now); !strings.Contains(got, "Coding…") || strings.Contains(got, "permission") || strings.Contains(got, "🕵️‍♂️") {
		t.Fatalf("review ticker = %q, want coarse Coding… state", got)
	}
}

func TestLatestThoughtPicksTheNewestCompleteHeadline(t *testing.T) {
	if got := latestThought("**First idea**\n\ndetail\n\n**Second idea**\n\nmore"); got != "Second idea" {
		t.Fatalf("latestThought() = %q", got)
	}
	if got := latestThought("no headline here, **unfinished"); got != "" {
		t.Fatalf("latestThought() = %q, want empty for incomplete markup", got)
	}
}

func TestFooterShowsContextOnASingleLineInsteadOfKeybindingHints(t *testing.T) {
	m := testModel()
	m.width, m.height = 200, 24
	m.agents = []agentSummary{{ID: "agent-1", Status: "running"}, {ID: "agent-2", Status: "idle", QueueCount: 2}, {ID: "worker", Status: "running", Subagent: true}, {ID: "old", Status: "inactive"}}
	m.displayedAgentID = "agent-1"
	m.applyMetadata(conversationPayload{Model: "gpt-5.6-luna", ContextLimit: 272_000, InputTokens: 7_000, Effort: "medium"})
	m.resize()

	view := xansi.Strip(m.View())
	if !strings.Contains(view, "gpt-5.6-luna") {
		t.Fatalf("composer box missing model: %q", view)
	}
	if !strings.Contains(view, "2.6% · 7k / 272k") {
		t.Fatalf("footer missing token usage: %q", view)
	}
	if strings.Contains(view, "medium · 2.6%") || strings.Contains(view, "7k / 272k · medium") {
		t.Fatalf("effort belongs on the composer box, not the footer: %q", view)
	}
	if !strings.Contains(view, "medium") {
		t.Fatalf("composer box missing effort: %q", view)
	}
	if strings.Contains(view, "normal") {
		t.Fatalf("the default service tier should stay hidden: %q", view)
	}
	if strings.Contains(view, "working ·") || strings.Contains(view, "queued ·") || strings.Contains(view, " idle") {
		t.Fatalf("agent runtime summary leaked into the chrome: %q", view)
	}
	if strings.Contains(view, "Enter send") || strings.Contains(view, "Shift+Enter") {
		t.Fatalf("keybinding hint leaked into footer: %q", view)
	}
	lines := strings.Split(strings.TrimRight(view, "\n"), "\n")
	if last := lines[len(lines)-2]; !strings.HasPrefix(strings.TrimSpace(last), "Agents") {
		t.Fatalf("status bar should sit above the bottom gutter: %q", last)
	}
	if strings.TrimSpace(lines[len(lines)-1]) != "" {
		t.Fatalf("bottom gutter should be a blank row: %q", lines[len(lines)-1])
	}
}

func TestFooterShowsYellowUnreadCountBesideAgentsArrow(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := testModel()
	m.width, m.height = 100, 24
	m.agents = []agentSummary{{ID: "first", Status: "idle", Unread: 1}, {ID: "second", Status: "idle", Unread: 2}}
	m.resize()

	view := m.View()
	plain := xansi.Strip(view)
	if !strings.Contains(plain, "Agents ← · → 2 unread") {
		t.Fatalf("footer = %q, want unread marker beside agents arrow", plain)
	}
	if !strings.Contains(view, "1;38;5;"+attentionColorANSI) {
		t.Fatalf("unread count is not painted in the bold warning amber: %q", view)
	}
	if got, want := fmt.Sprint(agentUnreadStyle.GetForeground()), attentionColor; got != want {
		t.Fatalf("unread count foreground = %q, want the Claude Code amber %q", got, want)
	}
}

func TestFooterUnreadIndicatorAppearsWhenAnotherAgentCompletesAReply(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.activeAgentID, m.displayedAgentID = "open", "open"
	m.agents = []agentSummary{{ID: "open", Status: "idle"}, {ID: "other", Status: "idle"}}
	m.resize()

	m.applyProtocol(protocolMessage{AgentID: "other", Event: "assistant.completed"})
	if plain := xansi.Strip(m.View()); !strings.Contains(plain, "Agents ← · → 1 unread") {
		t.Fatalf("footer should signal a reply completed on another agent: %q", plain)
	}
}

func TestCompletionSkipsArchivedUnread(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "open", "open"
	m.agents = []agentSummary{
		{ID: "open", Status: "idle"},
		{ID: "archived", Status: "inactive", Archived: true},
	}

	m.applyProtocol(protocolMessage{AgentID: "archived", Event: "assistant.completed"})
	if m.agents[1].Unread != 0 {
		t.Fatalf("archived completion created terminal unread: %#v", m.agents[1])
	}
	if got := m.unreadMessageCount(); got != 0 {
		t.Fatalf("archived completion must not inflate the footer, got %d", got)
	}
}

func TestCompletionSkipsTelegramOwnedUnread(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "open", "open"
	m.agents = []agentSummary{
		{ID: "open", Status: "idle"},
		{ID: "channel", Status: "idle", ChannelOwner: "telegram"},
	}

	m.applyProtocol(protocolMessage{AgentID: "channel", Event: "assistant.completed"})
	if m.agents[1].Unread != 0 {
		t.Fatalf("Telegram completion created terminal unread: %#v", m.agents[1])
	}
}

func TestCompletionSkipsSubagentUnread(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "open", "open"
	m.agents = []agentSummary{
		{ID: "open", Status: "idle"},
		{ID: "helper", Status: "idle"},
		{ID: "worker", Status: "idle", Subagent: true},
	}
	m.applyProtocol(protocolMessage{AgentID: "helper", Event: "assistant.completed"})
	m.applyProtocol(protocolMessage{AgentID: "worker", Event: "assistant.completed"})
	if m.agents[1].Unread != 1 || m.agents[2].Unread != 0 {
		t.Fatalf("completion unread counters = %#v", m.agents)
	}
}

func TestFooterHidesUnreadIndicatorForOpenAndSubagentConversations(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.displayedAgentID = "open"
	m.agents = []agentSummary{
		{ID: "open", Status: "idle", Unread: 1},
		{ID: "worker", Status: "idle", Subagent: true, Unread: 1},
	}
	m.resize()

	if plain := xansi.Strip(m.View()); strings.Contains(plain, "1 unread") {
		t.Fatalf("footer should not signal unread messages for open/subagent conversations: %q", plain)
	}
}

func TestFooterTracksBackgroundAgentRunEventsWithoutOpeningTheRoster(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.activeAgentID, m.displayedAgentID = "open", "open"
	m.agents = []agentSummary{{ID: "open", Status: "idle"}, {ID: "lane", Status: "idle"}}
	m.resize()

	m.applyProtocol(protocolMessage{AgentID: "lane", Event: "run.started"})
	if m.agents[1].Status != "running" {
		t.Fatalf("background run should update cached agent status, got %q", m.agents[1].Status)
	}
	if plain := xansi.Strip(m.View()); !strings.Contains(plain, "1 working") {
		t.Fatalf("footer should report the background active lane immediately: %q", plain)
	}

	m.applyProtocol(protocolMessage{AgentID: "lane", Event: "assistant.completed"})
	if m.agents[1].Status != "idle" {
		t.Fatalf("background completion should settle cached agent status, got %q", m.agents[1].Status)
	}
	if plain := xansi.Strip(m.View()); strings.Contains(plain, "1 working") {
		t.Fatalf("footer should clear the settled background run: %q", plain)
	}
}

func TestBackendEOFStopsStaleFleetAnimation(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.loading = false
	m.spinnerTicking = true
	m.agents = []agentSummary{{ID: "background", Status: "running"}}
	m.resize()

	stopped, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{
		Type: "error", Error: "Elixir backend stopped",
	}})
	if !stopped.backendStopped || stopped.spinnerRunning() || cmd == nil {
		t.Fatalf("EOF must latch, stop animation, and schedule reconnect: stopped=%t running=%t cmd=%v", stopped.backendStopped, stopped.spinnerRunning(), cmd != nil)
	}
	if stopped.agents[0].Status == "running" {
		t.Fatalf("EOF left a cached agent advertised as running: %#v", stopped.agents)
	}

	updated, cmd := stopped.Update(spinnerTickMsg(time.Now()))
	settled := updated.(model)
	if settled.spinnerTicking || cmd != nil {
		t.Fatalf("an already queued spinner tick re-armed after EOF: ticking=%t cmd=%v", settled.spinnerTicking, cmd != nil)
	}
	plain := xansi.Strip(settled.View())
	if strings.Contains(plain, "1 working") || !strings.Contains(plain, "BEAM disconnected") {
		t.Fatalf("EOF view advertised stale activity: %q", plain)
	}
}

func TestFooterShowsBEAMDisconnectionInTheStatusLine(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.status = "Elixir backend stopped"
	m.resize()

	view := xansi.Strip(m.View())
	if !strings.Contains(view, "BEAM disconnected") {
		t.Fatalf("a stopped backend must stay visible: %q", view)
	}
}

func TestDisconnectedFooterHidesAllCachedAgentAndRuntimeState(t *testing.T) {
	m := testModel()
	m.width, m.height = 140, 24
	m.backendStopped = true
	m.model = "stale-model"
	m.contextLimit = 272000
	m.goal = "stale goal"
	m.goalStatus = "active"
	m.agents = []agentSummary{{Status: "running", Unread: 3, BackgroundJobCount: 2}}
	m.resize()

	plain := xansi.Strip(m.View())
	if !strings.Contains(plain, "BEAM disconnected · /daemon restart") {
		t.Fatalf("recovery action missing from disconnected footer: %q", plain)
	}
	for _, stale := range []string{"stale-model", "stale goal", "active", "jobs", "unread"} {
		if strings.Contains(plain, stale) {
			t.Fatalf("disconnected footer leaked %q: %q", stale, plain)
		}
	}
}

func TestRetrievalStateAndRuntimeMetadataSplitAcrossFooterAndTopBar(t *testing.T) {
	m := testModel()
	m.model = "gpt-test"
	m.retrieving = true

	if got, _ := m.systemSlot(time.Now()); got != "" {
		t.Fatalf("system slot without an agent = %q, want empty", got)
	}

	m.activeAgentID = "agent-1"
	if got, kind := m.systemSlot(time.Now()); got != "⠋ Retrieving…" || kind != noticeConnection {
		t.Fatalf("system slot while retrieving = %q (kind %d)", got, kind)
	}

	m.retrieving = false
	if got := m.topBarData().details(); got != "" {
		t.Fatalf("runtime details before the agent is displayed = %q, want empty", got)
	}

	m.displayedAgentID = "agent-1"
	if got := m.topBarData().details(); !strings.HasPrefix(got, "gpt-test ·") {
		t.Fatalf("connected runtime details = %q", got)
	}
}
