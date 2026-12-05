package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// attachedModel is a terminal sitting in agent-1 with agent-2 running in the
// background, plus a pending agents.list request whose response reconciles the
// roster from the server's durable unread state.
func attachedModel() (model, *recordingWriter) {
	m, writer := recordingModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.agents = []agentSummary{{ID: "agent-1", Name: "one"}, {ID: "agent-2", Name: "two"}}
	m.backend.pending = map[string]requestContext{"list": {method: "agents.list", sequence: 99}}
	return m, writer
}

// reconcileRoster delivers the durable server view: the server sets unread on
// every finalized turn, so both agents come back unread until a read is
// acknowledged.
func reconcileRoster(m model, unreadAgents ...string) model {
	summaries := make([]agentSummary, 0, 2)
	for _, id := range []string{"agent-1", "agent-2"} {
		summary := agentSummary{ID: id, Name: id}
		for _, unread := range unreadAgents {
			if unread == id {
				summary.Unread = 1
			}
		}
		summaries = append(summaries, summary)
	}
	result, _ := json.Marshal(map[string]any{"agents": summaries})
	m.applyProtocol(protocolMessage{Type: "response", ID: "list", Result: result})
	return m
}

// A turn finalizing in the conversation on screen must never surface as unread
// for that agent: not as a roster badge, not in the footer total, and not via
// the next-unread shortcut. Every finalization shape has to acknowledge the
// durable read marker, including completions without a message payload,
// cancellations, failures, an idle Brood.ask, and turns that finalize while the
// agent-list overlay covers the transcript.
func TestFinalizedTurnsInTheViewedConversationNeverSurfaceUnread(t *testing.T) {
	cases := []struct {
		name      string
		envelope  protocolMessage
		agentList bool
	}{
		{
			name:     "completed with a message payload",
			envelope: protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1", Message: &apiMessage{Role: "assistant", Text: "done"}},
		},
		{
			name:     "completed without a message payload",
			envelope: protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1"},
		},
		{
			name:      "completed under the agent list overlay",
			envelope:  protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1", Message: &apiMessage{Role: "assistant", Text: "done"}},
			agentList: true,
		},
		{
			name:     "cancelled",
			envelope: protocolMessage{Type: "event", Event: "assistant.cancelled", AgentID: "agent-1"},
		},
		{
			name:     "failed",
			envelope: protocolMessage{Type: "event", Event: "assistant.failed", AgentID: "agent-1", Error: "provider stream closed"},
		},
		{
			name: "idle ask question pending",
			envelope: protocolMessage{Type: "event", Event: "question.pending", AgentID: "agent-1", Question: &questionPayload{
				Questions: []askQuestion{{Question: "which?", Options: []questionOption{{Label: "a"}, {Label: "b"}}}},
			}},
		},
		{
			name:     "secret request pending",
			envelope: protocolMessage{Type: "event", Event: "secret.pending", AgentID: "agent-1", Secret: &secretPayload{Name: "EXA_API_KEY"}},
		},
	}

	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			m, writer := attachedModel()
			m.showAgentList = testCase.agentList

			updated, cmd := m.Update(protocolEnvelopeMsg{testCase.envelope})
			watching := updated.(model)
			runCmd(cmd)
			if line := writer.requested("conversation.read"); !strings.Contains(line, `"agent_id":"agent-1"`) {
				t.Fatalf("finalizing the viewed conversation should acknowledge the durable read marker, requests: %#v", writer.lines)
			}

			// The server still reports the agent unread until the
			// acknowledgement lands; reconciliation must not badge it.
			watching = reconcileRoster(watching, "agent-1", "agent-2")
			if got := watching.unreadCount(watching.agents[0]); got != 0 {
				t.Fatalf("viewed agent unread badge = %d, want 0", got)
			}
			if got := watching.unreadMessageCount(); got != 1 {
				t.Fatalf("footer unread total = %d, want 1 (the background agent only)", got)
			}
			index, ok := watching.nextUnreadAgent()
			if !ok || watching.agents[index].ID != "agent-2" {
				t.Fatalf("next-unread shortcut = %v/%d, want the background agent", ok, index)
			}

			// Leaving for the background agent must not resurrect the read
			// conversation from a roster snapshot that predates the ack.
			switched, _ := watching.openAgent(1)
			switched = reconcileRoster(switched, "agent-1")
			if got := switched.unreadCount(switched.agents[0]); got != 0 {
				t.Fatalf("agent the user watched finish badges unread after switching away: %d", got)
			}
			if got := switched.unreadMessageCount(); got != 0 {
				t.Fatalf("footer unread total after switching away = %d, want 0", got)
			}
		})
	}
}

