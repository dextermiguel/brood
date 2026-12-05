package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"regexp"
	"strings"

	"github.com/alecthomas/chroma/v2/formatters"
	"github.com/alecthomas/chroma/v2/lexers"
	chromaStyles "github.com/alecthomas/chroma/v2/styles"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// Emoji icons carried variation selectors (⚙️, 🕵️) whose terminal cell width
// is famously miscounted, misaligning previews. These glyphs are single-width
// everywhere and share the TODO section's visual language: ○ forming,
// ● running, ◇ under review, ✓/✗ settled. Classifier denials use ⊗ (a
// circled cross) so they do not read as a user-cancelled ✗.
const (
	toolStreamingIcon  = "○"
	toolExecutingIcon  = "●"
	toolPermissionIcon = "◇"
	toolSuccessIcon    = "✓"
	toolFailureIcon    = "✗"
	toolDeniedIcon     = "⊗"
)

func renderToolCall(entry message, width int, expanded bool) string {
	icon, iconStyle := toolStreamingIcon, toolRunningStyle
	switch {
	case entry.role == "ToolSuccess":
		icon, iconStyle = toolSuccessIcon, toolSuccessStyle
	case entry.safetyState == "denied" || entry.safetyState == "error":
		icon, iconStyle = toolDeniedIcon, toolFailureStyle
	case entry.role == "ToolCancelled":
		icon, iconStyle = toolFailureIcon, toolFailureStyle
	case entry.role == "ToolFailure":
		icon, iconStyle = toolFailureIcon, toolFailureStyle
	case entry.safetyState == "reviewing":
		icon = toolPermissionIcon
	case entry.role == "ToolRunning" || entry.safetyState == "approved":
		icon = toolExecutingIcon
	}
	prefix := iconStyle.Render(icon) + " "
	// A captured diff stays folded with the tool card. Collapsed rows keep
	// the +/− porcelain annotation; expanding reveals the REPL script and
	// the per-file hunks. Without a payload the row falls back to the
	// older files/lines counts.
	diffFiles := decodeDiffFiles(entry.diff)
	showDiff := expanded && entry.filesChanged > 0 && len(diffFiles) > 0
	stats := ""
	if entry.filesChanged > 0 && !showDiff {
		stats = toolStats(entry, diffFiles)
	}

	// Function arguments are streamed as JSON fragments, whose property order is
	// not guaranteed. Render whichever useful fields have arrived, then converge
	// on one stable "reason · stats · preview" row once both are available.
	// When expanded, the full script is rendered under the header, so the
	// one-line code preview is dropped from the header to avoid repeating it.
	preview := ""
	if !expanded && entry.toolDescription == "" {
		preview = toolCallPreview(entry, max(1, width-lipgloss.Width(prefix)-lipgloss.Width(stats)))
	}
	row := ""
	if entry.toolDescription == "" {
		switch {
		case preview != "":
			row = prefix + preview + stats
		case expanded && stats != "":
			// No description and no one-line preview: keep the icon and stats.
			row = strings.TrimRight(prefix, " ") + stats
		case expanded:
			row = strings.TrimRight(prefix, " ")
		default:
			row = prefix + toolCodeStyle.Render("Preparing tool call…")
		}
	} else {
		available := max(1, width-lipgloss.Width(prefix)-lipgloss.Width(stats))
		description := toolCodeStyle.Render(firstLinePreview(entry.toolDescription, available))
		row = prefix + description + stats
	}
	diffOnly := showDiff && entry.role == "ToolSuccess" && entry.safetyState != "denied" && entry.safetyState != "error"
	if expanded && !diffOnly {
		if script := renderToolCallScript(toolCallCode(entry), max(1, width)); script != "" {
			row += "\n" + script
		}
	}
	if showDiff {
		return row + "\n" + renderDiffView(deriveDiffView(diffFiles), max(1, width))
	}
	return row
}

// toolCallCode returns the Elixir (or raw) script a tool row represents. While
// arguments are still streaming they arrive as a JSON envelope; extract the
// growing code string so expansion shows the script, not the transport.
func toolCallCode(entry message) string {
	if entry.role == "ToolStreaming" {
		return streamingElixirCode(entry.code)
	}
	return entry.code
}

