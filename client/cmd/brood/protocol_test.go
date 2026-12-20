package main

import (
	"encoding/json"
	tea "github.com/charmbracelet/bubbletea"
	"path/filepath"
	"strings"
	"testing"
	"time"

	xansi "github.com/charmbracelet/x/ansi"
)

func TestLastAgentPreferenceRoundTrips(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nested", "last-agent")
	saveLastAgent(path, "agent-42")
	if got := loadLastAgent(path); got != "agent-42" {
		t.Fatalf("loadLastAgent() = %q, want agent-42", got)
	}
}

func TestConversationResponseRendersServerMessages(t *testing.T) {
	m := testModel()
	m.width = 80
	m.height = 24
	m.resize()
	payload, _ := json.Marshal(map[string]any{"conversation": conversationPayload{Model: "gpt-5.6-luna", Messages: []apiMessage{{Role: "user", Text: "Hello"}, {Role: "assistant", Text: "Hi"}}}})
	updated, _ := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", Result: payload}})
	got := updated.(model)
	if got.loading {
		t.Fatal("successful response should finish loading")
	}
	if len(got.messages) != 2 || got.messages[1].body != "Hi" {
		t.Fatalf("messages = %#v", got.messages)
	}
}

func TestAgentUpdatedSynchronizesUnreadAcrossTerminalSessions(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "agent-1", Name: "worker", Unread: 3}}

	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "agent.updated",
		AgentID: "agent-1",
		Agent:   &agentSummary{ID: "agent-1", Name: "worker", Unread: 0},
	})

	if got := m.agents[0].Unread; got != 0 {
		t.Fatalf("unread = %d, want shared read marker", got)
	}
}

func TestQueuedInboxMessagesAreProminentInTheActivityBar(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    "agent-1",
		QueueCount: 2,
		Message:    &apiMessage{Role: "user", Text: "[from: planner]\n\nfocus on tests"},
	})
	if got := m.queuedMessages; got != 2 {
		t.Fatalf("queuedMessages = %d, want 2", got)
	}
	if view := xansi.Strip(m.View()); !strings.Contains(view, "#1 planner · focus on tests") || !strings.Contains(view, "queued") || !strings.Contains(view, "enter steer · ↑ recall") {
		t.Fatalf("numbered queue list missing: %q", view)
	}

	m.applyProtocol(protocolMessage{
		Type: "event", Event: "inbox.queued", AgentID: "agent-2", QueueCount: 1,
		Message: &apiMessage{Role: "user", Text: "other agent queue"},
	})
	if view := xansi.Strip(m.View()); strings.Contains(view, "other agent queue") {
		t.Fatalf("queued message leaked from another conversation: %q", view)
	}
	m.applyProtocol(protocolMessage{
		Type: "event", Event: "inbox.queued", AgentID: "agent-1", QueueCount: 2,
		Message: &apiMessage{Role: "user", Text: "local queued message"},
	})
	if view := xansi.Strip(m.View()); !strings.Contains(view, "local queued message") {
		t.Fatalf("queued local message contents missing: %q", view)
	}
	if view := xansi.Strip(m.View()); !strings.Contains(view, "#1 planner · focus on tests") ||
		!strings.Contains(view, "#2 local queued message") || !strings.Contains(view, "queued") || !strings.Contains(view, "enter steer · ↑ recall") {
		t.Fatalf("numbered queue and action footer missing: %q", view)
	}
	if view := xansi.Strip(m.View()); strings.Contains(view, "⌛") || strings.Contains(view, "Queued from") {
		t.Fatalf("queue should not use emoji badges or repeated labels: %q", view)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "inbox.drained", AgentID: "agent-1"})
	if m.queuedMessages != 0 {
		t.Fatalf("queuedMessages = %d, want cleared after drain", m.queuedMessages)
	}
}

// The daemon committing a queued submit is visible as message.created. The
// numbered queue list used to keep that same text until inbox.drained arrived.
// A dropped or reordered drain left the dock showing work already in the
// conversation — the report this test recreates.
func TestDeliveredUserMessageLeavesTheQueueList(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "follow up after this run"}}

	// No inbox.drained: this is the "daemon handled it, terminal did not"
	// sequence. Delivery is the durable user row.
	m.applyProtocol(protocolMessage{
		Type: "event", Event: "message.created", AgentID: "agent-1",
		Message: &apiMessage{Role: "user", Text: "follow up after this run"},
	})

	if m.queuedMessages != 0 || len(m.queuedInbox) != 0 {
		t.Fatalf("delivered text still in the queue list: count=%d rows=%#v", m.queuedMessages, m.queuedInbox)
	}
	view := xansi.Strip(m.View())
	if strings.Contains(view, "#1") && strings.Contains(view, "follow up after this run") {
		t.Fatalf("queue list still rendered delivered text: %q", view)
	}
	found := false
	for _, entry := range m.messages {
		if entry.role == "You" && entry.body == "follow up after this run" {
			found = true
		}
	}
	if !found {
		t.Fatalf("delivered text missing from conversation: %#v", m.messages)
	}
}

func TestDeliveredUserMessagePopsOnlyTheMatchingQueueRow(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.queuedInbox = []message{
		{role: "Queued", body: "first"},
		{role: "Queued", body: "second"},
	}
	m.queuedMessages = 2

	m.applyProtocol(protocolMessage{
		Type: "event", Event: "message.created", AgentID: "agent-1",
		Message: &apiMessage{Role: "user", Text: "first"},
	})
	if m.queuedMessages != 1 || len(m.queuedInbox) != 1 || m.queuedInbox[0].body != "second" {
		t.Fatalf("remaining queue = %#v (count %d), want only second", m.queuedInbox, m.queuedMessages)
	}
}

