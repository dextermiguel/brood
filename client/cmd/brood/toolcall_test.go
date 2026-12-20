package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestToolCallPrefixIconsCoverEveryLifecycleState(t *testing.T) {
	tests := []struct {
		name  string
		entry message
		icon  string
	}{
		{name: "streaming", entry: message{role: "ToolStreaming", code: `{"code":"1 + 1"}`}, icon: toolStreamingIcon},
		{name: "executing", entry: message{role: "ToolRunning", code: "1 + 1"}, icon: toolExecutingIcon},
		{name: "permission classification", entry: message{role: "ToolStreaming", code: `{"code":"1 + 1"}`, safetyState: "reviewing"}, icon: toolPermissionIcon},
		{name: "successful", entry: message{role: "ToolSuccess", code: "1 + 1"}, icon: toolSuccessIcon},
		{name: "failed", entry: message{role: "ToolFailure", code: "1 + 1"}, icon: toolFailureIcon},
		{name: "classifier denied", entry: message{role: "ToolFailure", code: "1 + 1", safetyState: "denied"}, icon: toolDeniedIcon},
	}

	seen := make(map[string]bool, len(tests))
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			row := xansi.Strip(renderToolCall(test.entry, 80, false))
			if !strings.HasPrefix(row, test.icon+" ") {
				t.Fatalf("tool row = %q, want %q prefix", row, test.icon)
			}
			if seen[test.icon] {
				t.Fatalf("icon %q is shared by multiple lifecycle states", test.icon)
			}
			seen[test.icon] = true
		})
	}
}

