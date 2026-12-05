package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestComposerExpandsToShowEveryDraftLine(t *testing.T) {
	m := testModel()
	m.loading = false
	m.composer.SetValue("first line")

	m.composer.InsertString("\n")
	m.syncComposerHeight()
	got := m
	if got.composer.Height() != 2 || got.composer.Value() != "first line\n" {
		t.Fatalf("after first newline: height=%d value=%q", got.composer.Height(), got.composer.Value())
	}

	got.composer.InsertString("\n")
	got.syncComposerHeight()
	if got.composer.Height() != 3 || got.composer.Value() != "first line\n\n" {
		t.Fatalf("after second newline: height=%d value=%q", got.composer.Height(), got.composer.Value())
	}

	got.resetComposer()
	if got.composer.Height() != 1 || got.composer.Value() != "" {
		t.Fatalf("reset composer: height=%d value=%q", got.composer.Height(), got.composer.Value())
	}
}

func TestComposerStaysLiveDuringGenerationAndQueuesSteeringMessages(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.width, m.height = 80, 24
	m.resize()
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", AgentID: "agent-1",
		Tool: "elixir_repl", CallID: "call-1", Code: "Process.sleep(1000)"})

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("focus on tests")})
	got := updated.(model)
	if got.composer.Value() != "focus on tests" {
		t.Fatalf("composer = %q, want typing to work mid-generation", got.composer.Value())
	}

	updated, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	queued := updated.(model)
	if cmd == nil {
		t.Fatal("enter mid-generation should send the message for queueing")
	}
	if queued.generationStarted.IsZero() || !queued.loading {
		t.Fatal("queueing must not reset the in-flight generation state")
	}
	if strings.Contains(queued.status, "Queued") {
		t.Fatalf("queueing must not raise a bottom-left toast, got %q", queued.status)
	}
	if queued.queuedMessages != 1 || len(queued.queuedInbox) != 1 || queued.queuedInbox[0].body != "focus on tests" {
		t.Fatalf("optimistic queued rows = %#v (count %d)", queued.queuedInbox, queued.queuedMessages)
	}
	if view := xansi.Strip(queued.View()); !strings.Contains(view, "focus on tests") {
		t.Fatalf("queued message should render on submit: %q", view)
	}

	// The server confirmation reconciles the optimistic row instead of
	// duplicating it.
	queued.applyProtocol(protocolMessage{Type: "event", Event: "inbox.queued", AgentID: "agent-1",
		QueueCount: 1, Message: &apiMessage{Role: "user", Text: "focus on tests"}})
	if queued.queuedMessages != 1 || len(queued.queuedInbox) != 1 {
		t.Fatalf("confirmed queued rows = %#v (count %d), want one row", queued.queuedInbox, queued.queuedMessages)
	}
}

func TestVisibleDraftSubmitsWithoutSteeringQueuedMessages(t *testing.T) {
	m, writer := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.queuedMessages = 2
	m.queuedInbox = []message{{role: "Queued", body: "first"}, {role: "Queued", body: "second"}}
	m.composer.SetValue("new draft")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	runCmd(cmd)
	if got.composer.Value() != "" {
		t.Fatalf("submitted draft remained visible: %q", got.composer.Value())
	}
	if writer.requested("conversation.steer") != "" {
		t.Fatal("a visible draft must never steer queued work")
	}
	if request := writer.requested("conversation.send"); !strings.Contains(request, `"text":"new draft"`) {
		t.Fatalf("enter request = %q, want conversation.send for the visible draft", request)
	}
	if got.queuedMessages != 3 || got.queuedInbox[2].body != "new draft" {
		t.Fatalf("draft was not appended behind the existing queue: %#v", got.queuedInbox)
	}
}

func TestUnqueueResponseRemovesRecalledRowWithoutWaitingForEvent(t *testing.T) {
	m := testModel()
	m.queuedMessages = 2
	m.queuedInbox = []message{{role: "Queued", body: "first"}, {role: "Queued", body: "revise me"}}
	result, _ := json.Marshal(map[string]any{"text": "revise me", "queue_count": 1, "index": 1})

	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "conversation.unqueue"})
	if m.composer.Value() != "revise me" || len(m.queuedInbox) != 1 || m.queuedInbox[0].body != "first" {
		t.Fatalf("recalled state: composer=%q queue=%#v", m.composer.Value(), m.queuedInbox)
	}

	// A later duplicate stream event is idempotent and cannot remove the head.
	m.onInboxPopped(protocolMessage{QueueCount: 1, Index: 1})
	if len(m.queuedInbox) != 1 || m.queuedInbox[0].body != "first" {
		t.Fatalf("duplicate popped event removed another row: %#v", m.queuedInbox)
	}
}

