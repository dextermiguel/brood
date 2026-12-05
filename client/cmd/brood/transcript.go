package main

import (
	"fmt"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/charmbracelet/lipgloss"
)

// Role glyphs sit in the composer ❯ column. User matches the prompt;
// assistant is a distinct mark so turns read as two voices.
const (
	userGlyph      = "❯"
	assistantGlyph = "◆"
)

// Transcript entry kinds the pure renderer can style without the model.
// Tool calls, pending rows, and markdown stay delegated: they route through
// subsystems with their own state (chroma, queue actions, glamour cache).
const (
	transcriptUser     = iota
	transcriptEnvelope // peer/sent traffic folded behind a header
	transcriptPlain    // unparseable peer payload: render as-is in peer style
	transcriptReasoning
	transcriptMemory
	transcriptSystem   // durable lifecycle notes and failures
	transcriptHidden   // suppressed entirely (blank reasoning)
	transcriptTool     // delegate to renderToolCall
	transcriptPending  // delegate to renderPendingList (queued/steering)
	transcriptMarkdown // delegate to the cached glamour renderer
)

// transcriptEntryData is the style-free description of one settled entry.
type transcriptEntryData struct {
	kind        int
	label       string // envelope header without the fold glyph
	body        string
	attachments []apiAttachment
	expanded    bool
}

// transcriptEntryData derives what a transcript entry says: envelope parsing,
// fold state, display names, and reasoning cleanup all happen here, so the
// renderer only decides how it looks.
func (m *model) transcriptEntryData(entry message) transcriptEntryData {
	switch entry.role {
	case "You":
		return transcriptEntryData{kind: transcriptUser, body: entry.body, attachments: decodeAttachments(entry.attachments)}
	case "Peer", "PeerSteering":
		sender, body, injected := injectedMessage(entry.body)
		if !injected {
			return transcriptEntryData{kind: transcriptPlain, body: entry.body}
		}
		return transcriptEntryData{
			kind:     transcriptEnvelope,
			label:    "Received a message from " + m.agentDisplayName(sender),
			body:     body,
			expanded: m.expandedPeers[peerMessageKey(entry)],
		}
	case "Sent":
		recipient, body, recorded := sentMessage(entry.body)
		if !recorded {
			return transcriptEntryData{kind: transcriptPlain, body: entry.body}
		}
		return transcriptEntryData{
			kind:     transcriptEnvelope,
			label:    "Sent a message to " + m.agentDisplayName(recipient),
			body:     body,
			expanded: m.expandedPeers[peerMessageKey(entry)],
		}
	case "Queued", "PeerQueued", "Steering":
		return transcriptEntryData{kind: transcriptPending}
	case "Reasoning":
		if !m.showThinking || strings.TrimSpace(entry.body) == "" {
			return transcriptEntryData{kind: transcriptHidden}
		}
		return transcriptEntryData{kind: transcriptReasoning, body: strings.ReplaceAll(entry.body, "**", "")}
	case "Memory":
		return transcriptEntryData{kind: transcriptMemory, body: entry.body}
	case "System":
		label, detail := systemSummary(systemEntryBody(entry))
		if detail == "" {
			return transcriptEntryData{kind: transcriptSystem, body: label}
		}
		// Verbose lifecycle notes (job notices, run failures) fold exactly like
		// peer envelopes: one succinct line collapsed, full detail on ctrl+p.
		// One coherent shape for every non-chat row, instead of pages of raw
		// daemon text that read like errors.
		return transcriptEntryData{
			kind:     transcriptEnvelope,
			label:    label,
			body:     detail,
			expanded: m.expandedPeers[peerMessageKey(entry)],
		}
	case "ToolStreaming", "ToolRunning", "ToolSuccess", "ToolFailure", "ToolCancelled":
		return transcriptEntryData{kind: transcriptTool}
	default:
		return transcriptEntryData{kind: transcriptMarkdown, body: entry.body}
	}
}