func TestPermissionClassifierMutatesExistingToolRowInPlace(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Code: `{"code":"1 + 1"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Description: "Calculating value"})

	if len(m.messages) != 1 || m.messages[0].safetyState != "reviewing" {
		t.Fatalf("review rows = %#v, want one safety-reviewed tool row", m.messages)
	}
	if row := xansi.Strip(renderToolCall(m.messages[0], 80, false)); row != "◇ Calculating value" {
		t.Fatalf("review row = %q", row)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Outcome: "approved"})
	if len(m.messages) != 1 || m.messages[0].safetyState != "approved" {
		t.Fatalf("settled rows = %#v", m.messages)
	}
	if row := xansi.Strip(renderToolCall(m.messages[0], 80, false)); row != "● Calculating value" {
		t.Fatalf("approved row = %q", row)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1", Description: "Calculating value"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1", Status: "success", Output: "2"})
	if len(m.messages) != 1 || m.messages[0].role != "ToolSuccess" || m.messages[0].safetyState != "" {
		t.Fatalf("completed rows = %#v", m.messages)
	}
}

func TestDeniedPermissionSettlesStreamingRowWithoutToolStarted(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-denied", Code: `{"code":"File.rm!(path)"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-denied", Description: "Deleting file"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-denied", Description: "Deleting file", Outcome: "denied"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-denied", Code: "File.rm!(path)", Description: "Deleting file", Status: "failure", Output: "evaluation denied"})

	if len(m.messages) != 1 || m.messages[0].role != "ToolFailure" || m.messages[0].safetyState != "denied" {
		t.Fatalf("denied rows = %#v, want one settled failure", m.messages)
	}
	if row := xansi.Strip(renderToolCall(m.messages[0], 80, false)); row != "⊗ Deleting file" {
		t.Fatalf("denied row = %q", row)
	}
}

func TestClassifierDenialUsesCrossedCircleNotCancelMark(t *testing.T) {
	denied := xansi.Strip(renderToolCall(message{role: "ToolFailure", code: "1 + 1", toolDescription: "Inspecting", safetyState: "denied"}, 80, false))
	timedOut := xansi.Strip(renderToolCall(message{role: "ToolFailure", code: "1 + 1", toolDescription: "Inspecting", safetyState: "error"}, 80, false))
	cancelled := xansi.Strip(renderToolCall(message{role: "ToolCancelled", code: "1 + 1", toolDescription: "cancelled"}, 80, false))
	failed := xansi.Strip(renderToolCall(message{role: "ToolFailure", code: "1 + 1", toolDescription: "Inspecting"}, 80, false))

	if !strings.HasPrefix(denied, toolDeniedIcon+" ") {
		t.Fatalf("denied row = %q, want ⊗", denied)
	}
	if !strings.HasPrefix(timedOut, toolDeniedIcon+" ") {
		t.Fatalf("timeout row = %q, want ⊗", timedOut)
	}
	if !strings.HasPrefix(cancelled, toolFailureIcon+" ") {
		t.Fatalf("cancelled row = %q, want ✗", cancelled)
	}
	if !strings.HasPrefix(failed, toolFailureIcon+" ") {
		t.Fatalf("failed row = %q, want ✗", failed)
	}
	if strings.HasPrefix(cancelled, toolDeniedIcon) {
		t.Fatalf("user-cancelled row reused the classifier glyph: %q", cancelled)
	}
}

func TestPermissionClassifierIgnoresUnknownAndForeignCallRows(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-1", Code: `{"code":"1 + 1"}`})

	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "unknown"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.started", AgentID: "agent-2", Tool: "elixir_repl", CallID: "call-1"})

	if len(m.messages) != 1 || m.messages[0].safetyState != "" {
		t.Fatalf("unrelated classifier event changed rows: %#v", m.messages)
	}
}

func TestBridgeClassifierEventsAdoptTheSoleUnclaimedRowDespiteMismatchedCallID(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"

	// The Claude Code provider's stream parser assigns tool.started/tool.call.delta
	// their call id from the Anthropic tool_use block ("toolu-1"), while the MCP
	// bridge that actually runs the eval mints its own unrelated id
	// ("bridge-1") for the classifier events - reproducing
	// server/lib/brood/server/claude_code/bridge.ex's event_context.call_id.
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "toolu-1", Code: `{"code":"File.rm!(path)"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "bridge-1", Description: "Deleting file"})

	if len(m.messages) != 1 || m.messages[0].safetyState != "reviewing" {
		t.Fatalf("bridge review rows = %#v, want the sole row adopted via fallback", m.messages)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "permission.approval.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "bridge-1", Outcome: "denied"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "toolu-1", Code: "File.rm!(path)", Description: "Deleting file", Status: "failure", Output: "evaluation denied"})

	if len(m.messages) != 1 || m.messages[0].role != "ToolFailure" || m.messages[0].safetyState != "denied" {
		t.Fatalf("bridge denied rows = %#v, want one settled failure", m.messages)
	}
	if row := xansi.Strip(renderToolCall(m.messages[0], 80, false)); !strings.HasPrefix(row, toolDeniedIcon+" ") {
		t.Fatalf("bridge denied row = %q, want %q prefix", row, toolDeniedIcon)
	}
}

func TestRunningToolShowsShellCommandThenLiveOutput(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	code := `{out, status} = System.cmd("bash", ["-lc", "npx --yes exa-mcp-server --help"], stderr_to_stdout: true); IO.inspect(out)`
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-1", Code: code})

	row := xansi.Strip(renderToolCall(m.messages[0], 80, false))
	if !strings.Contains(row, "$ npx --yes exa-mcp-server") {
		t.Fatalf("running row = %q, want the shell command", row)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.output", Tool: "elixir_repl", CallID: "call-1", Text: "added 12 packages in 3s\n"})
	row = xansi.Strip(renderToolCall(m.messages[0], 80, false))
	if !strings.Contains(row, "added 12 packages") {
		t.Fatalf("running row = %q, want live output once it exists", row)
	}
}

func TestToolEventsReplaceRunningToolWithItsSuccessfulResult(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1", Status: "success", Output: "2"})

	if len(m.messages) != 1 {
		t.Fatalf("tool messages = %#v, want one completed tool", m.messages)
	}
	if got := m.messages[0]; got.role != "ToolSuccess" || got.code != "1 + 1" || got.body != "2" {
		t.Fatalf("tool message = %#v, want code and successful output", got)
	}
}

func TestToolCallDeltasAreShownThenReplacedByOneLineResult(t *testing.T) {
	m := testModel()
	m.width, m.height = 50, 24
	m.resize()

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "call-1", Code: `{"code":"1`})
	if preview := xansi.Strip(renderToolCall(m.messages[0], 50, false)); preview != "○ 1" {
		t.Fatalf("preview before explanation = %q", preview)
	}
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "call-1", Code: ` + 1","description":"Calculating value"}`})
	if got := m.messages[0]; got.role != "ToolStreaming" || got.code != `{"code":"1 + 1","description":"Calculating value"}` {
		t.Fatalf("streaming tool = %#v", got)
	}
	preview := xansi.Strip(renderToolCall(m.messages[0], 50, false))
	if preview != "○ Calculating value" {
		t.Fatalf("streaming preview = %q, want clean description without code preview", preview)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1", Status: "success", Output: strings.Repeat("result ", 30)})
	if got := m.messages[0]; got.role != "ToolSuccess" {
		t.Fatalf("completed tool = %#v", got)
	}
	for _, line := range strings.Split(m.conversation.View(), "\n") {
		if width := lipgloss.Width(line); width > m.width {
			t.Fatalf("tool result width %d exceeds viewport width %d: %q", width, m.width, line)
		}
	}
}

func TestToolStartedUpgradesOnlyStreamingRowWithMatchingCallID(t *testing.T) {
	m := testModel()

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "call-first", Code: `{"code":"first"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: "call-second", Code: `{"code":"second"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-first", Code: "first"})

	if len(m.messages) != 2 {
		t.Fatalf("tool messages = %#v, want two interleaved calls", m.messages)
	}
	if got := m.messages[0]; got.role != "ToolRunning" || got.toolID != "call-first" || got.code != "first" {
		t.Fatalf("first tool message = %#v, want its running call", got)
	}
	if got := m.messages[1]; got.role != "ToolStreaming" || got.toolID != "call-second" {
		t.Fatalf("second tool message = %#v, want its untouched streaming call", got)
	}

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-second", Code: "second"})
	if got := m.messages[1]; got.role != "ToolRunning" || got.toolID != "call-second" || got.code != "second" {
		t.Fatalf("second tool message = %#v, want its running call", got)
	}
}

func TestToolCallDeltasStreamRegardlessOfArgumentPropertyOrder(t *testing.T) {
	for _, arguments := range []string{
		`{"code":"1 + 1","description":"Calculating value"}`,
		`{"description":"Calculating value","code":"1 + 1"}`,
	} {
		m := testModel()
		m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", Tool: "elixir_repl", CallID: arguments, Code: arguments})

		if row := xansi.Strip(renderToolCall(m.messages[0], 50, false)); row != "○ Calculating value" {
			t.Fatalf("arguments %q rendered as %q", arguments, row)
		}
	}
}

func TestStreamingElixirCodeDecodesPartialJSONEscapes(t *testing.T) {
	arguments := `{"code":"System.cmd(\"sh\", [\"-lc\", \"pwd; ls\nnext`
	got := streamingElixirCode(arguments)
	if got != "System.cmd(\"sh\", [\"-lc\", \"pwd; ls\nnext" {
		t.Fatalf("streaming code = %q", got)
	}
}

func TestToolPreviewsUseTheAvailableTerminalWidth(t *testing.T) {
	code := strings.Repeat("x", 65)
	for _, role := range []string{"ToolStreaming", "ToolSuccess"} {
		entry := message{role: role, toolName: "run", code: code}
		if role == "ToolStreaming" {
			entry.code = `{"code":"` + code + `"}`
		}
		preview := xansi.Strip(renderToolCall(entry, 80, false))
		if !strings.Contains(preview, strings.Repeat("x", 40)) {
			t.Fatalf("%s preview omitted the code: %q", role, preview)
		}
		if width := lipgloss.Width(preview); width > 80 {
			t.Fatalf("%s preview width = %d, want at most 80", role, width)
		}
	}
}

func TestToolRowsShowCodeButNotToolResult(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.messages = []message{{role: "ToolSuccess", toolName: "elixir_repl", code: "Enum.map([1, 2], &(&1 + 1))", body: "hidden tool output"}}
	m.resize()

	content := xansi.Strip(m.conversation.View())
	if !strings.Contains(content, "Enum.map") || strings.Contains(content, "hidden tool output") {
		t.Fatalf("tool rendering = %q", content)
	}
}

func TestToolRowsOmitTheToolName(t *testing.T) {
	row := xansi.Strip(renderToolCall(message{
		role:     "ToolSuccess",
		toolName: "elixir_repl",
		code:     "File.cwd!()",
	}, 80, false))

	if row != "✓ File.cwd!()" {
		t.Fatalf("tool row = %q, want only status and code", row)
	}
}

func TestCompletedToolRowsShowFilesystemStats(t *testing.T) {
	row := xansi.Strip(renderToolCall(message{
		role:         "ToolSuccess",
		toolName:     "elixir_repl",
		code:         "File.write!(path, contents)",
		filesChanged: 2,
		linesChanged: 17,
	}, 80, false))

	if !strings.Contains(row, "File.write!(path, contents) · 2 files, 17 lines") {
		t.Fatalf("tool row = %q, want filesystem stats", row)
	}
}

func TestConsecutiveReasoningAndToolRowsHaveNoBlankLines(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.messages = []message{
		{role: "Reasoning", body: "Planning project inspection"},
		{role: "ToolSuccess", toolName: "elixir_repl", code: "File.cwd!()"},
		{role: "ToolFailure", toolName: "elixir_repl", code: "File.write!()"},
		{role: "Reasoning", body: "Inspecting recursive timeout cause"},
	}
	m.resize()

	content := xansi.Strip(m.transcript)
	if strings.Contains(content, "inspection\n\n✓") ||
		strings.Contains(content, "File.cwd!()\n\n✗") ||
		strings.Contains(content, "File.write!()\n\nInspecting") {
		t.Fatalf("activity rows contain blank lines: %q", content)
	}
}

func TestConversationTurnsKeepParagraphSpacingAroundActivity(t *testing.T) {
	entries := []string{"user", "tool", "assistant"}
	roles := []string{"You", "ToolSuccess", "Brood"}
	if got := joinTranscriptEntries(entries, roles); got != "user\n\ntool\n\nassistant" {
		t.Fatalf("transcript spacing = %q", got)
	}
}
func TestCompletedToolRowShowsExplanationAndStatsWithoutCodePreview(t *testing.T) {
	desc := "Updating worktree_diff_test.exs with regression assertions"
	row := xansi.Strip(renderToolCall(message{
		role:            "ToolSuccess",
		toolName:        "elixir_repl",
		toolDescription: desc,
		code:            "{:ok, _} = Brood.edit(path, old, new)",
		filesChanged:    2,
		linesChanged:    17,
	}, 80, false))

	want := "✓ " + desc + " · 2 files, 17 lines"
	if row != want {
		t.Fatalf("tool row = %q, want %q", row, want)
	}
	if strings.Contains(row, "Brood.edit") {
		t.Fatalf("tool row with description leaked code preview: %q", row)
	}

	// Without toolDescription, collapsed row still shows the code preview.
	noDesc := xansi.Strip(renderToolCall(message{
		role: "ToolSuccess",
		code: "{:ok, _} = Brood.edit(path, old, new)",
	}, 80, false))
	if noDesc != "✓ {:ok, _} = Brood.edit(path, old, new)" {
		t.Fatalf("tool row without description = %q", noDesc)
	}
}

// Ctrl+E expands every tool row to reveal its full script under the status
// line, and toggles back to the one-line preview. Mirrors ctrl+p for peers:
// the focused (or most recent) tool card.
func TestCtrlEExpandsAndCollapsesToolScripts(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 16
	m.messages = []message{{
		role:            "ToolSuccess",
		toolName:        "elixir_repl",
		toolDescription: "Inspecting workspace",
		code:            "path = File.cwd!()\nIO.inspect(path)",
	}}
	m.resize()

	collapsed := xansi.Strip(m.transcript)
	if !strings.Contains(collapsed, "Inspecting workspace") {
		t.Fatalf("collapsed tool row missing description: %q", collapsed)
	}
	if strings.Contains(collapsed, "IO.inspect(path)") {
		t.Fatalf("collapsed tool row leaked the full script: %q", collapsed)
	}

	next, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlE})
	if !consumed {
		t.Fatal("ctrl+e must be consumed by the tool toggle")
	}
	if !next.expandedTools[toolKey(next.messages[0], 0)] {
		t.Fatal("most recent tool should expand after ctrl+e")
	}
	expanded := xansi.Strip(next.transcript)
	if !strings.Contains(expanded, "Inspecting workspace") || !strings.Contains(expanded, "IO.inspect(path)") {
		t.Fatalf("expanded tool row missing full script: %q", expanded)
	}
	// Header keeps the description; the one-line code preview is dropped.
	header := strings.Split(expanded, "\n")[0]
	header = strings.TrimSpace(strings.TrimPrefix(header, "›"))
	if header != "✓ Inspecting workspace" {
		t.Fatalf("expanded header = %q, want description without code preview", header)
	}

	next, _, _ = next.handleKey(tea.KeyMsg{Type: tea.KeyCtrlE})
	if next.expandedTools[toolKey(next.messages[0], 0)] {
		t.Fatal("tool should collapse after second ctrl+e")
	}
	if view := xansi.Strip(next.transcript); strings.Contains(view, "IO.inspect(path)") {
		t.Fatalf("tool script did not collapse: %q", view)
	}
}