func TestEnterOnEmptyComposerSteersTheQueuedInboxDuringARun(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "steer me"}}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("enter on an empty composer with a queued inbox should request a steer")
	}
	if strings.Contains(got.status, "Steering") {
		t.Fatalf("steering must not raise a bottom-left toast, got %q", got.status)
	}

	// The server confirms by promoting the queued rows into the steer queue.
	got.applyProtocol(protocolMessage{Type: "event", Event: "inbox.steering", AgentID: "agent-1", SteerCount: 1})
	if got.steerCount != 1 || got.queuedMessages != 0 || len(got.queuedInbox) != 0 {
		t.Fatalf("steerCount=%d queued=%d rows=%d, want promotion into the steer queue", got.steerCount, got.queuedMessages, len(got.queuedInbox))
	}
	if len(got.steerInbox) != 1 || got.steerInbox[0].role != "Steering" {
		t.Fatalf("steerInbox = %#v, want the promoted row marked Steering", got.steerInbox)
	}

	// A steer drain leaves later arrivals queued; the event carries them.
	got.applyProtocol(protocolMessage{Type: "event", Event: "inbox.drained", AgentID: "agent-1",
		QueueCount: 1, QueuedInbox: []apiMessage{{Role: "user", Text: "still waiting"}}})
	if got.steerCount != 0 || len(got.steerInbox) != 0 {
		t.Fatalf("steer queue should clear on drain, got count=%d rows=%d", got.steerCount, len(got.steerInbox))
	}
	if got.queuedMessages != 1 || len(got.queuedInbox) != 1 || got.queuedInbox[0].role != "Queued" {
		t.Fatalf("queued rows after drain = %#v (count %d), want the still-pending message", got.queuedInbox, got.queuedMessages)
	}
}

func TestEnterOnEmptyComposerSteersTheQueuedInboxWhileIdle(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.loading = false
	m.ready = true
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "start this run"}}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("enter on an idle queued inbox should request a steer")
	}
	if got.isGenerating() {
		t.Fatal("requesting the idle steer should wait for the server run.started event")
	}
	if strings.Contains(got.status, "Sending first queued message") {
		t.Fatalf("idle steering must not raise a bottom-left toast, got %q", got.status)
	}
}

func TestEnterOnEmptyComposerWithoutAQueueRemainsANoop(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd != nil {
		t.Fatal("empty enter without queued messages should not send a request")
	}
	if got.composer.Value() != "" || got.queuedMessages != 0 {
		t.Fatalf("empty enter changed idle composer state: value=%q queued=%d", got.composer.Value(), got.queuedMessages)
	}
}

func TestServerInitiatedRunReArmsGenerationAndEsc(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()

	// A settled run reads as idle…
	m.applyProtocol(protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1",
		Message: &apiMessage{Role: "assistant", Text: "done"}})
	if m.isGenerating() {
		t.Fatal("assistant.completed should mark the terminal idle")
	}

	// …until the server starts a follow-up run on its own (inbox drain at
	// settle, goal loop, inter-agent send). That run must be cancellable too.
	m.applyProtocol(protocolMessage{Type: "event", Event: "run.started", AgentID: "agent-1"})
	if !m.isGenerating() {
		t.Fatal("run.started must mark the follow-up generation live")
	}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	got := updated.(model)
	if cmd == nil || !strings.Contains(got.status, "Stopping") {
		t.Fatalf("esc during a server-initiated run should cancel, status=%q", got.status)
	}
}

func TestUpOnEmptyComposerPullsQueuedMessageBackForEditing(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "tpyo fix me"}}
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", AgentID: "agent-1",
		Tool: "elixir_repl", CallID: "call-1", Code: "Process.sleep(1000)"})

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("up on an empty composer with a queued inbox should request an unqueue")
	}

	got.applyProtocol(protocolMessage{Type: "event", Event: "inbox.popped", AgentID: "agent-1", QueueCount: 0, Index: 0})
	if got.queuedMessages != 0 || len(got.queuedInbox) != 0 {
		t.Fatalf("queued rows = %#v (count %d), want popped row removed", got.queuedInbox, got.queuedMessages)
	}
}

