package main

import (
	"encoding/json"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"strconv"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestEffortCommandSetsValidValues(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.effort = "medium"

	m.model = "gpt-5.6-sol"

	m.composer.SetValue("/effort")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.status != "Effort: medium" {
		t.Fatalf("/effort bare = status %q cmd=%v", got.status, cmd != nil)
	}

	got.composer.SetValue("/effort high")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || got.effort != "high" || got.status != "Effort set to high · remembered for gpt-5.6-sol" {
		t.Fatalf("/effort high = effort=%q status=%q cmd=%v", got.effort, got.status, cmd != nil)
	}

	got.composer.SetValue("/effort bogus")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd != nil || got.effort != "high" || got.status != "Use /effort low, medium, high, xhigh, max, or persistent" {
		t.Fatalf("/effort bogus kept previous effort? effort=%q status=%q cmd=%v", got.effort, got.status, cmd != nil)
	}
}

func TestEffortAppearsInCommandMenu(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/eff")
	matches := m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/effort" {
		t.Fatalf("/eff matches = %#v, want only /effort", matches)
	}
}

func TestCommandMenuSuggestsArgumentsAfterTheCommand(t *testing.T) {
	m := testModel()
	m.effort = "high"

	// Options should appear as soon as the command is complete; users should
	// not need to know that typing a trailing space reveals them.
	m.composer.SetValue("/effort")
	matches := m.commandSuggestions()
	if len(matches) != 5 || matches[0].name != "/effort low" || matches[4].name != "/effort max" {
		t.Fatalf("bare /effort arguments = %#v, want the five levels", matches)
	}

	m.composer.SetValue("/effort ")
	matches = m.commandSuggestions()
	if len(matches) != 5 || matches[0].name != "/effort low" || matches[4].name != "/effort max" {
		t.Fatalf("/effort arguments = %#v, want the five levels", matches)
	}
	if !strings.Contains(matches[2].description, "current") {
		t.Fatalf("current effort should be marked: %#v", matches[2])
	}

	m.composer.SetValue("/effort l")
	if matches = m.commandSuggestions(); len(matches) != 1 || matches[0].name != "/effort low" {
		t.Fatalf("/effort l matches = %#v, want only /effort low", matches)
	}

	m.composer.SetValue("/permission ")
	if matches = m.commandSuggestions(); len(matches) != 3 || matches[0].name != "/permission allow-all" || matches[1].name != "/permission approve" || matches[2].name != "/permission manual" {
		t.Fatalf("/permission arguments = %#v, want the three modes", matches)
	}
}

func TestTabCompletesTheTopCommandSuggestion(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("/eff")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyTab})
	got := updated.(model)
	// Completing a command with arguments appends a space so the options show.
	if got.composer.Value() != "/effort " {
		t.Fatalf("tab completion = %q, want %q", got.composer.Value(), "/effort ")
	}
	got.composer.SetValue("/effort x")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyTab})
	got = updated.(model)
	if got.composer.Value() != "/effort xhigh" {
		t.Fatalf("argument tab completion = %q, want %q", got.composer.Value(), "/effort xhigh")
	}
}

func TestFastCommandPersistsAnExplicitBooleanSetting(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/fast on")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || !got.fastMode || got.status != "Fast Mode on" {
		t.Fatalf("/fast on = fast=%t status=%q cmd=%v", got.fastMode, got.status, cmd != nil)
	}

	got.composer.SetValue("/fast off")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || got.fastMode || got.status != "Fast Mode off" {
		t.Fatalf("/fast off = fast=%t status=%q cmd=%v", got.fastMode, got.status, cmd != nil)
	}
}

func TestBlankFastCommandsPersistTheDefaultWithoutUpdatingAnEmptyAgent(t *testing.T) {
	tests := []struct {
		name      string
		command   string
		initial   bool
		want      bool
		wireValue string
	}{
		{name: "explicit on", command: "/fast on", initial: false, want: true, wireValue: `"fast_mode":true`},
		{name: "toggle off", command: "/fast", initial: true, want: false, wireValue: `"fast_mode":false`},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			m, writer := recordingModel()
			m.loading = false
			m.applyDefaults(defaultsPayload{Provider: "codex", Model: "gpt-5.6-sol", FastMode: test.initial})
			m.composer.SetValue(test.command)

			updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
			got := updated.(model)
			if cmd == nil || got.fastMode != test.want {
				t.Fatalf("%s = fast:%t cmd:%v", test.command, got.fastMode, cmd != nil)
			}
			cmd()

			request := writer.requested("defaults.update")
			if request == "" || !strings.Contains(request, test.wireValue) {
				t.Fatalf("defaults.update request = %q", request)
			}
			if request := writer.requested("agents.update"); request != "" {
				t.Fatalf("blank terminal sent agents.update: %q", request)
			}
		})
	}
}

func TestFastCommandWithAnOpenConversationUpdatesThatAgent(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/fast on")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || !got.fastMode {
		t.Fatalf("active /fast on = fast:%t cmd:%v", got.fastMode, cmd != nil)
	}
	cmd()

	request := writer.requested("agents.update")
	if request == "" || !strings.Contains(request, `"agent_id":"agent-1"`) ||
		!strings.Contains(request, `"fast_mode":true`) {
		t.Fatalf("agents.update request = %q", request)
	}
	if request := writer.requested("defaults.update"); request != "" {
		t.Fatalf("open conversation sent defaults.update: %q", request)
	}
}

func TestPermissionCommandShowsAndPersistsTheSelectedMode(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.permissionMode = "allow_all"
	m.composer.SetValue("/permission")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.status != "Permission mode: allow-all" {
		t.Fatalf("/permission status=%q cmd=%v", got.status, cmd != nil)
	}

	got.composer.SetValue("/permission approve")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || got.permissionMode != "approve" || got.status != "Permission mode set to approve" {
		t.Fatalf("set permission mode=%q status=%q cmd=%v", got.permissionMode, got.status, cmd != nil)
	}
}