func TestCtrlEWithNoToolCallsReportsStatus(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 12
	m.messages = []message{{role: "Brood", body: "hello"}}
	m.resize()

	next, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlE})
	if !consumed {
		t.Fatal("ctrl+e must be consumed even with no tools")
	}
	if len(next.expandedTools) != 0 {
		t.Fatal("no tool should expand when there is nothing to expand")
	}
	if next.status != "No tool calls to expand" {
		t.Fatalf("status = %q", next.status)
	}
}

func TestExpandedToolCallRendersFullMultilineScript(t *testing.T) {
	code := "a = 1\nb = 2\na + b"
	row := xansi.Strip(renderToolCall(message{
		role:            "ToolSuccess",
		toolName:        "elixir_repl",
		toolDescription: "Adding numbers",
		code:            code,
	}, 80, true))

	lines := strings.Split(row, "\n")
	if len(lines) < 4 {
		t.Fatalf("expanded row = %q, want header plus three script lines", row)
	}
	if lines[0] != "✓ Adding numbers" {
		t.Fatalf("expanded header = %q", lines[0])
	}
	// Script lines are indented two spaces under the header.
	if lines[1] != "  a = 1" || lines[2] != "  b = 2" || lines[3] != "  a + b" {
		t.Fatalf("expanded script lines = %#v", lines[1:])
	}
}