// renderToolCallScript lays out the full tool script under an expanded row:
// syntax-highlighted, hard-wrapped to the viewport, and indented so it reads
// as the body of the status line above.
func renderToolCallScript(code string, width int) string {
	code = strings.TrimRight(code, "\n")
	if strings.TrimSpace(code) == "" {
		return ""
	}
	indent := "  "
	innerWidth := max(1, width-lipgloss.Width(indent))
	highlighted := highlightElixir(code)
	lines := strings.Split(highlighted, "\n")
	out := make([]string, 0, len(lines))
	for _, line := range lines {
		wrapped := xansi.Hardwrap(line, innerWidth, true)
		for _, part := range strings.Split(wrapped, "\n") {
			out = append(out, indent+part)
		}
	}
	return strings.Join(out, "\n")
}

func toolKey(entry message, index int) string {
	if entry.toolID != "" {
		return entry.toolID
	}
	return fmt.Sprintf("row:%d", index)
}

func isToolEntry(entry message) bool {
	return strings.HasPrefix(entry.role, "Tool")
}

func (m model) toolCallExpanded(entry message, index int) bool {
	return m.expandedTools[toolKey(entry, index)]
}

func (m *model) lastToolKey() (string, bool) {
	for index := len(m.messages) - 1; index >= 0; index-- {
		if isToolEntry(m.messages[index]) {
			return toolKey(m.messages[index], index), true
		}
	}
	return "", false
}

func (m *model) toggleToolKey(key string) {
	if m.expandedTools == nil {
		m.expandedTools = make(map[string]bool)
	}
	m.expandedTools[key] = !m.expandedTools[key]
}

// toggleToolExpansion opens or closes the focused tool card. With no focus,
// it targets the most recent tool so ctrl+e still works from the composer.
func (m *model) toggleToolExpansion() {
	key := m.focusedTool
	if key == "" {
		var ok bool
		key, ok = m.lastToolKey()
		if !ok {
			m.status = "No tool calls to expand"
			return
		}
		m.focusedTool = key
	}
	m.toggleToolKey(key)
	m.renderedMessages = nil
	m.refreshFollowingBottom()
}

func (m *model) focusNextTool(step int) bool {
	var keys []string
	for index, entry := range m.messages {
		if isToolEntry(entry) {
			keys = append(keys, toolKey(entry, index))
		}
	}
	if len(keys) == 0 {
		return false
	}
	pos := 0
	for i, key := range keys {
		if key == m.focusedTool {
			pos = i
			break
		}
	}
	if m.focusedTool == "" && step > 0 {
		pos = -1
	}
	pos = (pos + step) % len(keys)
	if pos < 0 {
		pos += len(keys)
	}
	m.focusedTool = keys[pos]
	m.renderedMessages = nil
	m.refreshFollowingBottom()
	return true
}

func toolCallPreview(entry message, width int) string {
	if entry.role == "ToolRunning" {
		if entry.body != "" {
			return toolCodeStyle.Render(lastLinePreview(entry.body, min(50, width)))
		}
		if command := shellCommandPreview(entry.code); command != "" {
			return toolCodeStyle.Render(firstLinePreview("$ "+command, min(50, width)))
		}
	}
	if entry.role == "ToolStreaming" || entry.role == "ToolRunning" {
		code := entry.code
		if entry.role == "ToolStreaming" {
			code = streamingElixirCode(code)
		}
		return highlightElixir(lastLinePreview(code, width))
	}
	return highlightElixir(firstLinePreview(entry.code, width))
}

func toolStats(entry message, files []diffFileEntry) string {
	if added, removed, ok := diffChangeCounts(files); ok {
		return reasoningStyle.Render(" · ") + diffStat(added, removed)
	}
	return reasoningStyle.Render(" · " + fileLineSummary(entry.filesChanged, entry.linesChanged))
}

func diffChangeCounts(files []diffFileEntry) (added, removed int, ok bool) {
	if len(files) == 0 {
		return 0, 0, false
	}
	for _, file := range files {
		added += file.Added
		removed += file.Removed
	}
	return added, removed, true
}