// A later finalized turn in a conversation the terminal has left is genuinely
// unread again, even though its read was acknowledged while it was open.
func TestBackgroundFinalizationAfterAnAcknowledgedReadBadgesAgain(t *testing.T) {
	m, writer := attachedModel()

	completed := protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1", Message: &apiMessage{Role: "assistant", Text: "done"}}
	updated, cmd := m.Update(protocolEnvelopeMsg{completed})
	watching := updated.(model)
	runCmd(cmd)
	if writer.requested("conversation.read") == "" {
		t.Fatal("the watched reply should have been acknowledged")
	}

	switched, _ := watching.openAgent(1)
	switched.displayedAgentID = "agent-2"
	switched.applyProtocol(completed)
	if got := switched.unreadCount(switched.agents[0]); got != 1 {
		t.Fatalf("a new turn in a conversation the user left should badge unread, got %d", got)
	}
	switched = reconcileRoster(switched, "agent-1")
	if got := switched.unreadCount(switched.agents[0]); got != 1 {
		t.Fatalf("roster reconciliation should keep the background unread badge, got %d", got)
	}
	if got := switched.unreadMessageCount(); got != 1 {
		t.Fatalf("footer unread total = %d, want 1", got)
	}
}

// An archived agent that finalizes a turn must not badge unread, even when
// the roster later reconciles a stale server unread flag.
func TestArchivedAgentFinalizationDoesNotBadgeUnread(t *testing.T) {
	m, writer := attachedModel()
	m.agents[1].Archived = true

	updated, cmd := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-2", Message: &apiMessage{Role: "assistant", Text: "late reply"}}})
	watching := updated.(model)
	runCmd(cmd)
	if line := writer.requested("conversation.read"); line != "" {
		t.Fatalf("an archived finalization must not move any read marker: %q", line)
	}
	if got := watching.unreadCount(watching.agents[1]); got != 0 {
		t.Fatalf("archived agent unread = %d, want 0", got)
	}
	if watching.agents[1].Unread != 0 {
		t.Fatalf("bumpUnread must not set Unread on an archived agent, got %d", watching.agents[1].Unread)
	}

	// A roster snapshot that still carries the durable marker must not
	// resurrect the badge for an archived conversation.
	summaries := []agentSummary{
		{ID: "agent-1", Name: "agent-1"},
		{ID: "agent-2", Name: "agent-2", Archived: true, Unread: 1},
	}
	result, _ := json.Marshal(map[string]any{"agents": summaries})
	watching.applyProtocol(protocolMessage{Type: "response", ID: "list", Result: result})
	if got := watching.unreadCount(watching.agents[1]); got != 0 {
		t.Fatalf("reconciled archived unread = %d, want 0", got)
	}
	if got := watching.unreadMessageCount(); got != 0 {
		t.Fatalf("footer unread total = %d, want 0", got)
	}
	if _, ok := watching.nextUnreadAgent(); ok {
		t.Fatal("next-unread shortcut must not land on an archived agent")
	}
}