func TestTodoUpdatesPinEachItemAboveTheComposer(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()
	heightWithout := m.conversation.Height

	m.applyProtocol(protocolMessage{Type: "event", Event: "todos.updated", AgentID: "agent-1",
		Todos: []todoItem{{Task: "parse config", Done: true}, {Task: "wire supervisor"}, {Task: "add tests"}}})

	if m.conversation.Height != heightWithout-3 {
		t.Fatalf("height = %d, want rows reserved for the plan items", m.conversation.Height)
	}
	view := xansi.Strip(m.View())
	for _, want := range []string{"✓ parse config", "● wire supervisor", "○ add tests"} {
		if !strings.Contains(view, want) {
			t.Fatalf("the todo block should backfill the finished item above the current one, missing %q: %q", want, view)
		}
	}
	if strings.Contains(view, "TODO ·") {
		t.Fatalf("TODO header should not appear in the plan: %q", view)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "todos.updated", AgentID: "agent-1"})
	if m.conversation.Height != heightWithout {
		t.Fatalf("height = %d, want the rows returned when todos clear", m.conversation.Height)
	}
}

func TestMessageHistoryNavigatesAtTextareaBoundariesAndRestoresDraft(t *testing.T) {
	m := testModel()
	m.loading = false
	m.userHistory = []string{"oldest", "newest\nmessage"}
	m.composer.SetValue("draft\nthat must survive")
	m.composer, _ = m.composer.Update(tea.KeyMsg{Type: tea.KeyDown})
	m.syncComposerHeight()

	// Up within a multiline draft edits the draft rather than entering history.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	insideDraft := updated.(model)
	if insideDraft.composer.Value() != "draft\nthat must survive" || insideDraft.historyPosition != -1 {
		t.Fatalf("up inside draft = value:%q history position:%d", insideDraft.composer.Value(), insideDraft.historyPosition)
	}

	insideDraft.composer.CursorStart()
	updated, _ = insideDraft.Update(tea.KeyMsg{Type: tea.KeyUp})
	got := updated.(model)
	if got.composer.Value() != "newest\nmessage" || got.composer.Height() != 2 {
		t.Fatalf("first history entry = value:%q height:%d", got.composer.Value(), got.composer.Height())
	}

	// The recalled entry is multiline: the first ↑ walks the cursor inside it
	// (so it stays editable) and only the second reaches the older entry.
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyUp})
	got = updated.(model)
	if got.composer.Value() != "newest\nmessage" {
		t.Fatalf("up inside a recalled entry must move the cursor, got %q", got.composer.Value())
	}
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyUp})
	got = updated.(model)
	if got.composer.Value() != "oldest" {
		t.Fatalf("second history entry = %q, want oldest", got.composer.Value())
	}

	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyUp})
	if got = updated.(model); got.composer.Value() != "oldest" {
		t.Fatalf("up at oldest should clamp, got %q", got.composer.Value())
	}

	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyDown})
	got = updated.(model)
	if got.composer.Value() != "newest\nmessage" {
		t.Fatalf("down should move forward, got %q", got.composer.Value())
	}

	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyDown})
	got = updated.(model)
	if got.composer.Value() != "draft\nthat must survive" || got.historyPosition != -1 || got.composer.Height() != 2 {
		t.Fatalf("restored draft = value:%q position:%d height:%d", got.composer.Value(), got.historyPosition, got.composer.Height())
	}
}

func TestSentMessageIsImmediatelyAvailableInHistory(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("send me again")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	sent := updated.(model)
	sent.conversation.GotoTop()
	updated, _ = sent.Update(tea.KeyMsg{Type: tea.KeyUp})
	if got := updated.(model).composer.Value(); got != "send me again" {
		t.Fatalf("recalled sent message = %q", got)
	}
}