func TestPermissionCommandRejectsUnknownModes(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("/permission unrestricted")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || !strings.Contains(got.status, "Use /permission allow-all, approve, or manual") {
		t.Fatalf("invalid permission status=%q cmd=%v", got.status, cmd != nil)
	}
}

func TestStopCancelsOnlyAnActiveRun(t *testing.T) {
	m := testModel()
	m.loading = true
	m.activeAgentID = "agent-1"
	m.generationStarted = time.Now()
	m.composer.SetValue("/stop")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.status != "Stopping…" || got.composer.Value() != "" {
		t.Fatalf("/stop active run = status %q cmd=%v composer=%q", got.status, cmd != nil, got.composer.Value())
	}

	got.loading = false
	got.generationStarted = time.Time{}
	got.composer.SetValue("/stop")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd != nil || got.status != "No active run to stop" {
		t.Fatalf("/stop idle = status %q cmd=%v", got.status, cmd != nil)
	}
}

func TestClearCommandRequestsConversationClear(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/clear")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.status != "Clearing…" || got.composer.Value() != "" {
		t.Fatalf("/clear = status=%q composer=%q cmd=%v", got.status, got.composer.Value(), cmd != nil)
	}
	runCmd(cmd)

	request := writer.requested("conversation.clear")
	if request == "" || !strings.Contains(request, `"agent_id":"agent-1"`) {
		t.Fatalf("conversation.clear request = %q", request)
	}
}

func TestClearCommandRequiresAnOpenConversation(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = ""
	m.composer.SetValue("/clear")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.status != "No conversation to clear" {
		t.Fatalf("blank /clear = status=%q cmd=%v", got.status, cmd != nil)
	}
}

func TestClearAppearsInCommandMenu(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/cle")
	matches := m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/clear" {
		t.Fatalf("/cle matches = %#v, want only /clear", matches)
	}
}

func TestNewCommandRequestsFreshConversation(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("/new")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.loading {
		t.Fatal("new should enter loading state")
	}
	if cmd == nil {
		t.Fatal("new should send a request")
	}
}

func TestArchiveCommandArchivesTheActiveConversation(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.agents = []agentSummary{{ID: "agent-1", Status: "idle"}}
	m.composer.SetValue("/archive")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.status != "Archived" || got.composer.Value() != "" {
		t.Fatalf("/archive = status=%q composer=%q cmd=%v", got.status, got.composer.Value(), cmd != nil)
	}
	if !got.agents[0].Archived {
		t.Fatal("/archive should mark the open agent archived immediately")
	}
	if !got.showAgentList || got.showArchivedAgents {
		t.Fatalf("/archive should open the roster without revealing archives: list=%t archived=%t", got.showAgentList, got.showArchivedAgents)
	}
	runCmd(cmd)

	request := writer.requested("agents.archive")
	if request == "" || !strings.Contains(request, `"agent_id":"agent-1"`) ||
		!strings.Contains(request, `"archived":true`) {
		t.Fatalf("agents.archive request = %q", request)
	}
}

func TestArchiveCommandReturnsToTheAgentList(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "keep"
	m.agents = []agentSummary{
		{ID: "keep", Name: "keep", Status: "idle"},
		{ID: "other", Name: "other", Status: "idle"},
	}
	m.selectAgent("keep")
	m.composer.SetValue("/archive")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || !got.showAgentList || got.showArchivedAgents {
		t.Fatalf("/archive list = shown:%t archived:%t cmd:%v", got.showAgentList, got.showArchivedAgents, cmd != nil)
	}
	if got.selectedAgentID() != "other" {
		t.Fatalf("/archive should highlight a remaining conversation, selected=%q", got.selectedAgentID())
	}
	if got.activeAgentID != "keep" {
		t.Fatalf("open conversation stays until the user picks another, got %q", got.activeAgentID)
	}
	runCmd(cmd)
	if writer.requested("agents.list") == "" {
		t.Fatal("/archive should refresh the roster")
	}
	if writer.requested("agents.archive") == "" {
		t.Fatal("/archive should still persist the archive")
	}
}

func TestArchiveOffRestoresTheActiveConversation(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.agents = []agentSummary{{ID: "agent-1", Status: "idle", Archived: true}}
	m.composer.SetValue("/archive off")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.status != "Restored from archive" || got.agents[0].Archived {
		t.Fatalf("/archive off = status=%q archived=%t cmd=%v", got.status, got.agents[0].Archived, cmd != nil)
	}
	if got.showAgentList {
		t.Fatal("/archive off should stay on the restored conversation")
	}
	cmd()

	request := writer.requested("agents.archive")
	if request == "" || !strings.Contains(request, `"archived":false`) {
		t.Fatalf("agents.archive restore request = %q", request)
	}
}

func TestArchiveCommandRequiresAnOpenConversation(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = ""
	m.composer.SetValue("/archive")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.status != "No conversation to archive" {
		t.Fatalf("blank /archive = status=%q cmd=%v", got.status, cmd != nil)
	}
}

func TestArchiveCommandRejectsUnknownArguments(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/archive maybe")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.status != "Use /archive on or /archive off" {
		t.Fatalf("/archive maybe = status=%q cmd=%v", got.status, cmd != nil)
	}
}

func TestArchiveAppearsInCommandMenu(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/arch")
	matches := m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/archive" {
		t.Fatalf("/arch matches = %#v, want only /archive", matches)
	}

	m.agents = []agentSummary{{ID: "agent-1", Archived: true}}
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/archive")
	matches = m.commandSuggestions()
	if len(matches) != 2 || matches[0].name != "/archive on" || matches[1].name != "/archive off" {
		t.Fatalf("/archive arguments = %#v", matches)
	}
	if !strings.Contains(matches[0].description, "current") {
		t.Fatalf("archived conversation should mark /archive on current: %#v", matches)
	}
}

