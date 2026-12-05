package main

import (
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"
)

func TestTurnStatsLineRendersTtftDurationAndRate(t *testing.T) {
	ttft := int64(800)
	dur := int64(6200)
	got := turnStatsLine(&conversationPayload{
		TTFTMs:       &ttft,
		DurationMs:   &dur,
		OutputTokens: 254,
	})
	want := "ttft 800ms · 6.2s · 41 tok/s"
	if got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestTurnStatsLineOmitsAbsentTiming(t *testing.T) {
	if got := turnStatsLine(nil); got != "" {
		t.Fatalf("nil payload: %q", got)
	}
	if got := turnStatsLine(&conversationPayload{OutputTokens: 40}); got != "" {
		t.Fatalf("untimed payload: %q", got)
	}
}

func TestTurnStatsLineOmitsRateWhenDurationIsZero(t *testing.T) {
	dur := int64(0)
	got := turnStatsLine(&conversationPayload{DurationMs: &dur, OutputTokens: 40})
	if got != "0ms" {
		t.Fatalf("got %q", got)
	}
}

func TestTurnStatsLineFallsBackToUsageOutputTokens(t *testing.T) {
	dur := int64(1000)
	got := turnStatsLine(&conversationPayload{DurationMs: &dur, UsageOutputTokens: 25})
	if got != "1.0s · 25 tok/s" {
		t.Fatalf("got %q", got)
	}
}

func TestFormatMillis(t *testing.T) {
	if got := formatMillis(42); got != "42ms" {
		t.Fatalf("got %q", got)
	}
	if got := formatMillis(1800); got != "1.8s" {
		t.Fatalf("got %q", got)
	}
}

func TestAssistantCompletedStampsTurnStats(t *testing.T) {
	m := testModel()
	m.width = 80
	m.activeAgentID = "agent-1"
	ttft := int64(800)
	dur := int64(6200)
	m.onAssistantCompleted(protocolMessage{
		Type:    "event",
		Event:   "assistant.completed",
		AgentID: "agent-1",
		Message: &apiMessage{Role: "assistant", Text: "done"},
		Metadata: &conversationPayload{
			TTFTMs:       &ttft,
			DurationMs:   &dur,
			OutputTokens: 254,
		},
	})
	want := "ttft 800ms · 6.2s · 41 tok/s"
	if len(m.messages) != 1 || m.messages[0].responseStats != want {
		t.Fatalf("response stats = %#v, want %q", m.messages, want)
	}
	if transcript := xansi.Strip(m.transcript); !strings.Contains(transcript, "done\n    "+want) {
		t.Fatalf("response metrics are not inline beneath the assistant row: %q", transcript)
	}
	if !strings.Contains(m.transcript, offsetStyle.Render(want)) {
		t.Fatalf("response metrics do not use the offset color: %q", m.transcript)
	}
}

func TestAssistantCompletedDoesNotStampWhenTimingIsAbsent(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.onAssistantCompleted(protocolMessage{
		Type:     "event",
		Event:    "assistant.completed",
		AgentID:  "agent-1",
		Message:  &apiMessage{Role: "assistant", Text: "done"},
		Metadata: &conversationPayload{OutputTokens: 40},
	})
	if len(m.messages) != 1 || m.messages[0].responseStats != "" {
		t.Fatalf("absent timing still stamped stats: %#v", m.messages)
	}
}

func TestResponseMetricsDisappearWhenNextRunStarts(t *testing.T) {
	m := testModel()
	m.width = 80
	m.activeAgentID = "agent-1"
	duration := int64(2000)
	m.onAssistantCompleted(protocolMessage{
		AgentID:  "agent-1",
		Message:  &apiMessage{Role: "assistant", Text: "settled"},
		Metadata: &conversationPayload{DurationMs: &duration, OutputTokens: 50},
	})
	if !strings.Contains(xansi.Strip(m.transcript), "2.0s · 25 tok/s") {
		t.Fatalf("completion metrics missing: %q", xansi.Strip(m.transcript))
	}

	m.onRunStarted(protocolMessage{AgentID: "agent-1"})
	if strings.Contains(xansi.Strip(m.transcript), "tok/s") || m.messages[0].responseStats != "" {
		t.Fatalf("metrics survived the next run: %q", xansi.Strip(m.transcript))
	}
}

func TestSnapshotMetricsAreNotRestoredAsConversationContent(t *testing.T) {
	duration := int64(2000)
	messages := fromAPI([]apiMessage{{
		Role: "assistant", Text: "persisted",
		ResponseMetrics: &responseMetricsPayload{DurationMs: &duration, OutputTokens: 50},
	}})
	if len(messages) != 1 || messages[0].responseStats != "" {
		t.Fatalf("snapshot restored transient metrics: %#v", messages)
	}
}
