package main

import (
	"encoding/json"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func staleTailSnapshot(tail string, tokens int) conversationPayload {
	return conversationPayload{
		AgentID:      "agent-a",
		Status:       "idle",
		InputTokens:  tokens,
		ContextLimit: 200_000,
		Messages: []apiMessage{
			{Role: "user", Text: "hello"},
			{Role: "assistant", Text: tail},
		},
	}
}

func applyConversationGet(m *model, payload conversationPayload) {
	raw, _ := json.Marshal(map[string]any{"conversation": payload})
	m.applyResponse(
		protocolMessage{Type: "response", Result: raw},
		requestContext{method: "conversation.get", agentID: payload.AgentID},
	)
}

// Leave the conversation for the roster and come back. Instant tail may paint
// the last cache, but the conversation.get that openAgent always sends is
// authoritative: newer persisted messages and token counts must replace it.
func TestReentryAppliesAuthoritativeGetOverStaleCache(t *testing.T) {
	m := testModel()
	m.loading = false
	m.agents = []agentSummary{{ID: "agent-a", Status: "idle"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(staleTailSnapshot("old tail", 12_000))

	list, _ := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
	m = list.(model)
	if !m.showAgentList {
		t.Fatal("precondition: left-arrow should open the agent list")
	}

	back, _ := m.openAgent(0)
	if last := back.messages[len(back.messages)-1]; last.body != "old tail" {
		t.Fatalf("cache should paint immediately, got %#v", rolesAndBodies(back.messages))
	}

	fresh := staleTailSnapshot("old tail", 48_000)
	fresh.Messages = append(fresh.Messages,
		apiMessage{Role: "user", Text: "and then"},
		apiMessage{Role: "assistant", Text: "new tail"},
	)
	applyConversationGet(&back, fresh)

	if last := back.messages[len(back.messages)-1]; last.body != "new tail" {
		t.Fatalf("authoritative get did not replace the stale tail: %#v", rolesAndBodies(back.messages))
	}
	if back.inputTokens != 48_000 {
		t.Fatalf("input tokens = %d, want the snapshot's 48000", back.inputTokens)
	}
}

// Events that land while the roster is open update the live transcript. Re-enter
// must not let the older cache wipe that tail while conversation.get is in flight.
func TestReentryDoesNotWipeEventsThatArrivedOnTheAgentList(t *testing.T) {
	m := testModel()
	m.loading = false
	m.agents = []agentSummary{{ID: "agent-a", Status: "idle"}}
	m.setConversation(staleTailSnapshot("old tail", 12_000))

	list, _ := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
	m = list.(model)
	m.applyEvent(protocolMessage{
		Event:   "message.created",
		AgentID: "agent-a",
		Message: &apiMessage{Role: "user", Text: "and then"},
	})
	m.applyEvent(protocolMessage{
		Event:   "message.created",
		AgentID: "agent-a",
		Message: &apiMessage{Role: "assistant", Text: "new tail"},
	})
	m.applyEvent(protocolMessage{
		Event:    "metadata.updated",
		AgentID:  "agent-a",
		Metadata: &conversationPayload{InputTokens: 48_000, ContextLimit: 200_000},
	})

	back, _ := m.openAgent(0)
	if last := back.messages[len(back.messages)-1]; last.body != "new tail" {
		t.Fatalf("stale cache wiped the live tail before get: %#v", rolesAndBodies(back.messages))
	}
	if back.inputTokens != 48_000 {
		t.Fatalf("tokens = %d after re-enter, want 48000 from the live metadata", back.inputTokens)
	}
}

// A sibling that finished a turn while this terminal was elsewhere must not
// reopen on the last-visit cache. Instant paint should already know the new
// tail, and conversation.get must not regress it.
func TestReentryShowsBackgroundTurnWithoutWaitingForADelta(t *testing.T) {
	m := testModel()
	m.loading = false
	m.agents = []agentSummary{{ID: "agent-a", Status: "idle"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(staleTailSnapshot("old tail", 12_000))

	away, _ := m.openAgent(1)
	away.setConversation(conversationPayload{AgentID: "agent-b", Status: "idle", Messages: []apiMessage{{Role: "user", Text: "other"}}})

	away.applyProtocol(protocolMessage{
		Event:   "message.created",
		AgentID: "agent-a",
		Message: &apiMessage{Role: "user", Text: "and then"},
	})
	away.applyProtocol(protocolMessage{
		Event:   "message.created",
		AgentID: "agent-a",
		Message: &apiMessage{Role: "assistant", Text: "new tail"},
	})
	away.applyProtocol(protocolMessage{
		Event:    "metadata.updated",
		AgentID:  "agent-a",
		Metadata: &conversationPayload{InputTokens: 48_000, ContextLimit: 200_000},
	})

	back, _ := away.openAgent(0)
	if last := back.messages[len(back.messages)-1]; last.body != "new tail" {
		t.Fatalf("background turn missing from instant tail: %#v", rolesAndBodies(back.messages))
	}
	if back.inputTokens != 48_000 {
		t.Fatalf("tokens = %d, want 48000 from the background metadata", back.inputTokens)
	}

	fresh := staleTailSnapshot("old tail", 48_000)
	fresh.Messages = append(fresh.Messages,
		apiMessage{Role: "user", Text: "and then"},
		apiMessage{Role: "assistant", Text: "new tail"},
	)
	applyConversationGet(&back, fresh)
	if last := back.messages[len(back.messages)-1]; last.body != "new tail" {
		t.Fatalf("get regressed the background tail: %#v", rolesAndBodies(back.messages))
	}
}

// Re-entering a still-running conversation must keep accepting stream deltas
// after the cached snapshot paints. A cache captured before the turn started
// used to look idle and drop the live tail until the user sent something.
func TestReentryKeepsLiveDeltasOnARunningConversation(t *testing.T) {
	idle := staleTailSnapshot("old tail", 12_000)
	running := idle
	running.Status = "running"
	running.Draft = "working"
	running.InputTokens = 20_000

	m := testModel()
	m.loading = false
	m.agents = []agentSummary{{ID: "agent-a", Status: "running"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(idle)

	away, _ := m.openAgent(1)
	away.setConversation(conversationPayload{AgentID: "agent-b", Status: "idle"})

	back, _ := away.openAgent(0)
	applyConversationGet(&back, running)
	back.applyEvent(protocolMessage{Event: "assistant.delta", AgentID: "agent-a", Text: " on it"})

	if last := back.messages[len(back.messages)-1]; last.role != "Brood" || last.body != "working on it" {
		t.Fatalf("live delta dropped after re-enter: %#v", rolesAndBodies(back.messages))
	}
	if back.inputTokens != 20_000 {
		t.Fatalf("tokens = %d, want the running snapshot", back.inputTokens)
	}
}

// metadata.updated for a background agent used to insert a stub cache with no
// messages. Opening that agent then painted an empty transcript over the
// last real view.
func TestMetadataUpdateDoesNotCreateAnEmptyConversationCache(t *testing.T) {
	m := testModel()
	m.loading = false
	m.agents = []agentSummary{{ID: "agent-a", Status: "idle"}, {ID: "agent-b", Status: "idle"}}
	m.setConversation(staleTailSnapshot("old tail", 12_000))

	away, _ := m.openAgent(1)
	away.setConversation(conversationPayload{AgentID: "agent-b", Status: "idle", Messages: []apiMessage{{Role: "user", Text: "other"}}})
	away.applyProtocol(protocolMessage{
		Event:    "metadata.updated",
		AgentID:  "agent-a",
		Metadata: &conversationPayload{ContextLimit: 200_000, Provider: "xai", Model: "grok-4.6"},
	})

	cached, ok := away.conversationCache["agent-a"]
	if ok && len(cached.Messages) == 0 && cached.Draft == "" && len(cached.LiveTools) == 0 {
		t.Fatalf("metadata.updated installed an empty cache stub: %+v", cached)
	}

	back, _ := away.openAgent(0)
	if len(back.messages) == 0 {
		t.Fatal("re-enter painted an empty stub cache")
	}
	if last := back.messages[len(back.messages)-1]; last.body != "old tail" {
		t.Fatalf("re-enter lost the last real tail: %#v", rolesAndBodies(back.messages))
	}
}