func TestLeadingSlashReservesSpaceForCommandMenu(t *testing.T) {
	m := testModel()
	m.loading = false
	updated, _ := m.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	m = updated.(model)
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("/")})
	got := updated.(model)
	if !got.showingCommandMenu() {
		t.Fatal("leading slash should show commands")
	}
	if got.commandMenuHeight() != len(commonCommandNames) {
		t.Fatalf("bare / listed %d commands, want the %d common ones", got.commandMenuHeight(), len(commonCommandNames))
	}
	if got.conversation.Height < 1 {
		t.Fatal("transcript must keep at least one row under the short menu")
	}
}

func TestSlashCommandMenuFiltersAndHighlightsTheExecutableCommand(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/mo")

	matches := m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/model" {
		t.Fatalf("/mo matches = %#v, want /model", matches)
	}
	menu := xansi.Strip(m.commandMenu())
	if !strings.Contains(menu, "❯ /model") || strings.Contains(menu, "/goal") {
		t.Fatalf("/mo menu should show model: %q", menu)
	}

	m.composer.SetValue("/goal ship it")
	if matches = m.commandSuggestions(); len(matches) != 1 || matches[0].name != "/goal" {
		t.Fatalf("goal argument matches = %#v, want only /goal", matches)
	}
	if menu = xansi.Strip(m.commandMenu()); !strings.Contains(menu, "❯ /goal") {
		t.Fatalf("goal command should remain highlighted with arguments: %q", menu)
	}

	m.composer.SetValue("/unknown")
	if got := m.commandMenuHeight(); got != 0 || m.commandMenu() != "" {
		t.Fatalf("unknown command menu = %q, height=%d; want empty", m.commandMenu(), got)
	}
}

func TestSendMessageRendersOptimisticallyWithoutDuplicatingDurableEvent(t *testing.T) {
	m := testModel()
	m.width = 80
	m.height = 24
	m.resize()

	updated, _ := m.sendMessage("visible immediately")
	if len(updated.messages) != 1 || updated.messages[0].role != "You" || updated.messages[0].body != "visible immediately" {
		t.Fatalf("optimistic message = %#v", updated.messages)
	}

	updated.onMessageCreated(protocolMessage{
		Message: &apiMessage{Role: "user", Text: "visible immediately"},
	})
	if len(updated.messages) != 1 {
		t.Fatalf("durable event duplicated optimistic message: %#v", updated.messages)
	}
}

func TestResumeAliasesFind(t *testing.T) {
	invoke := func(command string) (model, tea.Cmd) {
		m := testModel()
		m.loading = false
		m.width, m.height = 80, 24
		m.resize()
		m.agents = []agentSummary{{ID: "one", Name: "planner", Status: "idle"}}
		m.composer.SetValue(command)
		updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
		return updated.(model), cmd
	}

	alias, aliasCmd := invoke("/resume")
	canonical, canonicalCmd := invoke("/find")
	if aliasCmd == nil || canonicalCmd == nil {
		t.Fatalf("finder commands should focus their input: alias=%v canonical=%v", aliasCmd != nil, canonicalCmd != nil)
	}
	if !alias.showAgentSearch || !alias.agentSearch.Focused() || alias.composer.Value() != "" {
		t.Fatalf("/resume did not open finder: open=%t focused=%t composer=%q", alias.showAgentSearch, alias.agentSearch.Focused(), alias.composer.Value())
	}
	if alias.showAgentSearch != canonical.showAgentSearch || alias.selectedAgent != canonical.selectedAgent || alias.agentSearch.Value() != canonical.agentSearch.Value() {
		t.Fatalf("/resume differs from /find: alias open=%t selection=%d query=%q; canonical open=%t selection=%d query=%q", alias.showAgentSearch, alias.selectedAgent, alias.agentSearch.Value(), canonical.showAgentSearch, canonical.selectedAgent, canonical.agentSearch.Value())
	}
}

func TestResumeAppearsInCommandMenu(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/res")
	matches := m.commandSuggestions()
	// /restart-terminal shares the /res prefix; /resume must stay first.
	if len(matches) != 2 || matches[0].name != "/resume" || matches[1].name != "/restart-terminal" {
		t.Fatalf("/res matches = %#v, want /resume then /restart-terminal", matches)
	}

	m.composer.SetValue("/resu")
	matches = m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/resume" {
		t.Fatalf("/resu matches = %#v, want only /resume", matches)
	}
}

func TestPermissionAppearsInCommandMenu(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/perm")
	matches := m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/permission" {
		t.Fatalf("/perm matches = %#v, want only /permission", matches)
	}
}

func TestImplementedSlashCommandsAppearInCommandMenu(t *testing.T) {
	parsed, err := parser.ParseFile(token.NewFileSet(), "commands.go", nil, 0)
	if err != nil {
		t.Fatal(err)
	}

	implemented := make(map[string]bool)
	foundDispatcher := false
	for _, declaration := range parsed.Decls {
		function, ok := declaration.(*ast.FuncDecl)
		if !ok || function.Name.Name != "runSlashCommand" {
			continue
		}
		foundDispatcher = true
		ast.Inspect(function.Body, func(node ast.Node) bool {
			literal, ok := node.(*ast.BasicLit)
			if !ok || literal.Kind != token.STRING {
				return true
			}
			value, err := strconv.Unquote(literal.Value)
			if err != nil || value == "/" || !strings.HasPrefix(value, "/") {
				return true
			}
			implemented[strings.Fields(value)[0]] = true
			return true
		})
	}
	if !foundDispatcher {
		t.Fatal("runSlashCommand dispatcher not found")
	}

	visible := make(map[string]bool, len(commandSuggestions))
	for _, suggestion := range commandSuggestions {
		visible[suggestion.name] = true
	}
	for command := range implemented {
		if !visible[command] {
			t.Errorf("implemented slash command %s is missing from commandSuggestions", command)
		}
	}
}