func TestExpandedStreamingToolShowsExtractedElixirNotJSON(t *testing.T) {
	row := xansi.Strip(renderToolCall(message{
		role:            "ToolStreaming",
		toolName:        "elixir_repl",
		toolDescription: "Drafting",
		code:            `{"code":"one\ntwo","description":"Drafting"}`,
	}, 80, true))

	plain := row
	if strings.Contains(plain, `"code"`) || strings.Contains(plain, `"description"`) {
		t.Fatalf("expanded streaming row leaked JSON envelope: %q", plain)
	}
	if !strings.Contains(plain, "  one") || !strings.Contains(plain, "  two") {
		t.Fatalf("expanded streaming row missing script body: %q", plain)
	}
}

func TestExpandedToolScriptRespectsTerminalWidth(t *testing.T) {
	code := strings.Repeat("x", 60)
	row := xansi.Strip(renderToolCall(message{
		role: "ToolSuccess",
		code: code,
	}, 40, true))

	for _, line := range strings.Split(row, "\n") {
		if width := lipgloss.Width(line); width > 40 {
			t.Fatalf("expanded line width %d exceeds 40: %q", width, line)
		}
	}
}
func TestLiveToolCallKeepsOneLinePreview(t *testing.T) {
	row := xansi.Strip(renderToolCall(message{
		role:     "ToolRunning",
		toolName: "elixir_repl",
		code:     "File.read!(\"foo\")\nFile.write!(path, body)",
	}, 80, false))
	if strings.Count(row, "\n") != 0 {
		t.Fatalf("live tool must stay a one-line preview: %q", row)
	}
	if !strings.Contains(row, "File.write!") {
		t.Fatalf("live preview should show the last code line: %q", row)
	}
	if strings.Contains(row, "File.read!") {
		t.Fatalf("live preview should not dump the full script: %q", row)
	}
}