// Responses APIs stream function arguments as fragments of a JSON object.
// Extract the growing "code" string so the drafting row previews Elixir,
// rather than exposing the provider's transport envelope. A partial trailing
// escape is omitted until the next delta makes it valid.
func streamingElixirCode(arguments string) string {
	var complete struct {
		Code string `json:"code"`
	}
	if json.Unmarshal([]byte(arguments), &complete) == nil {
		return complete.Code
	}

	key := strings.Index(arguments, `"code"`)
	if key < 0 {
		if strings.HasPrefix(strings.TrimSpace(arguments), "{") {
			return ""
		}
		return arguments
	}
	rest := strings.TrimLeft(arguments[key+len(`"code"`):], " \t\r\n")
	if !strings.HasPrefix(rest, ":") {
		return ""
	}
	rest = strings.TrimLeft(rest[1:], " \t\r\n")
	if !strings.HasPrefix(rest, `"`) {
		return ""
	}

	payload := rest[1:]
	escaped := false
	end := len(payload)
	for index, char := range payload {
		if escaped {
			escaped = false
			continue
		}
		if char == '\\' {
			escaped = true
			continue
		}
		if char == '"' {
			end = index
			break
		}
	}
	payload = payload[:end]
	for payload != "" {
		var decoded string
		if json.Unmarshal([]byte(`"`+payload+`"`), &decoded) == nil {
			return decoded
		}
		payload = payload[:len(payload)-1]
	}
	return ""
}

func streamingElixirDescription(arguments string) string {
	var complete struct {
		Description string `json:"description"`
	}
	if json.Unmarshal([]byte(arguments), &complete) == nil {
		return complete.Description
	}

	key := strings.Index(arguments, `"description"`)
	if key < 0 {
		return ""
	}
	rest := strings.TrimLeft(arguments[key+len(`"description"`):], " \t\r\n")
	if !strings.HasPrefix(rest, ":") {
		return ""
	}
	rest = strings.TrimLeft(rest[1:], " \t\r\n")
	if !strings.HasPrefix(rest, `"`) {
		return ""
	}
	payload := rest[1:]
	for payload != "" {
		if end := strings.Index(payload, `"`); end >= 0 {
			payload = payload[:end]
		}
		var decoded string
		if json.Unmarshal([]byte(`"`+payload+`"`), &decoded) == nil {
			return decoded
		}
		payload = payload[:len(payload)-1]
	}
	return ""
}

var shellCommandPattern = regexp.MustCompile(`System\.cmd\(\s*"(?:sh|bash)",\s*\[\s*"-l?c",\s*"((?:\\.|[^"\\])*)"`)

// shellCommandPreview extracts the command string from a System.cmd sh/bash
// invocation in eval code, so the running row can show what is executing.
func shellCommandPreview(code string) string {
	match := shellCommandPattern.FindStringSubmatch(code)
	if match == nil {
		return ""
	}
	unescaped := strings.NewReplacer(`\"`, `"`, `\\`, `\`, `\n`, " ").Replace(match[1])
	return strings.Join(strings.Fields(unescaped), " ")
}

// firstLinePreview returns the first non-empty line, right-truncated to width.
func firstLinePreview(text string, width int) string {
	line := ""
	for _, candidate := range strings.Split(text, "\n") {
		if strings.TrimSpace(candidate) != "" {
			line = strings.TrimSpace(candidate)
			break
		}
	}
	runes := []rune(line)
	if len(runes) <= width {
		return line
	}
	if width <= 1 {
		return string(runes[:width])
	}
	return string(runes[:width-1]) + "…"
}

func highlightElixir(code string) string {
	lexer := lexers.Get("elixir")
	iterator, err := lexer.Tokenise(nil, code)
	if err != nil {
		return toolCodeStyle.Render(code)
	}
	var output bytes.Buffer
	if err := formatters.Get("terminal256").Format(&output, chromaStyles.Get("dracula"), iterator); err != nil {
		return toolCodeStyle.Render(code)
	}
	return strings.TrimSuffix(output.String(), "\n")
}

// lastLinePreview returns the newest non-empty line, truncated from the left
// so the freshest code stays visible.
func lastLinePreview(text string, width int) string {
	line := ""
	for _, candidate := range strings.Split(text, "\n") {
		if strings.TrimSpace(candidate) != "" {
			line = strings.TrimSpace(candidate)
		}
	}
	runes := []rune(line)
	if len(runes) <= width {
		return line
	}
	if width <= 1 {
		return string(runes[len(runes)-width:])
	}
	return "…" + string(runes[len(runes)-(width-1):])
}

func indexOfMessage(messages []message, entry message) int {
	for index, candidate := range messages {
		if candidate == entry {
			return index
		}
	}
	return -1
}