func TestDeliveredSteerLeavesTheSteerDock(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.steerInbox = []message{{role: "Steering", body: "inject at the tool break"}}
	m.steerCount = 1
	m.queuedInbox = []message{{role: "Queued", body: "still waiting"}}
	m.queuedMessages = 1

	m.applyProtocol(protocolMessage{
		Type: "event", Event: "message.created", AgentID: "agent-1",
		Message: &apiMessage{Role: "user", Text: "inject at the tool break"},
	})
	if m.steerCount != 0 || len(m.steerInbox) != 0 {
		t.Fatalf("delivered steer still in the dock: count=%d rows=%#v", m.steerCount, m.steerInbox)
	}
	if m.queuedMessages != 1 || m.queuedInbox[0].body != "still waiting" {
		t.Fatalf("unrelated queued row was consumed: %#v", m.queuedInbox)
	}
}

func TestDelayedMutationResponsesCannotResurrectDeliveredQueuedMessages(t *testing.T) {
	for _, method := range []string{"conversation.send", "conversation.steer"} {
		t.Run(method, func(t *testing.T) {
			backend := &backend{pending: map[string]requestContext{
				"late": {method: method, agentID: "agent-1"},
			}}
			m := testModel()
			m.backend = backend
			m.activeAgentID = "agent-1"
			m.displayedAgentID = "agent-1"
			m.conversationCache = map[string]conversationPayload{
				"agent-1": {AgentID: "agent-1"},
			}

			m.applyProtocol(protocolMessage{
				Type: "event", Event: "inbox.queued", AgentID: "agent-1", QueueCount: 1,
				Message: &apiMessage{Role: "user", Text: "deliver once"},
			})
			m.applyProtocol(protocolMessage{Type: "event", Event: "inbox.drained", AgentID: "agent-1"})
			m.applyProtocol(protocolMessage{
				Type: "event", Event: "message.created", AgentID: "agent-1",
				Message: &apiMessage{Role: "user", Text: "deliver once"},
			})
			m.applyProtocol(protocolMessage{
				Type: "event", Event: "assistant.completed", AgentID: "agent-1",
				Message: &apiMessage{Role: "assistant", Text: "done"},
			})

			stale, err := json.Marshal(map[string]any{"conversation": conversationPayload{
				AgentID:        "agent-1",
				Status:         "running",
				Messages:       []apiMessage{{Role: "user", Text: "deliver once"}},
				QueuedMessages: []apiMessage{{Role: "user", Text: "deliver once"}},
			}})
			if err != nil {
				t.Fatal(err)
			}
			m.applyProtocol(protocolMessage{Type: "response", ID: "late", Result: stale})

			if m.queuedMessages != 0 || len(m.queuedInbox) != 0 {
				t.Fatalf("late %s response resurrected queue: count=%d rows=%#v", method, m.queuedMessages, m.queuedInbox)
			}
			if cached := m.conversationCache["agent-1"]; len(cached.QueuedMessages) != 0 {
				t.Fatalf("late %s response poisoned cache: %#v", method, cached.QueuedMessages)
			}
			count := 0
			for _, message := range m.messages {
				if message.body == "deliver once" {
					count++
				}
			}
			if count != 1 {
				t.Fatalf("delivered message count = %d, want 1; messages=%#v", count, m.messages)
			}
		})
	}
}

func TestInjectedMessagesAreVisuallyDistinctFromUserMessages(t *testing.T) {
	messages := fromAPI([]apiMessage{
		{Role: "user", Text: "local message"},
		{Role: "user", Text: "[from: planner]\n\nfocus on tests"},
		{Role: "sent", Text: "[to: planner]\n\nfindings attached"},
	})
	if messages[0].role != "You" || messages[1].role != "Peer" || messages[2].role != "Sent" {
		t.Fatalf("message roles = %#v", messages)
	}

	m := testModel()
	m.width, m.height = 80, 24
	m.messages = messages
	m.resize()
	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "▸ Received a message from planner") {
		t.Fatalf("peer message annotation missing: %q", view)
	}
	if strings.Contains(view, "focus on tests") {
		t.Fatalf("peer message body should stay out of the transcript: %q", view)
	}
}

func TestBackgroundJobNoticesAreNotUserMessages(t *testing.T) {
	messages := fromAPI([]apiMessage{
		{Role: "user", Text: "I typed this"},
		{Role: "user", Kind: "background", Text: "[background job]\n\nA background job finished.\n\n- suite (completed)"},
		{Role: "user", Text: "[background job]\n\nlegacy notice without kind"},
	})
	if messages[0].role != "You" || messages[1].role != "System" || messages[2].role != "System" {
		t.Fatalf("message roles = %#v", messages)
	}
	if messages[1].kind != "background" || messages[2].kind != "background" {
		t.Fatalf("background kind not preserved: %#v", messages)
	}

	m := testModel()
	m.width, m.height = 80, 24
	m.messages = messages
	m.resize()
	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "❯ I typed this") {
		t.Fatalf("real user row missing: %q", view)
	}
	if strings.Contains(view, "❯ A background job") || strings.Contains(view, "❯ [background job]") || strings.Contains(view, "❯ legacy notice") {
		t.Fatalf("job notice still has the user prompt: %q", view)
	}
	// The notice folds to one succinct line; the raw daemon text stays out of
	// the transcript until the user expands it.
	if !strings.Contains(view, "▸ Background job settled — suite (completed)") {
		t.Fatalf("job notice fold missing: %q", view)
	}
	if strings.Contains(view, "A background job finished") {
		t.Fatalf("collapsed notice leaked its body: %q", view)
	}
	m.togglePeerExpansion()
	expanded := xansi.Strip(m.conversation.View())
	if !strings.Contains(expanded, "A background job finished") {
		t.Fatalf("expanded notice body missing: %q", expanded)
	}
}

func TestBackgroundJobNoticesNeverEnterTheUserQueue(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    "agent-1",
		QueueCount: 1,
		Message:    &apiMessage{Role: "user", Kind: "background", Text: "[background job]\n\nA background job finished."},
	})
	if len(m.queuedInbox) != 0 || m.queuedMessages != 0 {
		t.Fatalf("daemon notice entered the user queue: count=%d rows=%#v", m.queuedMessages, m.queuedInbox)
	}

	m.setConversation(conversationPayload{
		AgentID: "agent-1",
		QueuedMessages: []apiMessage{
			{Role: "user", Text: "typed while running"},
			{Role: "user", Kind: "background", Text: "[background job]\n\nA background job finished."},
		},
	})
	if m.queuedMessages != 1 || len(m.queuedInbox) != 1 || m.queuedInbox[0].body != "typed while running" {
		t.Fatalf("user queue mixed with daemon notice: count=%d rows=%#v", m.queuedMessages, m.queuedInbox)
	}
}