// renderTranscriptEntryData styles the self-contained kinds. Delegated kinds
// (tool, pending, markdown) are the glue's responsibility.
func renderTranscriptEntryData(d transcriptEntryData, width int) string {
	width = max(1, width)
	switch d.kind {
	case transcriptUser:
		badges := formatUserAttachmentBadges(d.attachments)
		if strings.TrimSpace(d.body) == "" && badges != "" {
			return userMessageStyle.Width(width).Render(wrapPrefixedTranscript(userGlyph, badges, width))
		}
		rendered := userMessageStyle.Width(width).Render(wrapPrefixedTranscript(userGlyph, d.body, width))
		if badges != "" {
			rendered += "\n" + offsetStyle.Width(width).Render(indentTranscript(badges, width))
		}
		return rendered
	case transcriptEnvelope:
		if d.expanded {
			return peerMessageStyle.Render(wrapPrefixedTranscript(foldExpandedGlyph, d.label, width)) + "\n" +
				peerMessageStyle.Render(railTranscript(d.body, width))
		}
		return peerMessageStyle.Render(wrapPrefixedTranscript(foldCollapsedGlyph, d.label, width))
	case transcriptPlain:
		return peerMessageStyle.Render(indentTranscript(d.body, width))
	case transcriptReasoning:
		return reasoningStyle.Render(indentTranscript(d.body, width))
	case transcriptMemory:
		return memoryStyle.Render(wrapPrefixedTranscript("✎", d.body, width))
	case transcriptSystem:
		return systemStyle.Render(indentTranscript(d.body, width))
	case transcriptHidden:
		return ""
	}
	return ""
}

func formatUserAttachmentBadges(attachments []apiAttachment) string {
	if len(attachments) == 0 {
		return ""
	}
	parts := make([]string, 0, len(attachments))
	for _, att := range attachments {
		name := strings.TrimSpace(att.Filename)
		if name == "" {
			name = strings.TrimSpace(att.Name)
		}
		if name == "" && att.Path != "" {
			name = filepath.Base(att.Path)
		}
		if name == "" {
			name = "image"
		}
		if att.Bytes > 0 {
			parts = append(parts, fmt.Sprintf("[Image · %s (%s)]", name, humanSize(att.Bytes)))
		} else {
			parts = append(parts, fmt.Sprintf("[Image · %s]", name))
		}
	}
	return strings.Join(parts, " ")
}

// wrapPrefixedTranscript wraps body to the prose column and paints glyph on
// the first line. Continuation lines share that column, matching the
// composer's "❯ " / "  " prompt func.
func wrapPrefixedTranscript(glyph, body string, width int) string {
	return prefixTranscript(glyph, wrapPlain(body, max(1, width-transcriptAlign)))
}

// indentTranscript wraps body to the prose column and indents every
// non-empty line, for rows that have no role glyph of their own.
func indentTranscript(body string, width int) string {
	return prefixTranscript("", wrapPlain(body, max(1, width-transcriptAlign)))
}

// railTranscript wraps an expanded envelope body and hangs the collapse
// rail in the fold-chevron column so every body row is a collapse target.
func railTranscript(body string, width int) string {
	return prefixTranscriptRail(wrapPlain(body, max(1, width-transcriptAlign)))
}

// prefixTranscriptRail paints foldRailGlyph on every line, including
// paragraph gaps, so the left edge is a continuous collapse control.
func prefixTranscriptRail(text string) string {
	text = strings.Trim(text, "\n")
	mark := foldRailGlyph + " "
	pad := strings.Repeat(" ", max(0, transcriptAlign-lipgloss.Width(mark)))
	lead := pad + mark
	if text == "" {
		return strings.TrimRight(lead, " ")
	}
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		if strings.TrimSpace(line) == "" {
			lines[i] = strings.TrimRight(lead, " ")
			continue
		}
		lines[i] = lead + line
	}
	return strings.Join(lines, "\n")
}

// prefixTranscript hangs glyph in the composer-❯ column and starts every
// line of text on transcriptAlign. Empty paragraph gaps stay empty.
func prefixTranscript(glyph, text string) string {
	text = strings.Trim(text, "\n")
	mark := ""
	if glyph != "" {
		mark = glyph + " "
	}
	pad := strings.Repeat(" ", max(0, transcriptAlign-lipgloss.Width(mark)))
	lead := pad + mark
	indent := strings.Repeat(" ", transcriptAlign)
	if text == "" {
		return strings.TrimRight(lead, " ")
	}
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		switch {
		case i == 0:
			lines[i] = lead + line
		case strings.TrimSpace(line) == "":
			// paragraph gap
		default:
			lines[i] = indent + line
		}
	}
	return strings.Join(lines, "\n")
}

