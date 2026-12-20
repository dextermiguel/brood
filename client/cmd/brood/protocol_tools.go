package main

import (
	"strings"
	"time"
	"unicode/utf8"
)

func (m *model) onPermissionClassifierStarted(envelope protocolMessage) {
	if index := m.pendingToolRowIndex(envelope); index >= 0 {
		m.messages[index].safetyState = "reviewing"
		m.messages[index].toolDescription = envelope.Description
		m.toolActivity = "reviewing " + envelope.Tool
		m.refreshFollowingBottom()
	}
}

func (m *model) onPermissionClassifierCompleted(envelope protocolMessage) {
	if index := m.pendingToolRowIndex(envelope); index >= 0 {
		switch envelope.Outcome {
		case "approved":
			m.messages[index].safetyState = "approved"
		case "denied":
			m.messages[index].safetyState = "denied"
		default:
			m.messages[index].safetyState = "error"
		}
		m.refreshFollowingBottom()
	}
}

// bridgeCallIDPrefix marks a permission.approval.* CallID minted by the
// Claude Code provider's MCP bridge (server/lib/brood/server/claude_code/bridge.ex),
// rather than the Anthropic tool_use id the CLI's own stream uses for
// tool.started/tool.completed. The two id spaces are unrelated by
// construction, so a bridge event's CallID never exact-matches a row.
const bridgeCallIDPrefix = "bridge-"

// pendingToolRowIndex finds the in-flight tool row a permission.approval.*
// event belongs to. Most providers key their tool lifecycle events and their
// classifier events off the same call id, so an exact match is tried first
// and, for any ordinary event, is the only match attempted: adopting a row
// on a foreign or garbled call id would misattribute one call's verdict to
// another's row.
//
// A bridgeCallIDPrefix event is different: its id is known, by construction,
// to belong to a different namespace than every row's toolID, so an exact
// match is never possible for it. The bridge serves one eval at a time per
// connection, so falling back to the oldest unclaimed elixir_repl row
// recovers the correct row instead of the event being silently dropped and
// the rejection glyph never appearing.
func (m *model) pendingToolRowIndex(envelope protocolMessage) int {
	for index := range m.messages {
		if m.messages[index].toolID == envelope.CallID &&
			(m.messages[index].role == "ToolStreaming" || m.messages[index].role == "ToolRunning") {
			return index
		}
	}
	if !strings.HasPrefix(envelope.CallID, bridgeCallIDPrefix) {
		return -1
	}
	for index := range m.messages {
		if m.messages[index].toolName == envelope.Tool &&
			(m.messages[index].role == "ToolStreaming" || m.messages[index].role == "ToolRunning") {
			return index
		}
	}
	return -1
}

func (m *model) onToolCallDelta(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	m.toolActivity = "drafting " + envelope.Tool
	m.incomingChars += utf8.RuneCountInString(envelope.Code)
	for index := len(m.messages) - 1; index >= 0; index-- {
		if m.messages[index].role == "ToolStreaming" && m.messages[index].toolID == envelope.CallID {
			m.messages[index].code += envelope.Code
			m.messages[index].toolDescription = streamingElixirDescription(m.messages[index].code)
			m.refreshFollowingBottom()
			return
		}
	}
	m.messages = append(m.messages, message{role: "ToolStreaming", toolID: envelope.CallID, toolName: envelope.Tool, code: envelope.Code, toolDescription: streamingElixirDescription(envelope.Code), startedAt: time.Now()})
	m.refreshFollowingBottom()
}

// onToolDiscarded removes a still-forming card whose call the server dropped
// unexecuted (its round was cut off by the output token limit), so the turn
// never shows a phantom drafting tool.
func (m *model) onToolDiscarded(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	for index := len(m.messages) - 1; index >= 0; index-- {
		if m.messages[index].role == "ToolStreaming" && m.messages[index].toolID == envelope.CallID {
			m.messages = append(m.messages[:index], m.messages[index+1:]...)
			m.toolActivity = ""
			m.refreshFollowingBottom()
			return
		}
	}
}

func (m *model) onToolStarted(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	m.toolActivity = "running " + envelope.Tool
	for index := len(m.messages) - 1; index >= 0; index-- {
		if m.messages[index].role == "ToolStreaming" && m.messages[index].toolID == envelope.CallID {
			safetyState := m.messages[index].safetyState
			description := m.messages[index].toolDescription
			if description == "" {
				description = envelope.Description
			}
			m.messages[index] = message{role: "ToolRunning", toolID: envelope.CallID, toolName: envelope.Tool, code: envelope.Code, toolDescription: description, startedAt: time.Now(), safetyState: safetyState}
			m.refreshFollowingBottom()
			return
		}
	}
	// Defence in depth: a provider whose streamed argument deltas are keyed by
	// a different id than its tool lifecycle events would otherwise strand the
	// forming card and render the same call twice. Adopt the oldest unclaimed
	// streaming card for this tool instead of appending a second row.
	for index := range m.messages {
		if m.messages[index].role == "ToolStreaming" && m.messages[index].toolName == envelope.Tool {
			safetyState := m.messages[index].safetyState
			m.messages[index] = message{role: "ToolRunning", toolID: envelope.CallID, toolName: envelope.Tool, code: envelope.Code, toolDescription: envelope.Description, startedAt: time.Now(), safetyState: safetyState}
			m.refreshFollowingBottom()
			return
		}
	}

	m.incomingChars += utf8.RuneCountInString(envelope.Code) + utf8.RuneCountInString(envelope.Description)
	m.messages = append(m.messages, message{role: "ToolRunning", toolID: envelope.CallID, toolName: envelope.Tool, code: envelope.Code, toolDescription: envelope.Description, startedAt: time.Now()})
	m.refreshFollowingBottom()
}

func (m *model) onToolOutput(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	for index := len(m.messages) - 1; index >= 0; index-- {
		if m.messages[index].role == "ToolRunning" && m.messages[index].toolID == envelope.CallID {
			m.messages[index].body += envelope.Text
			m.refreshFollowingBottom()
			break
		}
	}
}

func (m *model) onToolCompleted(envelope protocolMessage) {
	if !m.acceptsLiveTurn() {
		return
	}
	m.toolActivity = ""
	matched := false
	for index := range m.messages {
		if (m.messages[index].role == "ToolRunning" || m.messages[index].role == "ToolStreaming") && m.messages[index].toolID == envelope.CallID {
			started := m.messages[index].startedAt
			duration := time.Duration(0)
			if !started.IsZero() {
				duration = time.Since(started)
			}
			role := toolRoleForStatus(envelope.Status)
			safetyState := ""
			if m.messages[index].safetyState == "denied" || m.messages[index].safetyState == "error" {
				safetyState = m.messages[index].safetyState
			}
			description := m.messages[index].toolDescription
			if description == "" {
				description = envelope.Description
			}
			m.messages[index] = message{role: role, toolID: envelope.CallID, toolName: envelope.Tool, code: envelope.Code, body: envelope.Output, toolDescription: description, safetyState: safetyState, startedAt: started, duration: duration, filesChanged: envelope.FilesChanged, linesChanged: envelope.LinesChanged, diff: encodeDiffFiles(envelope.Diff)}
			matched = true
			break
		}
	}
	if !matched {
		m.incomingChars += utf8.RuneCountInString(envelope.Code) + utf8.RuneCountInString(envelope.Description)
	}
	if envelope.Context != nil {
		m.applyContextAccounting(envelope.Context)
	}
	m.refreshFollowingBottom()
}