func TestDaemonCommandIsVisibleAndAvailableWhileDisconnected(t *testing.T) {
	m := testModel()
	m.loading = false
	m.backendStopped = true
	m.composer.SetValue("/daemon ")
	matches := m.commandSuggestions()
	if len(matches) != 5 || matches[0].name != "/daemon status" || matches[1].name != "/daemon reconnect" || matches[2].name != "/daemon restart" || matches[3].name != "/daemon update" || matches[4].name != "/daemon stop" {
		t.Fatalf("daemon suggestions = %#v", matches)
	}

	m.composer.SetValue("ordinary message")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	blocked := updated.(model)
	if cmd != nil || blocked.status != "BEAM disconnected · use /daemon restart" {
		t.Fatalf("disconnected submit = status %q cmd=%v", blocked.status, cmd != nil)
	}

	// A unique incomplete prefix accepts the highlighted suggestion on Enter.
	blocked.composer.SetValue("/daemon restar")
	updated, cmd = blocked.Update(tea.KeyMsg{Type: tea.KeyEnter})
	restarting := updated.(model)
	if cmd == nil || restarting.status != "Restarting daemon…" {
		t.Fatalf("prefix accept restart = status %q cmd=%v", restarting.status, cmd != nil)
	}
}

func TestStaleDaemonLifecycleResultDoesNotReplaceNewerConnection(t *testing.T) {
	oldBackend := &backend{connectionID: 7}
	staleBackend := &backend{connectionID: 8}
	current := &backend{connectionID: 9}
	m := testModel()
	m.backend = current
	m.connectionGen = 3
	staleBackend.stdin = &recordingWriter{}

	next, cmd := m.handleDaemonLifecycle(daemonLifecycleMsg{
		action: "restart", backend: staleBackend, generation: 2,
	})
	if cmd != nil || next.backend != current {
		t.Fatalf("stale lifecycle replaced backend: %p cmd=%v", next.backend, cmd != nil)
	}
	if staleBackend == current {
		t.Fatal("stale backend pointer aliased the current connection")
	}

	applied, cmd := next.handleDaemonLifecycle(daemonLifecycleMsg{
		action: "restart", backend: oldBackend, generation: 3,
	})
	if cmd == nil || applied.backend != oldBackend {
		t.Fatalf("matching generation must install: backend=%p cmd=%v", applied.backend, cmd != nil)
	}
}

func TestDaemonReconnectReplacesBackendAndIgnoresLateOldEOF(t *testing.T) {
	oldBackend := &backend{connectionID: 41}
	newBackend := &backend{connectionID: 42, messages: make(chan protocolMessage), stdin: &recordingWriter{}}
	m := testModel()
	m.backend = oldBackend
	m.backendStopped = true
	m.loading = false

	reconnected, cmd := m.handleDaemonLifecycle(daemonLifecycleMsg{action: "restart", backend: newBackend})
	if cmd == nil || reconnected.backend != newBackend || reconnected.backendStopped {
		t.Fatalf("reconnect = backend %p stopped=%t cmd=%v", reconnected.backend, reconnected.backendStopped, cmd != nil)
	}

	stale, staleCmd := reconnected.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{
		sourceID: oldBackend.connectionID, Type: "error", Event: "backend.exited", Error: "old socket closed",
	}})
	if staleCmd != nil || stale.backendStopped || stale.status != "Reconnecting…" {
		t.Fatalf("old EOF disturbed replacement: stopped=%t status=%q cmd=%v", stale.backendStopped, stale.status, staleCmd != nil)
	}
}

func TestBackendDisconnectSchedulesAutomaticReconnect(t *testing.T) {
	m := testModel()
	m.backend = &backend{connectionID: 81}
	m.loading = true

	disconnected, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{
		sourceID: 81, Type: "error", Event: "backend.exited", Error: "socket closed",
	}})
	if !disconnected.backendStopped || cmd == nil || disconnected.status != "BEAM disconnected · reconnecting…" {
		t.Fatalf("disconnect = stopped=%t status=%q cmd=%v", disconnected.backendStopped, disconnected.status, cmd != nil)
	}

	retrying, retryCmd := disconnected.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", err: fmt.Errorf("not ready")})
	if retryCmd == nil || retrying.reconnectAttempts != 1 || retrying.status != "BEAM disconnected · reconnecting (attempt 1)…" {
		t.Fatalf("retry = attempts=%d status=%q cmd=%v", retrying.reconnectAttempts, retrying.status, retryCmd != nil)
	}

	// Reconnecting and immediately disconnecting before any healthy protocol
	// envelope arrives must keep advancing reconnectAttempts for backoff.
	reconnected, _ := retrying.handleDaemonLifecycle(daemonLifecycleMsg{action: "reconnect", automatic: true, backend: &backend{connectionID: 82}})
	flapped, flapCmd := reconnected.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{
		sourceID: 82, Type: "error", Event: "backend.exited", Error: "read limit exceeded",
	}})
	if flapCmd == nil || flapped.reconnectAttempts != 2 || flapped.status != "BEAM disconnected · reconnecting (attempt 2)…" {
		t.Fatalf("flap = attempts=%d status=%q cmd=%v", flapped.reconnectAttempts, flapped.status, flapCmd != nil)
	}

	if reconnectBackoff(0) != time.Second || reconnectBackoff(2) != 4*time.Second || reconnectBackoff(10) != 15*time.Second {
		t.Fatalf("unexpected backoff schedule: %v %v %v", reconnectBackoff(0), reconnectBackoff(2), reconnectBackoff(10))
	}
}

