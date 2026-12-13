package main

import (
	"fmt"
	"strings"
	"time"
)

// formatAgentRuntime is the shared fleet line: "N working · M idle".
// Telegram /daemon prints the same vocabulary for the daemon-wide roster.
func formatAgentRuntime(working, idle int) string {
	return fmt.Sprintf("%d working · %d idle", working, idle)
}

// formatWorkingCount is the top-bar fleet badge when at least one agent is
// working ("2 working"). Same word as formatAgentRuntime — never "active"
// or "running".
func formatWorkingCount(n int) string {
	return fmt.Sprintf("%d working", n)
}

func (m model) agentRuntimeSummary() string {
	live, idle, queued := 0, 0, 0
	for _, agent := range m.agents {
		if agent.Status == "inactive" {
			continue
		}
		// The footer describes this terminal's project, never the daemon's
		// other worktrees: a roster payload that arrived while the show-all
		// reveal was on must not inflate the counts of the scope in view.
		if !m.agentInScope(agent) {
			continue
		}
		if agent.Status == "running" || agent.Status == "compacting" {
			live++
		} else {
			idle++
		}
		queued += agent.QueueCount
	}
	summary := formatAgentRuntime(live, idle)
	var extras []string
	if queued > 0 {
		extras = append(extras, fmt.Sprintf("%d queued", queued))
	}
	if jobs := m.backgroundJobCount(); jobs > 0 {
		extras = append(extras, fmt.Sprintf("%d jobs", jobs))
	}
	if len(extras) == 0 {
		return summary
	}
	return summary + " · " + strings.Join(extras, " · ")
}

func (m model) activeAgentIsRunning() bool {
	if m.beamStatus() != "" {
		return false
	}
	if m.isGenerating() || m.activeCompacting() {
		return true
	}
	if m.activeAgentID == "" {
		return false
	}
	for _, agent := range m.agents {
		if agent.ID == m.activeAgentID {
			return agent.Status == "running" || agent.Status == "compacting"
		}
	}
	return false
}

func (m model) watchCount() int {
	if m.beamStatus() != "" {
		return 0
	}
	if len(m.agents) == 0 || m.showAllAgents {
		return len(m.schedules)
	}
	inScope := make(map[string]bool, len(m.agents))
	for _, agent := range m.agents {
		if m.agentInScope(agent) {
			inScope[agent.ID] = true
		}
	}
	count := 0
	for _, sched := range m.schedules {
		if inScope[sched.AgentID] {
			count++
		}
	}
	return count
}

func (m model) backgroundJobCount() int {
	if m.backendStopped {
		return 0
	}
	count := 0
	for _, agent := range m.agents {
		// "N jobs" reports work happening in the directory this terminal is
		// attached to. Another project's background job is that project's
		// business, even though one daemon runs both.
		if !m.agentInScope(agent) {
			continue
		}
		count += agent.BackgroundJobCount
	}
	return count
}

// beamStatus surfaces only the failure case: a healthy backend needs no badge.
func (m model) beamStatus() string {
	if m.backend == nil || m.backendStopped || strings.Contains(m.status, "Elixir backend stopped") {
		return "BEAM disconnected"
	}
	return ""
}

func (m model) isGenerating() bool { return m.loading && !m.generationStarted.IsZero() }

// latestThought extracts the newest complete **headline** from a streamed
// reasoning summary, so the ticker can show what the model is working on.
func latestThought(text string) string {
	thought := ""
	for remaining := text; ; {
		start := strings.Index(remaining, "**")
		if start < 0 {
			break
		}
		rest := remaining[start+2:]
		end := strings.Index(rest, "**")
		if end < 0 {
			break
		}
		if candidate := strings.TrimSpace(rest[:end]); candidate != "" {
			thought = candidate
		}
		remaining = rest[end+2:]
	}
	return thought
}

// generationStatusParts splits the status into the ticker's layout segments:
// spinner+label, elapsed, and tokens, so the renderer can drop tokens before
// elapsed under narrow widths.
func (m model) generationStatusParts(now time.Time) (base, elapsed, tokens string) {
	full := m.generationStatus(now)
	parts := strings.SplitN(full, " · ", 3)
	if len(parts) != 3 {
		return full, "", ""
	}
	return parts[0], parts[1], parts[2]
}

func (m model) generationStatus(now time.Time) string {
	// The ticker reports coarse state only — "Coding…" while a tool call is
	// drafted or running, "Thinking…" otherwise. While the reply streams there
	// is no label at all: the arriving text is its own status.
	label := "Thinking…"
	switch {
	case m.receiving:
		label = ""
	case m.toolActivity != "":
		label = "Coding…"
	}
	// Whole seconds so the elapsed time ticks steadily instead of jittering.
	elapsed := now.Sub(m.generationStarted).Round(time.Second)
	tokens := "↓ " + formatTokens((m.incomingChars+3)/4) + " tokens"
	if label == "" {
		return fmt.Sprintf("%s · %s · %s", spinnerFrames[m.spinnerFrame], elapsed, tokens)
	}
	return fmt.Sprintf("%s %s · %s · %s", spinnerFrames[m.spinnerFrame], label, elapsed, tokens)
}

func formatTokens(count int) string {
	if count < 1000 {
		return fmt.Sprintf("%d", count)
	}
	return strings.TrimSuffix(fmt.Sprintf("%.1f", float64(count)/1000), ".0") + "k"
}

// statusSummary is the one-line answer to `/status`: the active agent and the
// settings that shape its next run - model, permission mode, effort, fast mode,
// and context usage - reusing the same token formatting as the context bar.
func (m model) statusSummary() string {
	if m.activeAgentID == "" {
		return "No active agent"
	}

	parts := []string{m.activeAgentID}

	if m.provider != "" && m.model != "" {
		parts = append(parts, m.provider+"/"+m.model)
	}

	mode := m.permissionMode
	if mode == "" {
		mode = "auto"
	}
	parts = append(parts, "permission "+strings.ReplaceAll(mode, "_", "-"))

	effort := m.effort
	if effort == "" {
		effort = "medium"
	}
	parts = append(parts, "effort "+effort)

	fast := "off"
	if m.fastMode {
		fast = "on"
	}
	parts = append(parts, "fast "+fast)
	if m.orchestrator {
		parts = append(parts, "orchestrator")
	}

	if m.contextUsedKnown && m.contextLimit > 0 {
		ctx := formatTokens(m.contextUsed) + "/" + formatTokens(m.contextLimit)
		if m.contextUsedPctKnown {
			ctx += fmt.Sprintf(" (%.0f%%)", m.contextUsedPct)
		}
		parts = append(parts, ctx)
	}

	return strings.Join(parts, " · ")
}

func goalStatusLine(goal, status string, turns int) string {
	if goal == "" || status == "" || status == "none" {
		return "No standing goal · /goal <text> to set one"
	}
	label := status
	if status == "active" && turns > 0 {
		label = fmt.Sprintf("active · turn %d", turns)
	}
	return fmt.Sprintf("Goal (%s): %s", label, goal)
}
