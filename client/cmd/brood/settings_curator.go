package main

import (
	"encoding/json"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

type curatorPanel struct {
	open, pending           bool
	connectionID            uint64
	scroll                  int
	agentID, requestedAgent string
	retryAt                 time.Time
	superseded              int
	state                   *curatorState
	problem                 string
}

// Serialize reads and writes even when the panel is closed during a save.
// The normal protocol reader owns responses while the TUI is running.
func (m model) requestCurator(enabled *bool) (model, tea.Cmd) {
	if m.remoteGateway() || m.backend == nil {
		return m, nil
	}
	p := &m.curatorPanel
	if p.connectionID != m.backend.connectionID {
		*p = curatorPanel{connectionID: m.backend.connectionID}
	}
	p.open = true
	if p.pending && (enabled != nil || time.Now().Before(p.retryAt)) {
		return m, nil
	}
	// Ignore older replies after a retry or backend reset, even for the same agent.
	{
		b := m.backend
		b.pendingMu.Lock()
		for _, req := range b.pending {
			if req.method == "curator.get" || req.method == "curator.set" {
				p.superseded = max(p.superseded, req.sequence)
			}
		}
		b.pendingMu.Unlock()
	}
	p.pending, p.requestedAgent = true, m.activeAgentID
	p.retryAt = time.Now().Add(5 * time.Second)
	p.scroll, p.problem = 0, ""
	params := map[string]any{}
	if m.activeAgentID != "" {
		params["agent_id"] = m.activeAgentID
	}
	method := "curator.get"
	if enabled != nil {
		method = "curator.set"
		params["enabled"] = *enabled
	}
	return m, requestCmd(m.backend, method, params)
}

func (m *model) receiveCurator(msg protocolMessage, request requestContext) {
	p := &m.curatorPanel
	if !p.pending || request.agentID != p.requestedAgent || request.sequence <= p.superseded || p.connectionID != m.backend.connectionID {
		return
	}
	p.pending = false
	var result curatorRPCResponse
	switch {
	case msg.Error != "":
		p.problem = msg.Error
	case json.Unmarshal(msg.Result, &result) != nil:
		p.problem = "Invalid curator response"
	case result.Error != "":
		p.problem = result.Error
	case result.Curator == nil:
		p.problem = "Curator unavailable on this daemon"
	default:
		p.agentID = request.agentID
		p.state = result.Curator
	}
}

func (m model) handleCuratorKey(msg tea.KeyMsg) (model, tea.Cmd) {
	switch msg.String() {
	case "esc", "left":
		m.curatorPanel.open = false
	case "up":
		m.curatorPanel.scroll = max(0, m.curatorPanel.scroll-1)
	case "down":
		m.curatorPanel.scroll = min(len(m.curatorRows())-1, m.curatorPanel.scroll+1)
	case "r":
		return m.requestCurator(nil)
	case "e", "d":
		p := m.curatorPanel
		enable := msg.String() == "e"
		if p.state != nil && !p.pending && p.state.Enabled != enable {
			return m.requestCurator(&enable)
		}
	}
	return m, nil
}

func curatorValue(value *string, fallback string) string {
	if value == nil || *value == "" {
		return fallback
	}
	return strings.Join(strings.Fields(xansi.Strip(*value)), " ")
}

func (m model) curatorRows() []string {
	p := m.curatorPanel
	width := max(1, m.listWidth())
	rows := []string{}
	add := func(text string) { rows = append(rows, strings.Split(wrapPlain(text, width), "\n")...) }
	add("Automatic curator · all local agents")
	add("For all agents, background reviews send SOUL.md and excerpts of recent transcripts (including tool output) to Codex and use your quota.")
	add("")

	if p.pending {
		add("Waiting for daemon… Press r after 5 seconds to retry.")
		return rows
	}
	if p.problem != "" {
		add("Curator: " + curatorValue(&p.problem, "unavailable"))
	}
	if p.state == nil && p.problem == "" {
		add("Press r to refresh curator status.")
	}
	if p.state != nil {
		if m.backend != nil && m.backend.auth != nil {
			if codex, _ := m.backend.auth.provider("codex"); !codex.Configured {
				add("Codex not configured. Run codex login before enabling background jobs.")
			}
		}
		s := p.state
		add("Automatic curator: " + onOff(s.Enabled))

		if p.agentID != m.activeAgentID {
			add("Agent changed. Refresh for current status.")
			return rows
		}
		if p.agentID == "" {
			add("Open an agent to see run details.")
			return rows
		}
		add("")
		add("Agent: " + p.agentID)
		add("Running: " + onOff(s.Running))
		add("Last success: " + curatorValue(s.LastSuccess, "never"))
		add("Next run: " + curatorValue(s.NextRun, "not scheduled"))
		add("Last error: " + curatorValue(s.LastError, "none"))
	}
	return rows
}

func (m model) curatorView() string {
	p := m.curatorPanel
	hints := "r refresh · esc back · ↑/↓ scroll"
	if p.state != nil && !p.pending {
		if p.state.Enabled {
			hints = "d disable · " + hints
		} else {
			hints = "e enable · " + hints
		}
	}
	return m.overlayFrame(m.curatorRows(), p.scroll, hints, "settings", "memory")

}