// A turn finalizing in another agent while the terminal watches agent-1 still
// marks that agent unread and never acknowledges a read for it.
func TestBackgroundAgentFinalizationStillMarksUnread(t *testing.T) {
	m, writer := attachedModel()

	updated, cmd := m.Update(protocolEnvelopeMsg{protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-2", Message: &apiMessage{Role: "assistant", Text: "background"}}})
	watching := updated.(model)
	runCmd(cmd)
	if line := writer.requested("conversation.read"); line != "" {
		t.Fatalf("a background finalization must not move any read marker: %q", line)
	}
	if got := watching.unreadCount(watching.agents[1]); got != 1 {
		t.Fatalf("background agent unread = %d, want 1", got)
	}
	watching = reconcileRoster(watching, "agent-2")
	if got := watching.unreadMessageCount(); got != 1 {
		t.Fatalf("footer unread total = %d, want 1", got)
	}
}

// A background conversation blocked on user input is unread the same way a
// finalized turn is: badge, footer total, and next-unread all see it, and a
// later roster snapshot must not drop the optimistic flag.
func TestBackgroundPendingInputMarksUnread(t *testing.T) {
	cases := []struct {
		name     string
		envelope protocolMessage
	}{
		{
			name: "clarifying question",
			envelope: protocolMessage{Type: "event", Event: "question.pending", AgentID: "agent-2", Question: &questionPayload{
				Questions: []askQuestion{{Question: "which?", Options: []questionOption{{Label: "a"}, {Label: "b"}}}},
			}},
		},
		{
			name:     "secret request",
			envelope: protocolMessage{Type: "event", Event: "secret.pending", AgentID: "agent-2", Secret: &secretPayload{Name: "EXA_API_KEY"}},
		},
	}

	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			m, writer := attachedModel()

			updated, cmd := m.Update(protocolEnvelopeMsg{testCase.envelope})
			watching := updated.(model)
			runCmd(cmd)
			if line := writer.requested("conversation.read"); line != "" {
				t.Fatalf("pending input in a background conversation must not move any read marker: %q", line)
			}
			if got := watching.unreadCount(watching.agents[1]); got != 1 {
				t.Fatalf("background pending-input unread = %d, want 1", got)
			}
			if got := watching.unreadMessageCount(); got != 1 {
				t.Fatalf("footer unread total = %d, want 1", got)
			}
			index, ok := watching.nextUnreadAgent()
			if !ok || watching.agents[index].ID != "agent-2" {
				t.Fatalf("next-unread shortcut = %v/%d, want the background agent", ok, index)
			}

			watching = reconcileRoster(watching, "agent-2")
			if got := watching.unreadCount(watching.agents[1]); got != 1 {
				t.Fatalf("roster reconciliation should keep the pending-input badge, got %d", got)
			}
		})
	}
}

// Opening the conversation that is waiting for input clears the badge, just
// like opening any other unread conversation.
func TestOpeningPendingInputConversationClearsUnread(t *testing.T) {
	m, _ := attachedModel()
	m.agents[1].Unread = 1

	if got := m.unreadMessageCount(); got != 1 {
		t.Fatalf("footer unread total before open = %d, want 1", got)
	}

	opened, _ := m.openAgent(1)
	opened.displayedAgentID = "agent-2"
	if got := opened.unreadCount(opened.agents[1]); got != 0 {
		t.Fatalf("opening a pending-input conversation should clear its badge, got %d", got)
	}
	if got := opened.unreadMessageCount(); got != 0 {
		t.Fatalf("footer unread total after open = %d, want 0", got)
	}
	if _, ok := opened.nextUnreadAgent(); ok {
		t.Fatal("next-unread must not land on the conversation just opened")
	}
}

// Archived, Telegram, and subagent conversations waiting on input must not
// badge, promote into Active, or inflate the footer — same exclusions as a
// late assistant.completed.
func TestExcludedAgentsPendingInputDoesNotBadgeUnread(t *testing.T) {
	cases := []struct {
		name  string
		agent agentSummary
	}{
		{name: "archived", agent: agentSummary{ID: "agent-2", Name: "two", Archived: true}},
		{name: "telegram", agent: agentSummary{ID: "agent-2", Name: "two", ChannelOwner: "telegram"}},
		{name: "subagent", agent: agentSummary{ID: "agent-2", Name: "two", Subagent: true, ParentID: "agent-1"}},
	}

	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			m, writer := attachedModel()
			m.agents[1] = testCase.agent

			updated, cmd := m.Update(protocolEnvelopeMsg{protocolMessage{
				Type:    "event",
				Event:   "question.pending",
				AgentID: "agent-2",
				Question: &questionPayload{
					Questions: []askQuestion{{Question: "which?", Options: []questionOption{{Label: "a"}, {Label: "b"}}}},
				},
			}})
			watching := updated.(model)
			runCmd(cmd)
			if line := writer.requested("conversation.read"); line != "" {
				t.Fatalf("%s pending input must not move any read marker: %q", testCase.name, line)
			}
			if watching.agents[1].Unread != 0 {
				t.Fatalf("bumpUnread must not set Unread on a %s agent, got %d", testCase.name, watching.agents[1].Unread)
			}
			if got := watching.unreadCount(watching.agents[1]); got != 0 {
				t.Fatalf("%s unreadCount = %d, want 0", testCase.name, got)
			}
			if got := watching.unreadMessageCount(); got != 0 {
				t.Fatalf("footer unread total = %d, want 0", got)
			}
			if _, ok := watching.nextUnreadAgent(); ok {
				t.Fatalf("next-unread shortcut must not land on a %s agent", testCase.name)
			}
		})
	}
}