// Fold chevrons live in the two-column gutter to the left of the shared
// glyph column. Tool cards keep ✓/● on that column; the chevron is how
// you tell a collapsed one-liner from an open REPL/diff. Peer envelopes
// reuse the same glyphs on the glyph column itself.
const (
	foldCollapsedGlyph = "▸"
	foldExpandedGlyph  = "▾"
	// foldRailGlyph is the left-edge line on an expanded card body. It
	// continues the fold chevron so the user can collapse from anywhere
	// in the open block without scrolling back to the header. The chrome
	// is just this mark — never a model name or other label.
	foldRailGlyph = "│"
)

// shiftTranscriptGutter insets an already-prefixed block (tool cards, the
// queue) so its own glyph sits on the conversation glyph column.
func shiftTranscriptGutter(block string) string {
	if block == "" {
		return block
	}
	pad := strings.Repeat(" ", transcriptGutter)
	lines := strings.Split(block, "\n")
	for i, line := range lines {
		if strings.TrimSpace(line) == "" {
			continue
		}
		lines[i] = pad + line
	}
	return strings.Join(lines, "\n")
}

// prefixToolGutter hangs the fold chevron (or the tab caret) in the gutter
// so the tool icon stays on the conversation glyph column. Expanded body
// lines get the collapse rail in that same gutter; collapsed body lines
// (there should not be any) keep the plain gutter.
func prefixToolGutter(block string, expanded, focused bool) string {
	if block == "" {
		return block
	}
	mark := foldCollapsedGlyph
	style := hintStyle
	if expanded {
		mark = foldExpandedGlyph
	}
	if focused {
		mark = "›"
		style = lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor))
	}
	prefix := style.Render(mark) + " "
	gutter := strings.Repeat(" ", transcriptGutter)
	rail := hintStyle.Render(foldRailGlyph) + " "
	lines := strings.Split(block, "\n")
	for i, line := range lines {
		if strings.TrimSpace(line) == "" {
			if expanded && i > 0 {
				lines[i] = strings.TrimRight(rail, " ")
			}
			continue
		}
		if i == 0 {
			lines[i] = prefix + line
			continue
		}
		if expanded {
			lines[i] = rail + line
			continue
		}
		lines[i] = gutter + line
	}
	return strings.Join(lines, "\n")
}

// systemEntryBody is the note without transport framing: the [background job]
// tag is machine routing, not something to paint.
func systemEntryBody(entry message) string {
	body := strings.TrimSpace(entry.body)
	if entry.kind == "background" || backgroundJobText(body) {
		body = strings.TrimSpace(strings.TrimPrefix(body, "[background job]"))
	}
	return body
}

// systemLabelLimit keeps a system label to one comfortable transcript line.
const systemLabelLimit = 96

// systemSummary reduces a system note to one succinct line. detail is the full
// note when it carries more than its label; a note that IS its label returns
// detail == "" and renders as a plain one-line marker (lifecycle notes,
// model changes, goal pauses stay exactly as they are).
func systemSummary(body string) (label, detail string) {
	if job, ok := backgroundJobSummary(body); ok {
		return job, body
	}
	first := body
	rest := false
	if index := strings.IndexByte(body, '\n'); index >= 0 {
		first = strings.TrimSpace(body[:index])
		rest = strings.TrimSpace(body[index:]) != ""
	}
	if runes := []rune(first); len(runes) > systemLabelLimit {
		return string(runes[:systemLabelLimit-1]) + "…", body
	}
	if rest {
		return first, body
	}
	return first, ""
}

// backgroundJobSummary names the settled jobs instead of the notice prose:
// "label (status)" for one job, a count for a batch. The job id and output
// previews live in the folded detail.
func backgroundJobSummary(body string) (string, bool) {
	first, _, _ := strings.Cut(body, "\n")
	if !strings.HasSuffix(strings.TrimSpace(first), "background job finished.") &&
		!strings.HasSuffix(strings.TrimSpace(first), "background jobs finished.") {
		return "", false
	}
	jobs := make([]string, 0, 2)
	for _, line := range strings.Split(body, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "- ") {
			continue
		}
		job := strings.TrimPrefix(line, "- ")
		// "label (status, job id)" → "label (status)": the id is for the REPL.
		if index := strings.LastIndex(job, ", job "); index >= 0 && strings.HasSuffix(job, ")") {
			job = job[:index] + ")"
		}
		jobs = append(jobs, job)
	}
	switch len(jobs) {
	case 0:
		return "", false
	case 1:
		return "Background job settled — " + jobs[0], true
	default:
		return "Background jobs settled — " + strconv.Itoa(len(jobs)) + " finished", true
	}
}