func TestPeerSteerDoesNotEnterTheUserSteerLane(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.steering",
		AgentID:    "agent-1",
		SteerCount: 1,
		Message:    &apiMessage{Role: "user", Text: "[from: planner]\n\nfocus on tests"},
	})

	if m.steerCount != 0 {
		t.Fatalf("peer traffic counted as %d user steers", m.steerCount)
	}
	if len(m.steerInbox) != 1 || m.steerInbox[0].role != "PeerSteering" {
		t.Fatalf("peer steer = %#v", m.steerInbox)
	}
	view := xansi.Strip(m.View())
	if strings.Contains(view, "1 steering in at the next tool call") {
		t.Fatalf("peer traffic leaked into user steer status: %q", view)
	}
	if !strings.Contains(view, "Received a message from planner") {
		t.Fatalf("peer receipt missing: %q", view)
	}
}

func TestMidRunMetadataUpdatesTheContextMeter(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()

	m.applyProtocol(protocolMessage{Type: "event", Event: "metadata.updated", AgentID: "agent-1",
		Metadata: &conversationPayload{Model: "gpt-5.6-luna", ContextLimit: 272_000, InputTokens: 41_000}})

	if m.inputTokens != 41_000 {
		t.Fatalf("inputTokens = %d, want mid-run usage applied", m.inputTokens)
	}
	if m.loading != true || m.generationStarted.IsZero() {
		t.Fatal("metadata must not disturb the in-flight run state")
	}
}

func TestCancelSnapshotDoesNotDuplicateTheTranscript(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.displayedAgentID = "agent-1"
	// Live transcript as built from events mid-run: user message, reasoning,
	// and two settled tool calls.
	m.messages = []message{
		{role: "You", body: "fix the bug"},
		{role: "Reasoning", body: "**Tracing**"},
		{role: "ToolSuccess", toolName: "elixir_repl", code: "File.read!(\"a.ex\")", body: "contents"},
		{role: "ToolSuccess", toolName: "elixir_repl", code: "1 + 1", body: "2"},
	}

	// The cancel response's snapshot interleaves the same tool rows.
	m.setConversation(conversationPayload{AgentID: "agent-1", Messages: []apiMessage{
		{Role: "user", Text: "fix the bug"},
		{Role: "reasoning", Text: "**Tracing**"},
		{Role: "tool", Tool: "elixir_repl", Code: "File.read!(\"a.ex\")", Status: "success", Output: "contents"},
		{Role: "tool", Tool: "elixir_repl", Code: "1 + 1", Status: "success", Output: "2"},
	}})

	tools := 0
	for _, entry := range m.messages {
		if entry.role == "ToolSuccess" {
			tools++
		}
	}
	if tools != 2 || len(m.messages) != 4 {
		t.Fatalf("messages after cancel snapshot = %#v, want no duplicates", m.messages)
	}
}

func TestConversationSnapshotRetainsPriorToolActivityWhenItExtendsTranscript(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.displayedAgentID = "agent-1"
	m.messages = []message{
		{role: "You", body: "calculate"},
		{role: "ToolSuccess", toolName: "elixir_repl", code: "1 + 1", body: "2"},
		{role: "Brood", body: "The result is 2."},
	}

	// Server snapshots interleave persisted tool rows with messages.
	m.setConversation(conversationPayload{AgentID: "agent-1", Messages: []apiMessage{
		{Role: "user", Text: "calculate"},
		{Role: "tool", Tool: "elixir_repl", Code: "1 + 1", Status: "success", Output: "2"},
		{Role: "assistant", Text: "The result is 2."},
		{Role: "user", Text: "thanks"},
	}})
	if len(m.messages) != 4 || m.messages[1].role != "ToolSuccess" || m.messages[3].body != "thanks" {
		t.Fatalf("tool activity was not retained: %#v", m.messages)
	}
}

func TestRetrievingSnapshotShowsProgressAndLocksComposer(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.loading = true
	m.retrieving = true
	m.activeAgentID = "agent-1"
	m.status = "Retrieving…"

	view := xansi.Strip(m.View())
	if count := strings.Count(view, "Retrieving…"); count != 1 {
		t.Fatalf("retrieval progress should render only once, got %d: %q", count, view)
	}
	lines := strings.Split(strings.TrimRight(view, "\n"), "\n")
	if strings.Contains(lines[0], "Retrieving…") {
		t.Fatalf("retrieval progress leaked into the navbar: %q", lines[0])
	}
	if toastRowOf(lines, "Retrieving…") < topBarHeight {
		t.Fatalf("retrieval progress should occupy the toast overlay: %q", view)
	}
	if !strings.Contains(view, "Message Brood Agent…") {
		t.Fatalf("retrieval should not replace the composer: %q", view)
	}
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("x")})
	if got := updated.(model).composer.Value(); got != "" {
		t.Fatalf("composer accepted input while retrieving: %q", got)
	}

	payload, _ := json.Marshal(map[string]any{"conversation": conversationPayload{AgentID: "agent-1", Messages: []apiMessage{{Role: "assistant", Text: "restored"}}}})
	updated, _ = m.Update(protocolEnvelopeMsg{protocolMessage{Type: "response", Result: payload}})
	got := updated.(model)
	if got.retrieving || got.loading || len(got.messages) != 1 {
		t.Fatalf("snapshot did not finish retrieval: retrieving=%t loading=%t messages=%#v", got.retrieving, got.loading, got.messages)
	}
}
func TestPersistedToolExplanationIsRestored(t *testing.T) {
	messages := fromAPI([]apiMessage{{
		Role:         "tool",
		Tool:         "elixir_repl",
		CallID:       "call-1",
		Code:         "File.write!(path, contents)",
		Description:  "Updating project files",
		Status:       "success",
		FilesChanged: 1,
		LinesChanged: 4,
	}})

	if len(messages) != 1 || messages[0].toolDescription != "Updating project files" {
		t.Fatalf("restored tool = %#v", messages)
	}
}