// Arrows drive composer history, never transcript scrolling: even with a fully
// scrollable transcript, ↑ recalls the last sent message and leaves the
// viewport put. Scrolling is PgUp/PgDn. (Regressed in v0.2.13, which routed
// empty-composer arrows to the transcript viewport.)
func TestEmptyComposerArrowsNavigateHistoryNotScroll(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 60, 10
	m.messages = []message{
		{role: "You", body: "recall me"},
		{role: "Brood", body: strings.Repeat("conversation line\n", 24)},
	}
	m.syncUserHistory()
	m.resize()

	if !m.conversation.AtBottom() {
		t.Fatalf("conversation should begin at its bottom, offset=%d", m.conversation.YOffset)
	}
	offsetBefore := m.conversation.YOffset

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	got := updated.(model)
	if got.composer.Value() != "recall me" {
		t.Fatalf("up should recall the last sent message, got %q", got.composer.Value())
	}
	if got.conversation.YOffset != offsetBefore {
		t.Fatalf("up must navigate history, not scroll: offset %d -> %d", offsetBefore, got.conversation.YOffset)
	}

	// PgUp remains the transcript scroll affordance.
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyPgUp})
	scrolled := updated.(model)
	if scrolled.conversation.YOffset >= offsetBefore {
		t.Fatalf("PgUp should scroll the transcript, offset %d -> %d", offsetBefore, scrolled.conversation.YOffset)
	}
}

// Regression: the transcript-scroll branch must not swallow ↑ when a message
// is queued. Before the queuedMessages guard, any scrollable transcript (the
// common case) made ↑ scroll instead of recalling the queued message.
func TestUpRecallsQueuedMessageEvenWhenTranscriptCanScroll(t *testing.T) {
	m, writer := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.width, m.height = 60, 10
	m.messages = []message{
		{role: "You", body: "history entry"},
		{role: "Brood", body: strings.Repeat("conversation line\n", 24)},
	}
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "tpyo fix me"}}
	m.resize()
	if m.conversation.AtTop() {
		t.Fatal("precondition: the transcript must be scrollable (not at top)")
	}
	offsetBefore := m.conversation.YOffset

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	got := updated.(model)
	runCmd(cmd)
	if got.conversation.YOffset != offsetBefore {
		t.Fatalf("up must recall the queued message, not scroll: offset %d -> %d", offsetBefore, got.conversation.YOffset)
	}
	if writer.requested("conversation.unqueue") == "" {
		t.Fatal("up with a queued message should request conversation.unqueue even when the transcript can scroll")
	}
}

func TestUpUnqueuesBeforeUnsteeringWhenBothExist(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.queuedInbox = []message{{role: "Queued", body: "queued first"}}
	m.queuedMessages = 1
	m.steerInbox = []message{{role: "Steering", body: "steered first"}}
	m.steerCount = 1

	_, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyUp})
	if !consumed {
		t.Fatal("up with queued messages must be consumed")
	}
	runCmd(cmd)
	if writer.requested("conversation.unqueue") == "" || writer.requested("conversation.unsteer") != "" {
		t.Fatalf("expected conversation.unqueue first, got unqueue=%q unsteer=%q", writer.requested("conversation.unqueue"), writer.requested("conversation.unsteer"))
	}
}

func TestUpAndShiftUpUnsteerWhenOnlySteeredMessagesExist(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.steerInbox = []message{{role: "Steering", body: "take this back"}}
	m.steerCount = 1

	_, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyUp})
	if !consumed {
		t.Fatal("up with a steer must be consumed when queuedInbox is empty")
	}
	runCmd(cmd)
	if writer.requested("conversation.unsteer") == "" {
		t.Fatal("up on empty composer with only steered messages should request conversation.unsteer")
	}

	m2, writer2 := recordingModel()
	m2.loading = false
	m2.activeAgentID = "agent-1"
	m2.steerInbox = []message{{role: "Steering", body: "take this back"}}
	m2.steerCount = 1

	_, cmd2, consumed2 := m2.handleKey(tea.KeyMsg{Type: tea.KeyShiftUp})
	if !consumed2 {
		t.Fatal("shift+up with a steer must be consumed")
	}
	runCmd(cmd2)
	if writer2.requested("conversation.unsteer") == "" {
		t.Fatal("shift+up should request conversation.unsteer")
	}
}