func TestExpandedToolCardDiffFirstVsScriptFallback(t *testing.T) {
	diff := encodeDiffFiles([]diffFileEntry{{
		Path:   "app.ex",
		Status: "modified",
		Added:  1,
		Patch:  "diff --git a/app.ex b/app.ex\n--- a/app.ex\n+++ b/app.ex\n@@ -1,0 +1,1 @@\n+  def hello, do: :world\n",
	}})

	// 1. Expanded ToolSuccess with diff: renders unified diff and omits raw Elixir script.
	successWithDiff := xansi.Strip(renderToolCall(message{
		role:            "ToolSuccess",
		toolDescription: "Editing app.ex",
		code:            "Brood.edit(\"app.ex\", \"old\", \"new\")",
		filesChanged:    1,
		linesChanged:    1,
		diff:            diff,
	}, 80, true))
	if !strings.Contains(successWithDiff, "app.ex · +1 −0") || !strings.Contains(successWithDiff, "+  def hello, do: :world") {
		t.Fatalf("expanded ToolSuccess with diff missing diff block:\n%s", successWithDiff)
	}
	if strings.Contains(successWithDiff, "Brood.edit") {
		t.Fatalf("expanded ToolSuccess with diff should omit raw Elixir script:\n%s", successWithDiff)
	}

	// 2. Expanded ToolSuccess without diff: still renders the Elixir script.
	successNoDiff := xansi.Strip(renderToolCall(message{
		role:            "ToolSuccess",
		toolDescription: "Running check",
		code:            "Brood.sh(\"mix test\")",
	}, 80, true))
	if !strings.Contains(successNoDiff, "Brood.sh(\"mix test\")") {
		t.Fatalf("expanded ToolSuccess without diff should render script:\n%s", successNoDiff)
	}

	// 3. Expanded ToolFailure even with diff: still renders the Elixir script.
	failureWithDiff := xansi.Strip(renderToolCall(message{
		role:            "ToolFailure",
		toolDescription: "Editing app.ex",
		code:            "Brood.edit(\"app.ex\", \"old\", \"new\")",
		filesChanged:    1,
		linesChanged:    1,
		diff:            diff,
	}, 80, true))
	if !strings.Contains(failureWithDiff, "Brood.edit") || !strings.Contains(failureWithDiff, "app.ex · +1 −0") {
		t.Fatalf("expanded ToolFailure with diff should render both script and diff:\n%s", failureWithDiff)
	}
}