func TestDaemonReconnectCommandIsAvailableWhileDisconnected(t *testing.T) {
	m := testModel()
	m.loading = false
	m.backendStopped = true
	m.composer.SetValue("/daemon reconnect")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	reconnecting := updated.(model)
	if cmd == nil || reconnecting.status != "Reconnecting to daemon…" {
		t.Fatalf("reconnect command = status %q cmd=%v", reconnecting.status, cmd != nil)
	}
}

// Channel-owned conversations (e.g. Telegram) still accept a terminal send:
// the owning channel is mirrored the reply via its own event subscription,
// so a terminal reply is an additional surface rather than a fork.
func TestChannelOwnedConversationAcceptsSend(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 100, 30
	m.agents = []agentSummary{{ID: "chan-1", Status: "idle", ChannelOwner: "telegram"}}
	m.activeAgentID = "chan-1"

	next, cmd := m.handleSubmit("hello")
	if cmd == nil {
		t.Fatalf("send to channel-owned agent produced no command")
	}
	if len(next.messages) != 1 || next.messages[0].body != "hello" {
		t.Fatalf("send did not render optimistically: %#v", next.messages)
	}
}

// /copy surfaces the last assistant response length in the status bar and
// reports the empty-transcript case instead of copying nothing.
func TestCopyCommand(t *testing.T) {
	m := testModel()
	m.loading = false

	m.composer.SetValue("/copy")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.status != "No response to copy" {
		t.Fatalf("empty /copy status = %q", got.status)
	}

	got.messages = []message{
		{role: "user", body: "hi"},
		{role: "assistant", body: "hello there"},
	}
	got.composer.SetValue("/copy")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.status != "Copied 11 characters" {
		t.Fatalf("/copy status = %q", got.status)
	}
}

func TestEnterAcceptsHighlightedCommandPrefix(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/mo")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.showModelList {
		t.Fatalf("Enter on /mo should accept /model and open the picker; status=%q composer=%q cmd=%v", got.status, got.composer.Value(), cmd != nil)
	}
	if got.composer.Value() != "" {
		t.Fatalf("accepted command should clear the composer, got %q", got.composer.Value())
	}
}

func TestEnterAcceptsHighlightedArgumentPrefix(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.effort = "medium"
	m.model = "gpt-5.6-sol"
	m.composer.SetValue("/effort x")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.effort != "xhigh" {
		t.Fatalf("Enter on /effort x = effort=%q status=%q cmd=%v", got.effort, got.status, cmd != nil)
	}
}

func TestEnterOnBareCommandWithArgsRunsBareCommand(t *testing.T) {
	m := testModel()
	m.loading = false
	m.effort = "high"
	m.composer.SetValue("/effort")

	// Argument suggestions are visible, but Enter must not auto-pick "/effort low".
	if matches := m.commandSuggestions(); len(matches) != 5 || matches[0].name != "/effort low" {
		t.Fatalf("precondition: argument menu = %#v", matches)
	}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.effort != "high" || got.status != "Effort: high" {
		t.Fatalf("bare /effort = effort=%q status=%q cmd=%v", got.effort, got.status, cmd != nil)
	}
}

func TestUnknownSlashCommandIsNotSentToAgent(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/not-a-real-command")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil {
		t.Fatal("unknown slash command must not dispatch a backend request")
	}
	if got.status != "Unknown command" {
		t.Fatalf("status = %q, want Unknown command", got.status)
	}
	if len(got.messages) != 0 {
		t.Fatalf("unknown slash leaked into transcript: %#v", got.messages)
	}
	if got.composer.Value() != "/not-a-real-command" {
		t.Fatalf("draft should be kept for editing, got %q", got.composer.Value())
	}
}

func TestCommandMenuArrowsMoveHighlightAndEnterRunsSelection(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.effort = "medium"
	m.model = "gpt-5.6-sol"
	m.composer.SetValue("/effort ")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
	got := updated.(model)
	if got.commandSelected != 1 {
		t.Fatalf("down = selected %d, want 1", got.commandSelected)
	}
	menu := xansi.Strip(got.commandMenu())
	if !strings.Contains(menu, "❯ /effort medium") {
		t.Fatalf("menu should highlight medium: %q", menu)
	}

	updated, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || got.effort != "medium" || !strings.Contains(got.status, "Effort set to medium") {
		t.Fatalf("Enter on highlighted medium = effort=%q status=%q cmd=%v", got.effort, got.status, cmd != nil)
	}
}

func TestTabCompletesHighlightedNotOnlyFirst(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("/effort ")
	m.commandSelected = 2 // /effort high

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyTab})
	got := updated.(model)
	if got.composer.Value() != "/effort high" {
		t.Fatalf("tab on selected = %q, want /effort high", got.composer.Value())
	}
}

func TestBareSlashShowsCommonCommandsAndTypingRevealsTheRest(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/")
	matches := m.commandSuggestions()
	if len(matches) != len(commonCommandNames) {
		t.Fatalf("bare / = %#v, want common list", namesOf(matches))
	}
	for i, name := range commonCommandNames {
		if matches[i].name != name {
			t.Fatalf("common[%d] = %s, want %s", i, matches[i].name, name)
		}
	}

	m.composer.SetValue("/d")
	matches = m.commandSuggestions()
	got := namesOf(matches)
	if !containsName(got, "/daemon") || !containsName(got, "/delete") {
		t.Fatalf("/d should reveal hidden commands, got %v", got)
	}
	if containsName(got, "/new") {
		t.Fatalf("/d should not still list /new: %v", got)
	}
}

func namesOf(matches []commandSuggestion) []string {
	out := make([]string, len(matches))
	for i, suggestion := range matches {
		out[i] = suggestion.name
	}
	return out
}

func containsName(names []string, want string) bool {
	for _, name := range names {
		if name == want {
			return true
		}
	}
	return false
}