// A transient conversation.get failure (busy daemon, restart window) must not
// abandon the remembered agent: the fallback conversation would be remembered
// durably and every later boot would open the wrong agent.
func TestTransientConversationErrorKeepsRememberedAgent(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "agent-other"}, {ID: "agent-mine"}}
	m.activeAgentID = "agent-mine"
	payload, _ := json.Marshal(map[string]any{"error": "conversation timed out"})
	m.applyResponse(
		protocolMessage{Type: "response", Result: payload},
		requestContext{method: "conversation.get", agentID: "agent-mine"},
	)
	if m.activeAgentID != "agent-mine" {
		t.Fatalf("transient error moved active agent to %q", m.activeAgentID)
	}
}

// A genuinely deleted boot target must not adopt whatever tops the roster -
// after agent churn that is effectively a random conversation. It opens a
// fresh blank one instead.
func TestAgentGoneConversationErrorOpensAFreshConversation(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "agent-other"}, {ID: "agent-gone"}}
	m.activeAgentID = "agent-gone"
	payload, _ := json.Marshal(map[string]any{"error": "unknown agent"})
	m.applyResponse(
		protocolMessage{Type: "response", Result: payload},
		requestContext{method: "conversation.get", agentID: "agent-gone"},
	)
	if m.activeAgentID != "" {
		t.Fatalf("agent-gone error must not adopt another conversation, got %q", m.activeAgentID)
	}
	if m.createAfterAgentList {
		t.Fatal("agent-gone error must not manufacture a replacement agent")
	}
	if m.loadAfterAgentList {
		t.Fatal("agent-gone error must not schedule loading an adopted conversation")
	}
}

// Peeking at a subagent's conversation must not make it the boot target.
func TestRememberAgentSkipsSubagents(t *testing.T) {
	file := filepath.Join(t.TempDir(), "last-agent")
	m := testModel()
	m.lastAgentFile = file
	m.agents = []agentSummary{{ID: "mine"}, {ID: "worker", Subagent: true}}
	m.rememberAgent("mine")
	m.rememberAgent("worker")
	if got := loadLastAgent(file); got != "mine" {
		t.Fatalf("boot target should still be the user conversation, got %q", got)
	}
}

// A fully drained queue is self-evident in the transcript; it must not toast.
func TestFullInboxDrainProducesNoToast(t *testing.T) {
	m := &model{status: ""}
	m.onInboxDrained(protocolMessage{QueueCount: 0})
	if m.status != "" {
		t.Fatalf("full drain should not set a status toast, got %q", m.status)
	}
	m.onInboxDrained(protocolMessage{QueueCount: 2})
	if m.status != "" {
		t.Fatalf("partial drain should not set a status toast either, got %q", m.status)
	}
}

func TestBackgroundMetadataUpdatedRewritesCachedLimit(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-b", "agent-b"
	m.conversationCache = map[string]conversationPayload{
		"agent-a": {AgentID: "agent-a", Provider: "xai", Model: "grok-4.6", ContextLimit: 500000},
	}

	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "metadata.updated",
		AgentID: "agent-a",
		Metadata: &conversationPayload{
			Provider:     "xai",
			Model:        "grok-4.6",
			ContextLimit: 200000,
		},
	})
	if m.displayedAgentID != "agent-b" {
		t.Fatal("background metadata must not steal the open conversation")
	}
	if got := m.conversationCache["agent-a"].ContextLimit; got != 200000 {
		t.Fatalf("cached limit = %d, want the live per-model window", got)
	}
}

func TestBackgroundCatalogUsageDoesNotStompSiblingLimit(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-b", "agent-b"
	m.provider, m.model = "xai", "grok-4.6"
	m.contextLimit = 200000
	m.conversationCache = map[string]conversationPayload{
		"agent-a": {AgentID: "agent-a", Provider: "xai", Model: "grok-4.6", ContextLimit: 200000},
		"agent-b": {AgentID: "agent-b", Provider: "xai", Model: "grok-4.6", ContextLimit: 200000},
	}

	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "metadata.updated",
		AgentID: "agent-a",
		Metadata: &conversationPayload{
			Provider:     "xai",
			Model:        "grok-4.6",
			ContextLimit: 500000,
			InputTokens:  12000,
		},
	})
	if m.contextLimit != 200000 {
		t.Fatalf("open conversation limit = %d, want remembered 200k", m.contextLimit)
	}
	if got := m.conversationCache["agent-b"].ContextLimit; got != 200000 {
		t.Fatalf("sibling cache = %d, catalog usage must not fan out", got)
	}
	if got := m.conversationCache["agent-a"].ContextLimit; got != 500000 {
		t.Fatalf("source cache = %d, want the event's own window", got)
	}
}

func TestSystemRowsRenderAsDimMarker(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.width, m.height = 80, 24
	m.resize()
	marker := apiMessage{Role: "system", Text: "Model changed: old → new"}
	m.applyProtocol(protocolMessage{Type: "event", Event: "message.created", AgentID: "agent-1", Message: &marker})
	frame := xansi.Strip(m.View())
	if !strings.Contains(frame, "Model changed: old → new") {
		t.Fatalf("transcript lost the system marker: %q", frame)
	}
}

func mustConversation(t *testing.T, payload []byte) *conversationPayload {
	t.Helper()
	var c conversationPayload
	if err := json.Unmarshal(payload, &c); err != nil {
		t.Fatalf("decode conversation payload: %v", err)
	}
	return &c
}