func TestCtrlEExpandsOnlyTheFocusedOrLastTool(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 20
	m.messages = []message{
		{role: "ToolSuccess", toolID: "one", toolDescription: "First", code: "alpha = 1"},
		{role: "ToolSuccess", toolID: "two", toolDescription: "Second", code: "beta = 2"},
	}
	m.resize()

	next, _, _ := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlE})
	if next.expandedTools["two"] != true || next.expandedTools["one"] {
		t.Fatalf("ctrl+e without focus should toggle only the last tool: %#v", next.expandedTools)
	}
	view := xansi.Strip(next.transcript)
	if !strings.Contains(view, "beta = 2") {
		t.Fatalf("last script should expand: %q", view)
	}
	if strings.Count(view, "alpha = 1") > 1 {
		t.Fatalf("first script should stay a one-line preview: %q", view)
	}

	next.focusedTool = "one"
	next, _, _ = next.handleKey(tea.KeyMsg{Type: tea.KeyCtrlE})
	if !next.expandedTools["one"] {
		t.Fatal("focused tool should expand")
	}
}

func TestToolDiscardedDropsOnlyTheFormingCard(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-done", Code: `{"code":"1"}`})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-done", Code: "1"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.completed", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-done", Code: "1", Status: "success", Output: "1"})
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.call.delta", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-cut", Code: `{"code":"huge`})

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.discarded", AgentID: "agent-1", Tool: "elixir_repl", CallID: "call-cut"})

	if len(m.messages) != 1 || m.messages[0].toolID != "call-done" || m.messages[0].role != "ToolSuccess" {
		t.Fatalf("messages after discard = %#v, want only the completed call", m.messages)
	}
	if m.toolActivity != "" {
		t.Fatalf("toolActivity = %q, want cleared after discard", m.toolActivity)
	}
}
