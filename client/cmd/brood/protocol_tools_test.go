package main

import "testing"

func toolRowCount(m *model) int {
	count := 0
	for _, msg := range m.messages {
		switch msg.role {
		case "ToolStreaming", "ToolRunning", "ToolSuccess", "ToolFailure":
			count++
		}
	}
	return count
}

// A single tool call streams its arguments, starts, and completes. The forming
// card must become the completed card rather than leaving a second row behind.
func TestToolCallLifecycleRendersOneRow(t *testing.T) {
	m := &model{}

	m.onToolCallDelta(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "{\"code\":"})
	m.onToolStarted(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "1 + 1", Description: "Adding"})
	m.onToolCompleted(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "1 + 1", Status: "success", Output: "2"})

	if got := toolRowCount(m); got != 1 {
		t.Fatalf("expected 1 tool row, got %d: %+v", got, m.messages)
	}
	if m.messages[0].role != "ToolSuccess" {
		t.Fatalf("expected ToolSuccess, got %q", m.messages[0].role)
	}
}

// Regression: the Responses provider streamed argument deltas keyed by output
// item id while lifecycle events used the function call_id. The client must not
// render the same call twice when those ids disagree.
func TestToolCallWithMismatchedStreamingIDRendersOneRow(t *testing.T) {
	m := &model{}

	m.onToolCallDelta(protocolMessage{Tool: "elixir_repl", CallID: "fc_abc", Code: "{\"code\":"})
	m.onToolStarted(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "1 + 1", Description: "Adding"})
	m.onToolCompleted(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "1 + 1", Status: "success", Output: "2"})

	if got := toolRowCount(m); got != 1 {
		t.Fatalf("expected 1 tool row, got %d: %+v", got, m.messages)
	}
	if m.messages[0].role != "ToolSuccess" {
		t.Fatalf("expected ToolSuccess, got %q", m.messages[0].role)
	}
}

// Parallel calls each keep their own row, in arrival order.
func TestParallelToolCallsRenderDistinctRows(t *testing.T) {
	m := &model{}

	m.onToolCallDelta(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "a"})
	m.onToolCallDelta(protocolMessage{Tool: "elixir_repl", CallID: "call_2", Code: "b"})
	m.onToolStarted(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "a", Description: "First"})
	m.onToolStarted(protocolMessage{Tool: "elixir_repl", CallID: "call_2", Code: "b", Description: "Second"})
	m.onToolCompleted(protocolMessage{Tool: "elixir_repl", CallID: "call_2", Code: "b", Status: "success", Output: "2"})
	m.onToolCompleted(protocolMessage{Tool: "elixir_repl", CallID: "call_1", Code: "a", Status: "success", Output: "1"})

	if got := toolRowCount(m); got != 2 {
		t.Fatalf("expected 2 tool rows, got %d: %+v", got, m.messages)
	}
	if m.messages[0].toolID != "call_1" || m.messages[1].toolID != "call_2" {
		t.Fatalf("expected stable order call_1, call_2: %+v", m.messages)
	}
}
