package main

import "testing"

func TestBlankConversationRejectsStaleCorrelatedSnapshot(t *testing.T) {
	m := model{activeAgentID: ""}
	request := requestContext{method: "conversation.get", agentID: "old-agent"}
	conversation := conversationPayload{AgentID: "old-agent"}

	if m.acceptsConversationResponse(request, conversation) {
		t.Fatal("blank terminal accepted a stale conversation.get response")
	}
}

func TestBlankConversationStillAcceptsUncorrelatedSnapshot(t *testing.T) {
	m := model{activeAgentID: ""}

	if !m.acceptsConversationResponse(requestContext{}, conversationPayload{AgentID: "agent"}) {
		t.Fatal("uncorrelated compatibility response was rejected")
	}
}
