package main

import (
	"strings"
	"testing"
)

// The memo is keyed by message identity: a second derivation over unchanged
// messages must not re-render anything, and a streamed delta to the final row
// must re-render exactly that row.
func TestDeriveConversationReusesSettledRowsAcrossStreamedDeltas(t *testing.T) {
	renders := 0
	render := func(entry message) string { renders++; return "[" + entry.body + "]" }

	messages := []message{
		{role: "You", body: "hello"},
		{role: "Brood", body: "streaming rep"},
	}
	d, memo := deriveConversation(messages, nil, nil, render)
	if renders != 2 || len(d.entries) != 2 {
		t.Fatalf("initial derivation: renders=%d entries=%d", renders, len(d.entries))
	}

	renders = 0
	if _, memo = deriveConversation(messages, nil, memo, render); renders != 0 {
		t.Fatalf("unchanged messages re-rendered %d rows", renders)
	}

	// A streamed delta mutates only the final assistant row.
	messages[1].body = "streaming reply"
	d, memo = deriveConversation(messages, nil, memo, render)
	if renders != 1 {
		t.Fatalf("streamed delta re-rendered %d rows, want 1", renders)
	}
	if d.entries[1] != "[streaming reply]" || memo[1].rendered != "[streaming reply]" {
		t.Fatalf("delta row not refreshed: %q / %q", d.entries[1], memo[1].rendered)
	}

	// Shrinking the message list truncates the memo instead of leaking rows.
	if _, memo = deriveConversation(messages[:1], nil, memo, render); len(memo) != 1 {
		t.Fatalf("memo kept %d rows for 1 message", len(memo))
	}
}

// Hidden rows (blank reasoning renders to "") are memoized but excluded from
// the transcript so spacing math never sees phantom entries.
func TestDeriveConversationSkipsHiddenRowsButMemoizesThem(t *testing.T) {
	renders := 0
	render := func(entry message) string {
		renders++
		if entry.role == "Reasoning" {
			return ""
		}
		return entry.body
	}
	messages := []message{{role: "Reasoning", body: "   "}, {role: "Brood", body: "visible"}}
	d, memo := deriveConversation(messages, nil, nil, render)
	if len(d.entries) != 1 || d.entries[0] != "visible" {
		t.Fatalf("hidden row leaked into entries: %+v", d.entries)
	}
	renders = 0
	if _, _ = deriveConversation(messages, nil, memo, render); renders != 0 {
		t.Fatalf("hidden row not memoized: %d re-renders", renders)
	}
}

// Peer steering is durable conversation traffic and lands at the bottom of
// the transcript with a peer key; user steering stays in the pending dock.
func TestDeriveConversationInjectsPeerSteeringRows(t *testing.T) {
	render := func(entry message) string { return entry.body }
	steer := []message{
		{role: "Steering", body: "user steer stays in the dock"},
		{role: "PeerSteering", body: "[from: daemon]\n\npeer steer"},
	}
	d, _ := deriveConversation([]message{{role: "You", body: "hi"}}, steer, nil, render)
	if len(d.entries) != 2 {
		t.Fatalf("entries = %+v, want durable message + peer steer", d.entries)
	}
	if d.roles[1] != "PeerSteering" || d.peerKeys[1] == "" {
		t.Fatalf("peer steer row missing role/key: roles=%v keys=%v", d.roles, d.peerKeys)
	}
	if strings.Contains(strings.Join(d.entries, "\n"), "user steer stays in the dock") {
		t.Fatal("user steering leaked into the transcript")
	}
}

func TestTranscriptPaddingRows(t *testing.T) {
	cases := []struct{ lines, height, want int }{
		{3, 10, 7},
		{10, 10, 0},
		{15, 10, 0},
		{5, 0, 0},
	}
	for _, tc := range cases {
		if got := transcriptPaddingRows(tc.lines, tc.height); got != tc.want {
			t.Fatalf("transcriptPaddingRows(%d, %d) = %d, want %d", tc.lines, tc.height, got, tc.want)
		}
	}
}

// chromeRows is the single derivation point for the height budget: the
// viewport must always equal the window minus composer, chrome, and pending
// dock, and chrome must be invariant across transient protocol events apart
// from the live ticker's rows, which exist exactly while a run does.
func TestChromeRowsBudgetIsStableAcrossTransientStates(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	idleChrome := m.chromeRows()
	check := func(stage string) {
		if got, want := m.chromeRows(), idleChrome+m.activityRows(); got != want {
			t.Fatalf("%s: chromeRows = %d, want %d (only the live ticker may change chrome)", stage, got, want)
		}
		want := max(1, m.height-m.composerRows()-m.chromeRows()-m.pendingHeight())
		if m.conversation.Height != want {
			t.Fatalf("%s: viewport = %d, want budget %d", stage, m.conversation.Height, want)
		}
	}
	check("baseline")

	paused := goalPayload{Goal: "", GoalStatus: "paused"}
	m.applyProtocol(protocolMessage{Type: "event", Event: "run.started", AgentID: "agent-1"})
	check("run.started")
	m.applyProtocol(protocolMessage{Type: "event", Event: "assistant.failed", AgentID: "agent-1", Error: "boom"})
	check("assistant.failed")
	m.applyProtocol(protocolMessage{Type: "event", Event: "goal.updated", AgentID: "agent-1", Goal: &paused})
	check("goal.updated")
	m.applyProtocol(protocolMessage{Type: "error", Error: "compact failed"})
	check("request error")
}

// Span math must match the joined transcript: a "\n" between tool rows is
// the line break, not a phantom row. Over-counting that newline made
// clicks on later cards and on expanded REPL bodies hit the wrong tool.
func TestConversationEntrySpansMatchJoinedTranscript(t *testing.T) {
	d := conversationData{
		entries: []string{
			"✓ first tool",
			"✓ second tool\n  code line 1\n  code line 2",
			"✓ third tool",
		},
		roles: []string{"ToolSuccess", "ToolSuccess", "ToolSuccess"},
	}
	joined := renderConversation(d)
	lines := strings.Split(joined, "\n")
	spans := conversationEntrySpans(d)
	if len(spans) != 3 {
		t.Fatalf("spans = %d, want 3", len(spans))
	}
	if spans[0].start != 0 || spans[0].end != 1 {
		t.Fatalf("first span = %+v, want [0,1)", spans[0])
	}
	if spans[1].start != 1 || spans[1].end != 4 {
		t.Fatalf("second span = %+v, want [1,4)", spans[1])
	}
	if spans[2].start != 4 || spans[2].end != 5 {
		t.Fatalf("third span = %+v, want [4,5)", spans[2])
	}
	if spans[2].end != len(lines) {
		t.Fatalf("last span end %d != joined lines %d (%q)", spans[2].end, len(lines), joined)
	}

	prose := conversationData{
		entries: []string{"hello", "world"},
		roles:   []string{"You", "Brood"},
	}
	proseSpans := conversationEntrySpans(prose)
	if proseSpans[0] != (entrySpan{index: 0, start: 0, end: 1}) {
		t.Fatalf("prose first span = %+v", proseSpans[0])
	}
	if proseSpans[1] != (entrySpan{index: 1, start: 2, end: 3}) {
		t.Fatalf("prose second span = %+v, want a blank between turns", proseSpans[1])
	}
}