func TestEscDismissesSlashMenuWhenIdle(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("/mod")
	next, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEsc})
	if !consumed {
		t.Fatal("esc should dismiss the slash menu")
	}
	if next.composer.Value() != "" || next.showingCommandMenu() {
		t.Fatalf("esc left composer=%q menu=%t", next.composer.Value(), next.showingCommandMenu())
	}
}

func TestEscDismissesSlashMenuWithoutStoppingARun(t *testing.T) {
	m, writer := recordingModel()
	m.loading = true
	m.generationStarted = time.Now()
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/mod")

	next, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEsc})
	runCmd(cmd)
	if !consumed {
		t.Fatal("esc should dismiss the slash menu during a run")
	}
	if next.composer.Value() != "" || next.showingCommandMenu() {
		t.Fatalf("esc left composer=%q menu=%t", next.composer.Value(), next.showingCommandMenu())
	}
	if !next.isGenerating() {
		t.Fatal("dismissing the slash menu must leave the run live")
	}
	if strings.Contains(next.status, "Stopping") {
		t.Fatalf("esc on the slash menu cancelled the run: status=%q", next.status)
	}
	if got := writer.requested("conversation.cancel"); got != "" {
		t.Fatalf("esc on the slash menu sent cancel: %s", got)
	}
}

func TestEscStillStopsARunWhenComposerIsNotASlashMenu(t *testing.T) {
	m, writer := recordingModel()
	m.loading = true
	m.generationStarted = time.Now()
	m.activeAgentID = "agent-1"
	m.composer.SetValue("keep going")

	next, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEsc})
	runCmd(cmd)
	if !consumed {
		t.Fatal("esc during a run should be consumed")
	}
	if next.composer.Value() != "keep going" {
		t.Fatalf("esc cancelled the draft, want it left alone, got %q", next.composer.Value())
	}
	if !strings.Contains(next.status, "Stopping") {
		t.Fatalf("esc during a run should cancel, status=%q", next.status)
	}
	if got := writer.requested("conversation.cancel"); got == "" {
		t.Fatal("esc during a run should request conversation.cancel")
	}
}

func TestCtrlCClearsComposerInsteadOfQuitting(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("/help")
	next, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlC})
	if !consumed {
		t.Fatal("ctrl+c should clear the composer")
	}
	if cmd != nil {
		if _, ok := cmd().(tea.QuitMsg); ok {
			t.Fatal("ctrl+c with a draft must not quit the terminal")
		}
	}
	if next.composer.Value() != "" || next.showingCommandMenu() {
		t.Fatalf("ctrl+c left composer=%q menu=%t", next.composer.Value(), next.showingCommandMenu())
	}
}

func TestCtrlCOnEmptyComposerQuits(t *testing.T) {
	m := testModel()
	m.loading = false
	_, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlC})
	if !consumed {
		t.Fatal("ctrl+c on an empty composer should quit")
	}
	if cmd == nil {
		t.Fatal("ctrl+c on an empty composer should return tea.Quit")
	}
	if _, ok := cmd().(tea.QuitMsg); !ok {
		t.Fatal("ctrl+c on an empty composer should return tea.Quit")
	}
}

func TestExitCommandQuits(t *testing.T) {
	m := testModel()
	m.loading = false
	next, cmd, ok := m.runSlashCommand("/exit")
	if !ok {
		t.Fatal("/exit should be handled as a command")
	}
	if cmd == nil {
		t.Fatal("/exit should return tea.Quit")
	}
	if _, quit := cmd().(tea.QuitMsg); !quit {
		t.Fatal("/exit should return tea.Quit")
	}
	_ = next
}

func TestLimitCommandSetsAndClearsPerModelWindow(t *testing.T) {
	writer := &recordingWriter{}
	m := testModel()
	m.backend.stdin = writer
	m.loading = false
	m.activeAgentID = "agent-1"
	m.model = "grok-4.6"
	m.contextLimit = 500000

	m.composer.SetValue("/limit")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || !strings.Contains(got.status, "500k") {
		t.Fatalf("/limit bare = status %q cmd=%v", got.status, cmd != nil)
	}

	got.composer.SetValue("/limit 200k")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || got.contextLimit != 200000 || !strings.Contains(got.status, "200k") {
		t.Fatalf("/limit 200k = limit=%d status=%q cmd=%v", got.contextLimit, got.status, cmd != nil)
	}
	cmd()
	request := writer.requested("agents.update")
	if request == "" || !strings.Contains(request, `"context_limit":200000`) {
		t.Fatalf("agents.update request = %q", request)
	}

	got.composer.SetValue("/limit bogus")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd != nil || got.contextLimit != 200000 || !strings.Contains(got.status, "Use /limit") {
		t.Fatalf("/limit bogus = limit=%d status=%q cmd=%v", got.contextLimit, got.status, cmd != nil)
	}

	writer.lines = nil
	got.composer.SetValue("/limit default")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || !strings.Contains(got.status, "catalog") {
		t.Fatalf("/limit default = status %q cmd=%v", got.status, cmd != nil)
	}
	cmd()
	request = writer.requested("agents.update")
	if request == "" || !strings.Contains(request, `"context_limit":null`) {
		t.Fatalf("clear request = %q", request)
	}
}

func TestLimitCommandRewritesSiblingCacheForSameModel(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-a"
	m.provider, m.model = "xai", "grok-4.6"
	m.defaultProvider, m.defaultModel = "xai", "grok-4.6"
	m.defaultContextLimit = 0
	m.contextLimit = 500000
	m.conversationCache = map[string]conversationPayload{
		"agent-a": {AgentID: "agent-a", Provider: "xai", Model: "grok-4.6", ContextLimit: 500000},
		"agent-b": {AgentID: "agent-b", Provider: "xai", Model: "grok-4.6", ContextLimit: 500000},
		"other":   {AgentID: "other", Provider: "anthropic", Model: "claude-opus-4-6", ContextLimit: 1000000},
	}

	m.composer.SetValue("/limit 200k")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.contextLimit != 200000 || got.defaultContextLimit != 200000 {
		t.Fatalf("limit=%d default=%d cmd=%v", got.contextLimit, got.defaultContextLimit, cmd != nil)
	}
	if got.conversationCache["agent-b"].ContextLimit != 200000 {
		t.Fatalf("sibling cache = %+v, want the same 200k window", got.conversationCache["agent-b"])
	}
	if got.conversationCache["other"].ContextLimit != 1000000 {
		t.Fatalf("other-model cache = %+v, must stay put", got.conversationCache["other"])
	}
}