func TestInboxUnsteeredMovesSteerBackToQueue(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.steerInbox = []message{{role: "Steering", body: "take this back"}}
	m.steerCount = 1
	m.applyProtocol(protocolMessage{
		Type:         "event",
		Event:        "inbox.unsteered",
		SteerCount:   0,
		QueueCount:   1,
		QueuedInbox:  []apiMessage{{Role: "user", Text: "take this back"}},
		SteeredInbox: []apiMessage{},
	})
	if userSteerCount(m.steerInbox) != 0 {
		t.Fatalf("steer inbox = %#v", m.steerInbox)
	}
	if len(m.queuedInbox) != 1 || m.queuedInbox[0].body != "take this back" {
		t.Fatalf("queue = %#v", m.queuedInbox)
	}
}

func TestSendWithPendingSteerQueuesInsteadOfAppendingToTranscript(t *testing.T) {
	m, _ := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = false
	m.generationStarted = time.Time{}
	m.steerInbox = []message{{role: "Steering", body: "steered first"}}
	m.steerCount = 1
	m.composer.SetValue("queued second")

	next, cmd := m.sendMessage("queued second")
	if cmd == nil {
		t.Fatal("expected conversation.send command")
	}
	if len(next.messages) != 0 {
		t.Fatalf("expected no optimistic transcript row when steerInbox is non-empty, got %#v", next.messages)
	}
	if len(next.queuedInbox) != 1 || next.queuedInbox[0].body != "queued second" {
		t.Fatalf("expected queuedInbox to hold sent message, got %#v", next.queuedInbox)
	}
}

func TestSendWhileActiveRosterAgentRunningQueuesWithoutGenerationStarted(t *testing.T) {
	m, _ := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = false
	m.generationStarted = time.Time{}
	m.agents = []agentSummary{{ID: "agent-1", Status: "running"}}
	m.composer.SetValue("wait in queue")

	next, cmd := m.sendMessage("wait in queue")
	if cmd == nil {
		t.Fatal("expected conversation.send command")
	}
	if len(next.messages) != 0 {
		t.Fatalf("expected no optimistic transcript row while active agent is running, got %#v", next.messages)
	}
	if len(next.queuedInbox) != 1 || next.queuedInbox[0].body != "wait in queue" {
		t.Fatalf("expected queuedInbox to hold sent message, got %#v", next.queuedInbox)
	}
}

func TestQueueSteerRecallEditSendSequenceNeverJumpsToTranscript(t *testing.T) {
	m, writer := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.width, m.height = 80, 24
	m.resize()

	// 1. Queue msg 1.
	m.composer.SetValue("msg 1")
	m, _ = m.sendMessage("msg 1")
	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    "agent-1",
		QueueCount: 1,
		Message:    &apiMessage{Role: "user", Text: "msg 1"},
	})

	// 2. Enter promotes msg 1 to steered.
	_, steerCmd1, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEnter})
	if !consumed {
		t.Fatal("expected Enter on empty composer to steer msg 1")
	}
	runCmd(steerCmd1)
	if writer.requested("conversation.steer") == "" {
		t.Fatal("expected conversation.steer request for msg 1")
	}
	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.steering",
		AgentID:    "agent-1",
		QueueCount: 0,
	})

	// Simulate run settling between turns while steered msg 1 is still pending.
	m.loading = false
	m.generationStarted = time.Time{}

	// 3. Queue msg 2 while steerInbox is non-empty.
	m.composer.SetValue("msg 2")
	m, _ = m.sendMessage("msg 2")
	if len(m.messages) != 0 {
		t.Fatalf("msg 2 jumped into transcript: %#v", m.messages)
	}
	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    "agent-1",
		QueueCount: 1,
		Message:    &apiMessage{Role: "user", Text: "msg 2"},
	})

	// 4. Enter promotes msg 2 to steered.
	_, steerCmd2, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyEnter})
	if !consumed {
		t.Fatal("expected Enter on empty composer to steer msg 2")
	}
	runCmd(steerCmd2)
	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.steering",
		AgentID:    "agent-1",
		QueueCount: 0,
	})
	if userSteerCount(m.steerInbox) != 2 || len(m.queuedInbox) != 0 {
		t.Fatalf("expected 2 steered and 0 queued, got steer=%#v queue=%#v", m.steerInbox, m.queuedInbox)
	}

	// 5. Up unsteers msg 2 back to queue, then Up unqueues msg 2 into composer.
	_, unsteerCmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyUp})
	if !consumed {
		t.Fatal("expected Up to unsteer when only steered messages exist")
	}
	runCmd(unsteerCmd)
	if writer.requested("conversation.unsteer") == "" {
		t.Fatal("expected conversation.unsteer request")
	}
	m.applyProtocol(protocolMessage{
		Type:         "event",
		Event:        "inbox.unsteered",
		AgentID:      "agent-1",
		SteerCount:   1,
		QueueCount:   1,
		SteeredInbox: []apiMessage{{Role: "user", Text: "msg 1"}},
		QueuedInbox:  []apiMessage{{Role: "user", Text: "msg 2"}},
	})

	_, unqueueCmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyUp})
	if !consumed {
		t.Fatal("expected Up to unqueue msg 2")
	}
	runCmd(unqueueCmd)
	if writer.requested("conversation.unqueue") == "" {
		t.Fatal("expected conversation.unqueue request")
	}
	result, _ := json.Marshal(map[string]any{"index": 0, "queue_count": 0, "text": "msg 2"})
	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "conversation.unqueue", agentID: "agent-1"})

	// 6. Edit and Enter sends msg 2 into queuedInbox (not m.messages).
	m.composer.SetValue("msg 2 edited")
	m, _ = m.sendMessage("msg 2 edited")
	if len(m.messages) != 0 {
		t.Fatalf("edited msg 2 jumped into transcript ahead of steered msg 1: %#v", m.messages)
	}
	if len(m.queuedInbox) != 1 || m.queuedInbox[0].body != "msg 2 edited" {
		t.Fatalf("expected edited msg 2 in queuedInbox, got %#v", m.queuedInbox)
	}
	m.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.queued",
		AgentID:    "agent-1",
		QueueCount: 1,
		Message:    &apiMessage{Role: "user", Text: "msg 2 edited"},
	})
	if len(m.queuedInbox) != 1 || len(m.steerInbox) != 1 || len(m.messages) != 0 {
		t.Fatalf("unexpected final state: messages=%#v steer=%#v queue=%#v", m.messages, m.steerInbox, m.queuedInbox)
	}
}