// Reopening a conversation must not restart the elapsed clock: the server
// reports when the run actually began, and the context bar renders that.
func TestSetConversationKeepsServerRunStartAcrossReopen(t *testing.T) {
	started := time.Now().Add(-4 * time.Minute).UTC()

	m := model{}
	m.setConversation(conversationPayload{
		AgentID:      "agent-1",
		Status:       "running",
		RunStartedAt: started.Format(time.RFC3339),
	})

	if m.generationStarted.IsZero() {
		t.Fatalf("generationStarted must be set for a running conversation")
	}

	firstElapsed := time.Now().Sub(m.generationStarted)
	if firstElapsed < 3*time.Minute {
		t.Fatalf("elapsed = %s, want the server's ~4m run age", firstElapsed)
	}

	// Leaving the conversation clears the clock the way switchAgent does.
	m.generationStarted = time.Time{}

	m.setConversation(conversationPayload{
		AgentID:      "agent-1",
		Status:       "running",
		RunStartedAt: started.Format(time.RFC3339),
	})

	if reopened := time.Now().Sub(m.generationStarted); reopened < 3*time.Minute {
		t.Fatalf("elapsed after reopen = %s, want the run's true age, not a reset", reopened)
	}
}

// An older daemon (or a malformed value) still yields a usable clock.
func TestRunStartTimeFallsBackWhenUnreported(t *testing.T) {
	fallback := time.Now().Add(-time.Hour)

	if got := runStartTime("", fallback); !got.Equal(fallback) {
		t.Fatalf("empty run start = %s, want fallback %s", got, fallback)
	}

	if got := runStartTime("not-a-timestamp", fallback); !got.Equal(fallback) {
		t.Fatalf("malformed run start = %s, want fallback %s", got, fallback)
	}
}

// An idle conversation has no run, so the bar shows no elapsed time at all.
func TestSetConversationIdleClearsElapsedClock(t *testing.T) {
	m := model{generationStarted: time.Now().Add(-time.Minute)}

	m.setConversation(conversationPayload{AgentID: "agent-1", Status: "idle"})

	if !m.generationStarted.IsZero() {
		t.Fatalf("idle conversation must clear generationStarted")
	}
}

// A curator note survives replay: the durable system row with kind "memory"
// comes back as a quiet ✎ Memory row after a restart or agent switch, instead
// of vanishing (the old live-only event) or demoting to a generic system row.
func TestDurableMemoryNotesReplayAsMemoryRows(t *testing.T) {
	messages := fromAPI([]apiMessage{
		{Role: "system", Kind: "memory", Text: "memory updated · +1 −0 · Recorded the user's mix test preference."},
		{Role: "system", Text: "Model changed: a/b -> c/d."},
	})
	if messages[0].role != "Memory" {
		t.Fatalf("memory row role = %q", messages[0].role)
	}
	if messages[1].role != "System" {
		t.Fatalf("plain system row role = %q", messages[1].role)
	}

	m := testModel()
	m.width, m.height = 80, 24
	m.messages = messages
	m.resize()
	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "✎ memory updated · +1 −0 · Recorded the user's mix test preference.") {
		t.Fatalf("replayed memory row missing its glyph: %q", view)
	}
}

