package main

import (
	"encoding/base64"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"

	"golang.org/x/term"
)

type herdrReportState struct {
	state   string
	kind    string
	message string
}

type herdrReporter struct {
	writer  io.Writer
	mu      sync.Mutex
	closed  bool
	hasLast bool
	last    herdrReportState
}

func newHerdrReporterFromEnv() *herdrReporter {
	if !term.IsTerminal(int(os.Stderr.Fd())) {
		return nil
	}
	return newHerdrReporter(os.Stderr)
}

func newHerdrReporter(w io.Writer) *herdrReporter {
	if w == nil {
		return nil
	}
	return &herdrReporter{writer: w}
}

func formatOSC7501(s herdrReportState) string {
	parts := []string{
		"state=" + s.state,
		"app=brood",
	}
	if s.kind != "" {
		parts = append(parts, "kind="+s.kind)
	}
	if s.message != "" {
		parts = append(parts, "msg="+base64.StdEncoding.EncodeToString([]byte(s.message)))
	}
	return "\x1b]7501;" + strings.Join(parts, ":") + "\x1b\\"
}

func formatOSC7501Clear() string {
	return "\x1b]7501;state=clear:app=brood\x1b\\"
}

func (r *herdrReporter) Report(state herdrReportState) {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || r.writer == nil {
		return
	}
	if r.hasLast && r.last == state {
		return
	}
	r.hasLast = true
	r.last = state
	_, _ = fmt.Fprint(r.writer, formatOSC7501(state))
}

func (r *herdrReporter) Close() {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || r.writer == nil {
		return
	}
	r.closed = true
	_, _ = fmt.Fprint(r.writer, formatOSC7501Clear())
}

func (m model) herdrState() herdrReportState {
	switch {
	case len(m.pendingManualApprovals) > 0:
		return herdrReportState{state: "blocked", kind: "permission", message: "Waiting for approval"}
	case m.pendingQuestion != nil:
		return herdrReportState{state: "blocked", kind: "question", message: "Waiting for input"}
	case m.pendingSecret != nil:
		return herdrReportState{state: "blocked", kind: "auth", message: "Waiting for secret"}
	}

	if m.activeAgentID != "" {
		for _, agent := range m.agents {
			if agent.ID == m.activeAgentID {
				switch agent.Status {
				case "blocked":
					return herdrReportState{state: "blocked", kind: "question", message: "Waiting for input"}
				case "error":
					return herdrReportState{state: "error"}
				}
				break
			}
		}
	}

	if m.backendStopped {
		return herdrReportState{state: "error"}
	}

	if m.activeBranchWorking() {
		return herdrReportState{state: "working"}
	}

	return herdrReportState{state: "idle"}
}

func (m model) activeBranchWorking() bool {
	if m.activeAgentID == "" {
		return m.creatingAgent || m.isGenerating()
	}
	if m.creatingAgent || m.isGenerating() {
		return true
	}

	childrenByParent := make(map[string][]agentSummary)
	for _, agent := range m.agents {
		if agent.ID == m.activeAgentID && agent.Status == "running" {
			return true
		}
		if agent.Subagent && agent.ParentID != "" {
			childrenByParent[agent.ParentID] = append(childrenByParent[agent.ParentID], agent)
		}
	}

	visited := map[string]bool{m.activeAgentID: true}
	queue := []string{m.activeAgentID}
	for len(queue) > 0 {
		parentID := queue[0]
		queue = queue[1:]
		for _, child := range childrenByParent[parentID] {
			if child.Status == "running" {
				return true
			}
			if child.ID != "" && !visited[child.ID] {
				visited[child.ID] = true
				queue = append(queue, child.ID)
			}
		}
	}
	return false
}

func (m *model) reportHerdr() {
	if m.herdr == nil {
		return
	}
	m.herdr.Report(m.herdrState())
}