func TestEnterSteerPromotesOptimisticallyAndReconcilesWithoutDuplication(t *testing.T) {
	m, writer := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.width, m.height = 80, 24
	m.resize()
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "steer immediately"}}

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("expected conversation.steer command")
	}
	if len(got.steerInbox) != 1 || got.steerInbox[0].body != "steer immediately" || got.steerInbox[0].role != "Steering" {
		t.Fatalf("expected immediate optimistic promotion into steerInbox, got %#v", got.steerInbox)
	}
	if len(got.queuedInbox) != 0 || got.queuedMessages != 0 || got.steerCount != 1 {
		t.Fatalf("expected queuedInbox drained locally, got queue=%#v count=%d steerCount=%d", got.queuedInbox, got.queuedMessages, got.steerCount)
	}
	dock := xansi.Strip(got.renderPendingSection(6))
	if !strings.Contains(dock, "▸ steering next") {
		t.Fatalf("expected immediate steering next badge after Enter, got %q", dock)
	}

	// Fast response/event: run only the request command (not the 200ms tick).
	if got.queueSyncVisible {
		t.Fatal("syncing… must not be visible before 200ms")
	}

	// Server confirms via inbox.steering: must not duplicate or pop another item.
	got.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.steering",
		AgentID:    "agent-1",
		SteerCount: 1,
		QueueCount: 0,
	})
	if len(got.steerInbox) != 1 || got.steerCount != 1 || len(got.queuedInbox) != 0 {
		t.Fatalf("inbox.steering duplicated or corrupted steer state: steer=%#v queue=%#v", got.steerInbox, got.queuedInbox)
	}
	if got.queueSyncPending || got.queueSyncVisible {
		t.Fatalf("expected queue sync cleared on inbox.steering, got pending=%t visible=%t", got.queueSyncPending, got.queueSyncVisible)
	}

	// Stale 200ms tick arriving after settlement must not show syncing….
	afterStale, _ := got.Update(queueSyncTickMsg{seq: got.queueSyncSeq - 1})
	if afterStale.(model).queueSyncVisible {
		t.Fatal("stale queueSyncTickMsg must not reveal syncing…")
	}
	_ = writer
}