// /archive opens the roster. A reply that includes the agent summary must not
// take the result.Agent create/update path and bounce the user back into the
// conversation they just hid.
func TestArchiveResponseKeepsTheAgentListOpen(t *testing.T) {
	m := testModel()
	m.activeAgentID = "keep"
	m.displayedAgentID = "keep"
	m.showAgentList = true
	m.showArchivedAgents = false
	m.agents = []agentSummary{
		{ID: "keep", Name: "keep", Status: "idle", Archived: true},
		{ID: "other", Name: "other", Status: "idle"},
	}

	payload, err := json.Marshal(map[string]any{
		"agent": agentSummary{ID: "keep", Name: "keep", Status: "idle", Archived: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	m.applyResponse(protocolMessage{Result: payload}, requestContext{method: "agents.archive", agentID: "keep"})
	if !m.showAgentList || m.showArchivedAgents {
		t.Fatalf("agents.archive reply dismissed the roster: list=%t archived=%t", m.showAgentList, m.showArchivedAgents)
	}

	m.applyResponse(protocolMessage{Result: json.RawMessage(`{"ok":true}`)}, requestContext{method: "agents.archive", agentID: "keep"})
	if !m.showAgentList {
		t.Fatal("ok-shaped agents.archive reply must leave the roster open")
	}
}

func TestCompactionSummaryFoldsBehindMarkerInsteadOfUserBubble(t *testing.T) {
	summaryBody := strings.Join([]string{
		"## Compacted conversation summary",
		"",
		"This session is being continued from a previous conversation that was compacted. The summary below covers the earlier portion of the conversation.",
		"",
		"### Goal",
		"Fix **compaction** rendering in `transcript.go`.",
		"",
		"### Surviving REPL bindings",
		"- files: map(6 keys) ~12.4KB",
		"- (names only, budget reached) check_out, check_raw, checkbox_count",
		"",
		"### Current todos",
		"No todos recorded.",
		"",
		"Continue executing the in-progress work directly from the Next action above without asking the user to repeat themselves.",
	}, "\n")
	apiRows := []apiMessage{
		{Role: "user", Kind: "summary", Text: summaryBody},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 71% → 1% · summarized 658 messages"},
		{Role: "user", Text: "Carry on with the fix"},
		{Role: "assistant", Text: "On it."},
	}
	messages := fromAPI(apiRows)
	if messages[0].role != "System" || messages[0].kind != "summary" {
		t.Fatalf("summary mapped to role=%q kind=%q, want System/summary", messages[0].role, messages[0].kind)
	}
	if countPersistent(messages) != len(apiRows) {
		t.Fatalf("persistent count = %d, want %d", countPersistent(messages), len(apiRows))
	}
	if !daemonOrigin(apiRows[0]) {
		t.Fatal("summary row must be treated as daemon-origin")
	}

	m := testModel()
	m.width, m.height = 90, 32
	m.messages = messages
	m.resize()

	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "▸ Context compacted · 71% → 1% · summarized 658 messages") {
		t.Fatalf("collapsed compaction row missing:\n%s", view)
	}
	if strings.Count(view, "Context compacted") != 1 {
		t.Fatalf("compaction marker rendered more than once:\n%s", view)
	}
	for _, forbidden := range []string{"check_out", "Surviving REPL bindings", "Continue executing", "This session is being continued", "❯ ## Compacted", "✂ Context compacted"} {
		if strings.Contains(view, forbidden) {
			t.Fatalf("collapsed compaction leaked %q into transcript:\n%s", forbidden, view)
		}
	}
	if !strings.Contains(view, "❯ Carry on with the fix") {
		t.Fatalf("real user message missing:\n%s", view)
	}

	// When the summary is the only folded row, ctrl+p expands it as clean markdown
	// without model-facing scaffolding or the raw REPL binding wall.
	m.togglePeerExpansion()
	expanded := xansi.Strip(m.conversation.View())
	if !strings.Contains(expanded, "▾ Context compacted · 71% → 1% · summarized 658 messages") {
		t.Fatalf("expanded compaction header missing:\n%s", expanded)
	}
	if !strings.Contains(expanded, foldRailGlyph+" Goal") || !strings.Contains(expanded, "4 REPL bindings preserved.") {
		t.Fatalf("expanded compaction summary body missing condensed markdown:\n%s", expanded)
	}
	for _, forbidden := range []string{"### Goal", "This session is being continued", "Continue executing", "check_out", "No todos recorded."} {
		if strings.Contains(expanded, forbidden) {
			t.Fatalf("expanded compaction leaked raw prompt scaffolding %q:\n%s", forbidden, expanded)
		}
	}

	m.togglePeerExpansion()
	collapsedAgain := xansi.Strip(m.conversation.View())
	if strings.Contains(collapsedAgain, "4 REPL bindings preserved.") {
		t.Fatalf("second ctrl+p did not re-collapse compaction summary:\n%s", collapsedAgain)
	}
}

func TestUserMessageStartingWithCompactionHeaderStaysUser(t *testing.T) {
	pasted := "## Compacted conversation summary\n\nHandoff notes pasted by user"
	msg := apiMessage{Role: "user", Text: pasted}
	if daemonOrigin(msg) {
		t.Fatal("user-typed message without kind must not be treated as daemon-origin")
	}
	rows := fromAPI([]apiMessage{msg})
	if len(rows) != 1 || rows[0].role != "You" || rows[0].kind != "" || !userAuthored(rows[0]) {
		t.Fatalf("user-typed compaction header misclassified: %#v", rows)
	}

	// Optimistic You row + server message.created must deduplicate to one You row.
	m := testModel()
	m.loading = false
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.width, m.height = 90, 24
	m.messages = []message{{role: "You", body: pasted}}
	m.resize()
	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "message.created",
		AgentID: "agent-1",
		Message: &apiMessage{Role: "user", Text: pasted},
	})
	if len(m.messages) != 1 || m.messages[0].role != "You" {
		t.Fatalf("optimistic + durable user message duplicated or reclassified: %#v", m.messages)
	}
	if choices := userRewindChoices(m.messages); len(choices) != 1 {
		t.Fatalf("rewind choices dropped user message: %#v", choices)
	}

	// Mid-run queue + delivery must enqueue and drain cleanly.
	m.loading = true
	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    "agent-1",
		QueueCount: 1,
		Message:    &apiMessage{Role: "user", Text: pasted},
	})
	if len(m.queuedInbox) != 1 {
		t.Fatalf("user message dropped from queue: %#v", m.queuedInbox)
	}
	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "message.created",
		AgentID: "agent-1",
		Message: &apiMessage{Role: "user", Text: pasted},
	})
	if len(m.queuedInbox) != 0 {
		t.Fatalf("queued user message stuck after delivery: %#v", m.queuedInbox)
	}
}

func TestCtrlPCyclesPeersThenCompactionSummaryThenCollapseAll(t *testing.T) {
	m := testModel()
	m.inline = true
	m.width, m.height = 90, 32
	m.agents = []agentSummary{{ID: "peer-1", Name: "researcher"}}
	m.messages = fromAPI([]apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary  \n\n### Goal\nKeep this folded"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 80% → 10% · summarized 100 messages"},
		{Role: "user", Text: "[from: peer-1]\n\npeer findings"},
	})
	m.resize()

	// Press 1: expands only the peer envelope; the compaction summary stays folded.
	m.togglePeerExpansion()
	view := xansi.Strip(m.inlineView())
	if !strings.Contains(view, "peer findings") {
		t.Fatalf("first ctrl+p did not expand peer envelope:\n%s", view)
	}
	if strings.Contains(view, "Keep this folded") {
		t.Fatalf("first ctrl+p unexpectedly expanded compaction summary alongside peers:\n%s", view)
	}

	// Press 2: reaches the compaction summary too (essential in inline mode with no mouse).
	m.togglePeerExpansion()
	view = xansi.Strip(m.inlineView())
	if !strings.Contains(view, "peer findings") || !strings.Contains(view, "Keep this folded") {
		t.Fatalf("second ctrl+p did not expand compaction summary in inline mode:\n%s", view)
	}
	if strings.Contains(view, "## Compacted conversation summary") {
		t.Fatalf("header with trailing spaces was not stripped:\n%s", view)
	}

	// Press 3: collapses everything cleanly and clears expanded state.
	m.togglePeerExpansion()
	view = xansi.Strip(m.inlineView())
	if strings.Contains(view, "peer findings") || strings.Contains(view, "Keep this folded") {
		t.Fatalf("third ctrl+p did not collapse all envelopes:\n%s", view)
	}
	if m.expandedPeers != nil {
		t.Fatalf("collapse-all left stale expandedPeers entries: %v", m.expandedPeers)
	}

	// Repro 2: summary opened when alone, then a peer arrives -> ctrl+p must
	// still reach collapse-all so the summary is never stuck open on keyboard.
	m2 := testModel()
	m2.width, m2.height = 90, 32
	m2.agents = []agentSummary{{ID: "peer-1", Name: "researcher"}}
	m2.messages = fromAPI([]apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\n### Goal\nOpened earlier"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 80% → 10% · summarized 100 messages"},
	})
	m2.resize()
	m2.togglePeerExpansion()
	if !strings.Contains(xansi.Strip(m2.conversation.View()), "Opened earlier") {
		t.Fatal("solo summary did not expand on ctrl+p")
	}
	m2.messages = append(m2.messages, fromAPI([]apiMessage{{Role: "user", Text: "[from: peer-1]\n\nlate peer"}})...)
	m2.refreshConversation()

	m2.togglePeerExpansion()
	if !strings.Contains(xansi.Strip(m2.conversation.View()), "late peer") {
		t.Fatal("ctrl+p did not expand newly arrived peer")
	}
	m2.togglePeerExpansion()
	finalView := xansi.Strip(m2.conversation.View())
	if strings.Contains(finalView, "Opened earlier") || strings.Contains(finalView, "late peer") {
		t.Fatalf("summary remained stuck open after peer arrived:\n%s", finalView)
	}
}