func TestAutoCompactCommandSetsGlobalRatio(t *testing.T) {
	writer := &recordingWriter{}
	m := testModel()
	m.backend.stdin = writer
	m.loading = false
	m.defaultCompactRatio = 0.9

	m.composer.SetValue("/auto-compact")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil || got.status != "Auto-compact at 90%" {
		t.Fatalf("/auto-compact bare = status %q cmd=%v", got.status, cmd != nil)
	}

	got.composer.SetValue("/auto-compact 80")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || compactPercent(got.defaultCompactRatio) != 80 {
		t.Fatalf("/auto-compact 80 = ratio=%v status=%q", got.defaultCompactRatio, got.status)
	}
	cmd()
	request := writer.requested("defaults.update")
	if request == "" || !strings.Contains(request, `"compact_ratio":0.8`) {
		t.Fatalf("defaults.update request = %q", request)
	}

	got.composer.SetValue("/auto-compact default")
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if cmd == nil || got.defaultCompactRatio != 0.9 || !strings.Contains(got.status, "90%") {
		t.Fatalf("/auto-compact default = ratio=%v status=%q", got.defaultCompactRatio, got.status)
	}
}

func TestParseContextLimitAndCompactRatio(t *testing.T) {
	limit, clear, err := parseContextLimit("1.05m")
	if err != nil || clear || limit != 1_050_000 {
		t.Fatalf("1.05m = %d clear=%t err=%v", limit, clear, err)
	}
	_, clear, err = parseContextLimit("catalog")
	if err != nil || !clear {
		t.Fatalf("catalog clear=%t err=%v", clear, err)
	}
	if _, _, err = parseContextLimit("100"); err == nil {
		t.Fatal("100 tokens should be rejected")
	}
	ratio, clear, err := parseCompactRatio("80%")
	if err != nil || clear || compactPercent(ratio) != 80 {
		t.Fatalf("80%% = %v clear=%t err=%v", ratio, clear, err)
	}
	if _, _, err = parseCompactRatio("20"); err == nil {
		t.Fatal("20% should be rejected")
	}
}

func TestLimitCommandRefreshesContextBar(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.provider, m.model = "xai", "grok-4.6"
	m.contextLimit = 500_000
	m.inputTokens = 50_000

	before := formatContextUsage(m.inputTokens, m.contextLimit)
	if before != "50k / 500k" {
		t.Fatalf("before = %q", before)
	}

	m.composer.SetValue("/limit 200k")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.contextLimit != 200_000 {
		t.Fatalf("contextLimit = %d", got.contextLimit)
	}
	if usage := formatContextUsage(got.inputTokens, got.contextLimit); usage != "50k / 200k" {
		t.Fatalf("bar after /limit = %q", usage)
	}

	got.composer.SetValue("/limit default")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.contextLimit != 500_000 {
		t.Fatalf("catalog restore = %d", got.contextLimit)
	}
}

func TestAgentsUpdateResponseRefreshesContextBar(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.displayedAgentID = "agent-1"
	m.provider, m.model = "xai", "grok-4.6"
	m.contextLimit = 500_000
	m.inputTokens = 50_000
	m.applyResponse(protocolMessage{
		Type:   "response",
		Result: json.RawMessage(`{"agent":{"id":"agent-1","provider":"xai","model":"grok-4.6","context_limit":128000}}`),
	}, requestContext{method: "agents.update"})
	if m.contextLimit != 128_000 {
		t.Fatalf("contextLimit after agents.update = %d", m.contextLimit)
	}
	if usage := formatContextUsage(m.inputTokens, m.contextLimit); usage != "50k / 128k" {
		t.Fatalf("bar after agents.update = %q", usage)
	}
}

func TestWorktreeSuggestionsIncludePullRequestNumber(t *testing.T) {
	m := testModel()
	m.worktrees = []worktreeInfo{
		{Path: "/tmp/main", Branch: "main", Primary: true},
		{Path: "/tmp/wt", Branch: "feat/foo", Primary: false, PR: &pullRequestInfo{Number: 3556}},
	}
	m.composer.SetValue("/worktree")
	matches := m.commandSuggestions()
	found := false
	for _, match := range matches {
		if match.name == "/worktree feat/foo" {
			found = true
			if !strings.Contains(match.description, "#3556") {
				t.Fatalf("suggestion = %#v, want PR number", match)
			}
		}
	}
	if !found {
		t.Fatalf("missing feat/foo suggestion: %#v", matches)
	}
}

func TestSlashCommandsAppendSystemReceipts(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"

	m.composer.SetValue("/effort high")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)

	if len(got.messages) == 0 {
		t.Fatal("expected system receipt message in transcript, got none")
	}
	last := got.messages[len(got.messages)-1]
	if last.role != "System" || !strings.Contains(last.body, "Effort set to high") {
		t.Fatalf("last message = %#v, want System effort receipt", last)
	}

	got.composer.SetValue("/fast on")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	last = got.messages[len(got.messages)-1]
	if last.role != "System" || !strings.Contains(last.body, "Fast Mode on") {
		t.Fatalf("last message = %#v, want System fast mode receipt", last)
	}
}