func TestEnterSteerTwoItemsDoesNotDoublePromoteAndRollsBackOnError(t *testing.T) {
	m, _ := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.queuedMessages = 2
	m.queuedInbox = []message{
		{role: "Queued", body: "first"},
		{role: "Queued", body: "second"},
	}

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if len(got.steerInbox) != 1 || got.steerInbox[0].body != "first" || len(got.queuedInbox) != 1 || got.queuedInbox[0].body != "second" {
		t.Fatalf("optimistic steer mismatch: steer=%#v queue=%#v", got.steerInbox, got.queuedInbox)
	}

	// Server inbox.steering arrives for "first": "second" must stay queued.
	got.applyProtocol(protocolMessage{
		Type:       "event",
		Event:      "inbox.steering",
		AgentID:    "agent-1",
		SteerCount: 1,
		QueueCount: 1,
	})
	if len(got.steerInbox) != 1 || got.steerInbox[0].body != "first" || len(got.queuedInbox) != 1 || got.queuedInbox[0].body != "second" {
		t.Fatalf("inbox.steering double-promoted: steer=%#v queue=%#v", got.steerInbox, got.queuedInbox)
	}

	// Now test error rollback on a second steer attempt.
	updated2, _ := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got2 := updated2.(model)
	if len(got2.steerInbox) != 2 || len(got2.queuedInbox) != 0 {
		t.Fatalf("second optimistic steer failed: steer=%#v queue=%#v", got2.steerInbox, got2.queuedInbox)
	}
	errPayload, _ := json.Marshal(map[string]string{"error": "cannot steer right now"})
	got2.applyResponse(protocolMessage{Result: errPayload}, requestContext{method: "conversation.steer", agentID: "agent-1"})
	if len(got2.steerInbox) != 1 || got2.steerInbox[0].body != "first" {
		t.Fatalf("expected rollback of steerInbox on error, got %#v", got2.steerInbox)
	}
	if len(got2.queuedInbox) != 1 || got2.queuedInbox[0].body != "second" || got2.queuedMessages != 1 {
		t.Fatalf("expected second restored to queuedInbox on error, got %#v (count=%d)", got2.queuedInbox, got2.queuedMessages)
	}
	if got2.queueSyncPending || got2.queueSyncVisible {
		t.Fatal("expected queue sync cleared on error response")
	}
}

func TestSlowQueueSyncShowsAndClearsSyncingIndicator(t *testing.T) {
	m, _ := recordingModel()
	m.activeAgentID = "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.width, m.height = 80, 24
	m.resize()
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "recall me"}}

	// Pressing Up issues conversation.unqueue and starts the 200ms sync timer.
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyUp})
	got := updated.(model)
	if cmd == nil {
		t.Fatal("expected command for conversation.unqueue")
	}
	if got.queueSyncVisible {
		t.Fatal("syncing… must not appear immediately before 200ms")
	}
	if dock := xansi.Strip(got.renderPendingSection(6)); strings.Contains(dock, "syncing…") {
		t.Fatalf("syncing… should not render before 200ms tick: %q", dock)
	}

	// Simulate the 200ms timer firing while the RPC is still in flight.
	ticked, _ := got.Update(queueSyncTickMsg{seq: got.queueSyncSeq})
	got = ticked.(model)
	if !got.queueSyncVisible {
		t.Fatal("expected queueSyncVisible after 200ms tick")
	}
	if dock := xansi.Strip(got.renderPendingSection(6)); !strings.Contains(dock, "syncing…") {
		t.Fatalf("expected syncing… in pending dock after 200ms, got %q", dock)
	}
	if notice, _ := got.systemSlot(time.Now()); notice != "syncing…" {
		t.Fatalf("expected syncing… in systemSlot after 200ms, got %q", notice)
	}

	// Reconciling response clears syncing… immediately.
	res, _ := json.Marshal(map[string]any{"index": 0, "queue_count": 0, "text": "recall me"})
	got.applyResponse(protocolMessage{Result: res}, requestContext{method: "conversation.unqueue", agentID: "agent-1"})
	if got.queueSyncPending || got.queueSyncVisible {
		t.Fatalf("expected syncing… cleared on response, got pending=%t visible=%t", got.queueSyncPending, got.queueSyncVisible)
	}
	if notice, _ := got.systemSlot(time.Now()); notice == "syncing…" {
		t.Fatalf("expected systemSlot cleared after response, got %q", notice)
	}
}
