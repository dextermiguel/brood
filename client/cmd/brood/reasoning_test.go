package main

import (
	"strings"
	"testing"
	"time"

	xansi "github.com/charmbracelet/x/ansi"
)

// Reasoning rows are durable transcript content on the server. Navigating away
// from an agent and back replaces the transcript with a snapshot, so the
// snapshot's reasoning rows must render exactly like the streamed ones.
func TestReasoningSurvivesMovingBetweenConversations(t *testing.T) {
	m := testModel()
	m.showThinking = true
	m.width, m.height = 80, 24
	m.resize()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"

	m.applyProtocol(protocolMessage{Type: "event", Event: "reasoning.part", AgentID: "agent-1"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "reasoning.delta", AgentID: "agent-1", Text: "**Tracing the supervisor tree**"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "assistant.delta", AgentID: "agent-1", Text: "found it"})

	// Switch to another agent, then come back to the stored transcript.
	m.activeAgentID = "agent-2"
	m.setConversation(conversationPayload{AgentID: "agent-2", Messages: []apiMessage{{Role: "user", Text: "hello"}}})
	m.activeAgentID = "agent-1"
	m.setConversation(conversationPayload{AgentID: "agent-1", Messages: []apiMessage{
		{Role: "reasoning", Text: "**Tracing the supervisor tree**"},
		{Role: "assistant", Text: "found it"},
	}})

	if len(m.messages) != 2 || m.messages[0].role != "Reasoning" || m.messages[0].body != "**Tracing the supervisor tree**" {
		t.Fatalf("messages after returning = %#v, want the reasoning row retained", m.messages)
	}
	if view := xansi.Strip(m.conversation.View()); !strings.Contains(view, "Tracing the supervisor tree") {
		t.Fatalf("transcript = %q, want the reasoning text rendered", view)
	}
}

func TestWhitespaceOnlyAssistantStreamDoesNotOpenBlankRow(t *testing.T) {
	m := testModel()
	m.loading = true
	m.applyProtocol(protocolMessage{Type: "event", Event: "assistant.delta", AgentID: "agent-1", Text: "\n\n"})

	if len(m.messages) != 0 {
		t.Fatalf("messages = %#v, want no blank assistant row", m.messages)
	}
}

func TestToolOnlyCompletionSettlesWithoutBlankAssistantRow(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.loading = true
	m.generationStarted = time.Now()
	m.applyProtocol(protocolMessage{Type: "event", Event: "assistant.completed", AgentID: "agent-1"})

	if len(m.messages) != 0 {
		t.Fatalf("messages = %#v, want no blank assistant row", m.messages)
	}
	if m.loading || !m.generationStarted.IsZero() {
		t.Fatalf("completion did not settle: loading=%v started=%v", m.loading, m.generationStarted)
	}
}

// A mid-run snapshot (the cancel response) must line up with the streamed rows
// instead of duplicating reasoning the screen already shows.
func TestMidRunSnapshotKeepsStreamedReasoningOnce(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.displayedAgentID = "agent-1"
	m.messages = []message{
		{role: "You", body: "fix the bug"},
		{role: "Reasoning", body: "**Tracing**"},
		{role: "ToolSuccess", toolName: "elixir_repl", code: "1 + 1", body: "2"},
		{role: "Reasoning"},
	}

	m.setConversation(conversationPayload{AgentID: "agent-1", Messages: []apiMessage{
		{Role: "user", Text: "fix the bug"},
		{Role: "reasoning", Text: "**Tracing**"},
		{Role: "tool", Tool: "elixir_repl", Code: "1 + 1", Status: "success", Output: "2"},
	}})

	reasoning := 0
	for _, entry := range m.messages {
		if entry.role == "Reasoning" && strings.TrimSpace(entry.body) != "" {
			reasoning++
		}
	}
	if reasoning != 1 || len(m.messages) != 4 {
		t.Fatalf("messages after mid-run snapshot = %#v, want no duplicated reasoning", m.messages)
	}
}