func TestPersistentCommandSuggestionsAndToggleFlow(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-p"
	m.provider = "codex"
	m.model = "gpt-6.2-sol"
	m.effort = "high"
	m.modelAvailability = map[string]modelStatus{
		modelKey("codex", "gpt-6.2-sol"): {
			Provider:      "codex",
			Model:         "gpt-6.2-sol",
			Available:     true,
			EffortLevels:  []string{"low", "medium", "high", "persistent"},
			DefaultEffort: "medium",
		},
		modelKey("codex", "gpt-6.2-luna"): {
			Provider:      "codex",
			Model:         "gpt-6.2-luna",
			Available:     true,
			EffortLevels:  []string{"low", "medium"},
			DefaultEffort: "medium",
		},
	}

	// Eligible model suggests /effort persistent
	eligible := m.argumentSuggestions("/effort")
	found := false
	for _, s := range eligible {
		if s.name == "/effort persistent" {
			found = true
		}
	}
	if !found {
		t.Fatalf("expected /effort persistent suggestion for eligible model, got %+v", eligible)
	}

	// Unsupported model hides /effort persistent and rejects locally
	m.model = "gpt-6.2-luna"
	for _, s := range m.argumentSuggestions("/effort") {
		if s.name == "/effort persistent" {
			t.Fatalf("unexpected /effort persistent suggestion for unsupported model")
		}
	}
	got, cmd, ok := m.runSlashCommand("/persistent")
	if !ok || cmd != nil || !strings.Contains(got.status, "not supported") {
		t.Fatalf("expected local rejection on unsupported model, ok=%t cmd=%v status=%q", ok, cmd != nil, got.status)
	}

	// Switch back to eligible model and enable via /persistent: defers optimistic update
	m.model = "gpt-6.2-sol"
	m.backend = &backend{pending: map[string]requestContext{}}
	got, cmd, ok = m.runSlashCommand("/persistent")
	if !ok || cmd == nil {
		t.Fatalf("expected /persistent to dispatch agents.update")
	}
	if got.effort != "high" {
		t.Fatalf("expected effort to remain %q until server ack, got %q", "high", got.effort)
	}
	if got.pendingPersistent == nil || got.pendingPersistent.previousEffort != "high" {
		t.Fatalf("expected pendingPersistent capturing high, got %+v", got.pendingPersistent)
	}
	enableReqID := got.pendingPersistent.requestID
	if enableReqID == "" {
		t.Fatalf("expected submitPersistentTransition to reserve a non-empty requestID")
	}

	// Duplicate toggle while pending is guarded
	got2, cmd2, _ := got.runSlashCommand("/persistent")
	if cmd2 != nil || !strings.Contains(got2.status, "already in progress") {
		t.Fatalf("expected duplicate toggle guard, cmd=%v status=%q", cmd2 != nil, got2.status)
	}

	// Deliver server ack using the exact generated requestID (no manual injection)
	got.backend.pending[enableReqID] = requestContext{method: "agents.update"}
	got.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     enableReqID,
		Result: json.RawMessage(`{"agent":{"id":"agent-p","provider":"codex","model":"gpt-6.2-sol","effort":"persistent"}}`),
	})
	if got.effort != "persistent" || got.pendingPersistent != nil {
		t.Fatalf("expected authoritative persistent effort after ack, effort=%q pending=%+v", got.effort, got.pendingPersistent)
	}
	lastMsg := got.messages[len(got.messages)-1]
	if lastMsg.role != "System" || !strings.Contains(lastMsg.body, "Persistent mode enabled") {
		t.Fatalf("expected persistent enabled receipt, got %#v", lastMsg)
	}

	// Toggle off restores saved ordinary effort "high" with a fresh reserved requestID
	got, cmd, ok = got.runSlashCommand("/persistent")
	if !ok || cmd == nil || got.pendingPersistent == nil || got.pendingPersistent.targetEffort != "high" {
		t.Fatalf("expected restore to high, ok=%t cmd=%v pending=%+v", ok, cmd != nil, got.pendingPersistent)
	}
	disableReqID := got.pendingPersistent.requestID
	if disableReqID == "" || disableReqID == enableReqID {
		t.Fatalf("expected distinct non-empty disable requestID, enable=%q disable=%q", enableReqID, disableReqID)
	}
	got.backend.pending[disableReqID] = requestContext{method: "agents.update"}
	got.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     disableReqID,
		Result: json.RawMessage(`{"agent":{"id":"agent-p","provider":"codex","model":"gpt-6.2-sol","effort":"high"}}`),
	})
	if got.effort != "high" || got.pendingPersistent != nil {
		t.Fatalf("expected clean round trip back to high, effort=%q pending=%+v", got.effort, got.pendingPersistent)
	}

	// Fallback restoration when no saved ordinary effort exists uses advertised DefaultEffort
	mFallback := testModel()
	mFallback.activeAgentID = "agent-f"
	mFallback.provider = "codex"
	mFallback.model = "gpt-6.2-sol"
	mFallback.effort = "persistent"
	mFallback.modelAvailability = map[string]modelStatus{
		modelKey("codex", "gpt-6.2-sol"): {
			Provider:      "codex",
			Model:         "gpt-6.2-sol",
			EffortLevels:  []string{"low", "medium", "high", "persistent"},
			DefaultEffort: "low",
		},
	}
	fb, fbCmd, _ := mFallback.runSlashCommand("/persistent")
	if fbCmd == nil || fb.pendingPersistent == nil || fb.pendingPersistent.targetEffort != "low" {
		t.Fatalf("expected DefaultEffort fallback low, got %+v", fb.pendingPersistent)
	}

	// Always allows turning persistent OFF even when catalog is unavailable
	mFallback.modelAvailability = nil
	fb2, fbCmd2, _ := mFallback.runSlashCommand("/persistent")
	if fbCmd2 == nil || fb2.pendingPersistent == nil || fb2.pendingPersistent.targetEffort != "medium" {
		t.Fatalf("expected medium fallback when catalog unavailable, got %+v", fb2.pendingPersistent)
	}
}