func TestCtrlPRevealsOffscreenCompactionSummaryAndRestoresScrollOnCollapse(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 20
	m.agents = []agentSummary{{ID: "peer-1", Name: "researcher"}}
	rows := []apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\n### Goal\nOffscreen summary goal"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 80% → 10% · summarized 100 messages"},
	}
	for i := 0; i < 15; i++ {
		rows = append(rows,
			apiMessage{Role: "user", Text: "turn prompt"},
			apiMessage{Role: "assistant", Text: "turn reply"},
		)
	}
	rows = append(rows,
		apiMessage{Role: "user", Text: "[from: peer-1]\n\nbottom peer body"},
		apiMessage{Role: "assistant", Text: "final reply at bottom"},
	)
	m.messages = fromAPI(rows)
	m.pinnedToBottom = true
	m.resize()

	if m.conversation.YOffset == 0 {
		t.Fatal("precondition: summary must be scrolled off the top of the viewport")
	}

	// Press 1: expands bottom peer visibly without jumping away from the bottom.
	m.togglePeerExpansion()
	if view := xansi.Strip(m.conversation.View()); !strings.Contains(view, "bottom peer body") {
		t.Fatalf("press 1 did not visibly expand peer at bottom:\n%s", view)
	}

	// Press 2: expands offscreen summary and scrolls its header and body into view.
	m.togglePeerExpansion()
	view := xansi.Strip(m.conversation.View())
	if !strings.Contains(view, "▾ Context compacted") || !strings.Contains(view, "Offscreen summary goal") {
		t.Fatalf("press 2 did not scroll offscreen compaction summary into view:\n%s", view)
	}
	if m.status != compactionExpandedStatus {
		t.Fatalf("press 2 status = %q, want %q", m.status, compactionExpandedStatus)
	}

	// Press 3: collapses everything and returns to the bottom where the user was.
	m.togglePeerExpansion()
	if !m.pinnedToBottom || !strings.Contains(xansi.Strip(m.conversation.View()), "final reply at bottom") {
		t.Fatalf("press 3 did not restore bottom position after collapse: pinned=%t view=\n%s", m.pinnedToBottom, xansi.Strip(m.conversation.View()))
	}

	// Switching agents after a summary jump must never carry the saved return
	// position into the newly opened agent.
	m.activeAgentID, m.displayedAgentID = "agent-a", "agent-a"
	m.togglePeerExpansion() // expand peer
	m.togglePeerExpansion() // jump to offscreen summary (sets summaryJumpActive)
	if !m.summaryJumpActive {
		t.Fatal("precondition: expected summaryJumpActive after offscreen summary reveal")
	}
	otherRows := make([]apiMessage, 0, 32)
	for i := 0; i < 15; i++ {
		otherRows = append(otherRows, apiMessage{Role: "user", Text: "b prompt"}, apiMessage{Role: "assistant", Text: "b reply"})
	}
	otherRows = append(otherRows, apiMessage{Role: "user", Text: "[from: peer-1]\n\nb peer"})
	m.openPendingAgent("agent-b", "Loading agent…")
	if m.summaryJumpActive {
		t.Fatal("openPendingAgent did not clear summaryJumpActive")
	}
	m.setConversation(conversationPayload{AgentID: "agent-b", Status: "idle", Messages: otherRows})
	m.refreshConversation()
	m.pinnedToBottom = false
	m.conversation.SetYOffset(0)
	m.togglePeerExpansion() // expand b peer
	m.togglePeerExpansion() // collapse b peer
	if m.conversation.YOffset != 0 {
		t.Fatalf("agent switch leaked summaryJumpActive and snapped agent-b to YOffset=%d", m.conversation.YOffset)
	}
}

func TestCtrlPInInlineModeSkipsAlreadyCommittedSummary(t *testing.T) {
	m := testModel()
	m.inline = true
	m.width, m.height = 80, 20
	m.agents = []agentSummary{{ID: "peer-1", Name: "researcher"}}
	rows := []apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\n### Goal\nAlready in scrollback"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 80% → 10% · summarized 100 messages"},
	}
	for i := 0; i < 15; i++ {
		rows = append(rows,
			apiMessage{Role: "user", Text: "question"},
			apiMessage{Role: "assistant", Text: "answer"},
		)
	}
	rows = append(rows,
		apiMessage{Role: "user", Text: "[from: peer-1]\n\nlive inline peer"},
		apiMessage{Role: "assistant", Text: "latest reply"},
	)
	m.messages = fromAPI(rows)
	m.resize()
	inlineFlushBlocks(&m)
	if m.committedThrough == 0 {
		t.Fatal("precondition: summary must be committed into inline scrollback")
	}

	// Press 1 expands the live peer; press 2 collapses it immediately (no dead
	// press trying to expand the already-printed compaction summary).
	m.togglePeerExpansion()
	if !strings.Contains(xansi.Strip(m.inlineView()), "live inline peer") {
		t.Fatalf("press 1 did not expand live inline peer:\n%s", xansi.Strip(m.inlineView()))
	}
	m.togglePeerExpansion()
	if strings.Contains(xansi.Strip(m.inlineView()), "live inline peer") {
		t.Fatalf("press 2 wasted a dead press instead of collapsing live inline peer:\n%s", xansi.Strip(m.inlineView()))
	}

	// When only committed folded rows exist in scrollback, report that explicitly.
	m2 := testModel()
	m2.inline = true
	m2.width, m2.height = 80, 20
	rows2 := rows[:len(rows)-2]
	m2.messages = fromAPI(rows2)
	m2.resize()
	inlineFlushBlocks(&m2)
	if m2.committedThrough == 0 {
		t.Fatal("precondition: summary must be committed into inline scrollback")
	}
	m2.togglePeerExpansion()
	if !strings.Contains(m2.status, "scrollback") {
		t.Fatalf("status = %q, want scrollback notice", m2.status)
	}
}

