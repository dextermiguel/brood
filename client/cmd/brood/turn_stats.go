package main

import (
	"fmt"
	"strings"
)

// turnStatsLine formats the response metrics carried by a live completion.
func turnStatsLine(meta *conversationPayload) string {
	if meta == nil {
		return ""
	}
	return responseMetricsLine(meta.TTFTMs, meta.DurationMs, turnOutputTokens(*meta))
}

// responseMetricsLine renders only the measurements; the indented, offset
// styling supplies the hierarchy without a conversation-like role label.
// Missing timing never degrades into a confident zero.
func responseMetricsLine(ttft, duration *int64, outputTokens int) string {
	parts := make([]string, 0, 3)
	if ttft != nil {
		parts = append(parts, "ttft "+formatMillis(*ttft))
	}
	if duration != nil {
		parts = append(parts, formatMillis(*duration))
		if outputTokens > 0 && *duration > 0 {
			rate := float64(outputTokens) * 1000 / float64(*duration)
			parts = append(parts, fmt.Sprintf("%.0f tok/s", rate))
		}
	}
	if len(parts) == 0 {
		return ""
	}
	return strings.Join(parts, " · ")
}

// clearResponseStats removes the settled row as soon as another run begins.
// Metrics are live turn feedback, not durable conversation content.
func (m *model) clearResponseStats() {
	for index := range m.messages {
		m.messages[index].responseStats = ""
	}
}

// turnOutputTokens prefers the per-round output counter and falls back to the
// usage accumulator, matching what exec mode reports.
func turnOutputTokens(meta conversationPayload) int {
	if meta.OutputTokens > 0 {
		return meta.OutputTokens
	}
	return meta.UsageOutputTokens
}

func formatMillis(ms int64) string {
	if ms < 1000 {
		return fmt.Sprintf("%dms", ms)
	}
	return fmt.Sprintf("%.1fs", float64(ms)/1000)
}