func TestBackgroundConversationReplacedDropsStaleConversationView(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "active-agent", "active-agent"
	m.conversationViews = map[string]conversationView{
		"bg-agent": {
			messages: []message{{role: "You", body: "stale pre-compact turn"}},
			omitted:  50,
		},
	}

	m.applyProtocol(protocolMessage{
		Type:    "event",
		Event:   "conversation.replaced",
		AgentID: "bg-agent",
		Conversation: &conversationPayload{
			AgentID:        "bg-agent",
			Status:         "idle",
			HistoryOmitted: 0,
			Messages: []apiMessage{
				{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\nFresh summary"},
				{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 85% → 5% · summarized 90 messages"},
			},
		},
	})

	if _, stillCached := m.conversationViews["bg-agent"]; stillCached {
		t.Fatal("background conversation.replaced left stale conversationViews entry behind")
	}
	if got := m.conversationCache["bg-agent"]; len(got.Messages) != 2 {
		t.Fatalf("background conversationCache not updated: %+v", got)
	}
}

func TestPersistentUpdateRejectionAndAgentSwitch(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider = "codex"
	m.model = "gpt-6.2-sol"
	m.effort = "high"
	m.pendingPersistent = &pendingPersistentUpdate{
		requestID:      "1",
		agentID:        "agent-1",
		provider:       "codex",
		model:          "gpt-6.2-sol",
		targetEffort:   "persistent",
		previousEffort: "high",
		restoreKey:     persistentRestoreKey("agent-1", "codex", "gpt-6.2-sol"),
		enable:         true,
	}

	// Rejection leaves displayed effort and savedOrdinaryEffort untouched
	rejected := m
	rejected.backend = &backend{pending: map[string]requestContext{"1": {method: "agents.update"}}}
	rejected.applyProtocol(protocolMessage{
		Type:  "error",
		ID:    "1",
		Error: "Codex model gpt-6.2-sol does not advertise persistent mode support",
	})
	if rejected.pendingPersistent != nil {
		t.Fatalf("expected pendingPersistent cleared on error")
	}
	if rejected.effort != "high" {
		t.Fatalf("expected displayed effort preserved as high, got %q", rejected.effort)
	}
	if len(rejected.savedOrdinaryEffort) != 0 {
		t.Fatalf("expected savedOrdinaryEffort untouched on rejection, got %+v", rejected.savedOrdinaryEffort)
	}

	// Switching agents before ack does not overwrite newly active agent's effort
	switched := m
	switched.pendingPersistent = &pendingPersistentUpdate{
		requestID:      "2",
		agentID:        "agent-1",
		provider:       "codex",
		model:          "gpt-6.2-sol",
		targetEffort:   "persistent",
		previousEffort: "high",
		restoreKey:     persistentRestoreKey("agent-1", "codex", "gpt-6.2-sol"),
		enable:         true,
	}
	switched.activeAgentID = "agent-2"
	switched.effort = "low"
	switched.agents = []agentSummary{{ID: "agent-1", Provider: "codex", Model: "gpt-6.2-sol", Effort: "high"}}
	switched.backend = &backend{pending: map[string]requestContext{"2": {method: "agents.update"}}}
	switched.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     "2",
		Result: json.RawMessage(`{"agent":{"id":"agent-1","provider":"codex","model":"gpt-6.2-sol","effort":"persistent"}}`),
	})
	if switched.effort != "low" {
		t.Fatalf("expected active agent-2 effort to stay low, got %q", switched.effort)
	}
	if switched.agents[0].Effort != "persistent" {
		t.Fatalf("expected agent-1 summary updated to persistent, got %q", switched.agents[0].Effort)
	}
	if switched.savedOrdinaryEffort[persistentRestoreKey("agent-1", "codex", "gpt-6.2-sol")] != "high" {
		t.Fatalf("expected savedOrdinaryEffort for agent-1 recorded as high, got %+v", switched.savedOrdinaryEffort)
	}

	// Unrelated agents.update response or error while persistent request is in-flight
	// must NOT clear pendingPersistent or emit a false persistent receipt.
	unrelated := m
	unrelated.pendingPersistent = &pendingPersistentUpdate{
		requestID:      "99",
		agentID:        "agent-1",
		provider:       "codex",
		model:          "gpt-6.2-sol",
		targetEffort:   "persistent",
		previousEffort: "high",
		restoreKey:     persistentRestoreKey("agent-1", "codex", "gpt-6.2-sol"),
		enable:         true,
	}
	msgCountBefore := len(unrelated.messages)
	unrelated.backend = &backend{pending: map[string]requestContext{
		"10": {method: "agents.update"},
		"11": {method: "agents.update"},
	}}
	unrelated.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     "10",
		Result: json.RawMessage(`{"agent":{"id":"agent-1","provider":"codex","model":"gpt-6.2-sol","effort":"high"}}`),
	})
	if unrelated.pendingPersistent == nil || unrelated.pendingPersistent.requestID != "99" {
		t.Fatalf("unrelated agents.update response cleared pendingPersistent: %+v", unrelated.pendingPersistent)
	}
	if len(unrelated.messages) != msgCountBefore {
		t.Fatalf("unrelated agents.update response emitted bogus receipt: %+v", unrelated.messages[msgCountBefore:])
	}
	unrelated.applyProtocol(protocolMessage{
		Type:  "error",
		ID:    "11",
		Error: "some other update failed",
	})
	if unrelated.pendingPersistent == nil || unrelated.pendingPersistent.requestID != "99" {
		t.Fatalf("unrelated agents.update error cleared pendingPersistent: %+v", unrelated.pendingPersistent)
	}
}
