package main

import (
	"fmt"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// Every copy register lands text on the clipboard through copyToClipboard,
// posts a "Copied …" footer notice, and flashes the copied element
// reverse-video at the point of interaction so confirmation happens where the
// eye already is.
const copyFlashDuration = 300 * time.Millisecond

// copyNoticeTTL: a copy notice is confirmation, not information, so it decays
// faster than the general statusNoticeTTL. The class is derived from the
// shared "Copied" prefix every register uses, which keeps per-class TTL a
// one-line footer concern instead of new model state.
const copyNoticeTTL = 4 * time.Second

// Flash surfaces: which element renders reverse-video while the flash is live.
const (
	copyFlashNone        = ""
	copyFlashTranscript  = "transcript"  // the last assistant message
	copyFlashAgentRow    = "agentRow"    // the selected agent list row
	copyFlashModelRow    = "modelRow"    // the selected model picker row
	copyFlashSettingsRow = "settingsRow" // the selected settings row
)

// copyFlashExpiredMsg ends a flash. The generation guards against an expiry
// racing a newer flash: only the tick belonging to the latest copy clears it.
type copyFlashExpiredMsg struct{ gen int }

func (m *model) startCopyFlash(surface string) tea.Cmd {
	m.copyFlashSurface = surface
	m.copyFlashGen++
	gen := m.copyFlashGen
	if surface == copyFlashTranscript {
		// The transcript memoizes rendered rows; invalidate so the flashed
		// row re-renders reversed now and normally after expiry.
		m.renderedMessages = nil
		m.refreshConversation()
	}
	return tea.Tick(copyFlashDuration, func(time.Time) tea.Msg { return copyFlashExpiredMsg{gen} })
}

func (m model) handleCopyFlashExpired(msg copyFlashExpiredMsg) (model, tea.Cmd) {
	if msg.gen != m.copyFlashGen || m.copyFlashSurface == copyFlashNone {
		return m, nil
	}
	surface := m.copyFlashSurface
	m.copyFlashSurface = copyFlashNone
	if surface == copyFlashTranscript {
		m.renderedMessages = nil
		m.refreshConversation()
	}
	return m, nil
}

// flashReverse repaints a rendered block as plain reverse-video text. Styled
// content carries its own ANSI resets that would cancel an outer reverse
// mid-line, so the flash strips first: a plain inverted block reads as "this
// is what you copied" for its 300ms life.
func flashReverse(rendered string) string {
	style := lipgloss.NewStyle().Reverse(true)
	lines := strings.Split(xansi.Strip(rendered), "\n")
	for index, line := range lines {
		if line != "" {
			lines[index] = style.Render(line)
		}
	}
	return strings.Join(lines, "\n")
}

// copyLastAssistant is the shared register behind ctrl+y and /copy.
func (m *model) copyLastAssistant() tea.Cmd {
	text := m.lastAssistantBody()
	if text == "" {
		m.status = "No response to copy"
		return nil
	}
	m.status = fmt.Sprintf("Copied %d characters", utf8.RuneCountInString(text))
	return tea.Batch(copyToClipboardCmd(text), m.startCopyFlash(copyFlashTranscript))
}

// copyLastCodeBlock copies the last fenced code block of the last assistant
// message (/copy code). Cycling through earlier blocks is deliberately v2.
func (m *model) copyLastCodeBlock() tea.Cmd {
	block, ok := lastCodeBlock(m.lastAssistantBody())
	if !ok {
		m.status = "No code block in the last response"
		return nil
	}
	m.status = fmt.Sprintf("Copied code block (%d lines)", strings.Count(block, "\n")+1)
	return tea.Batch(copyToClipboardCmd(block), m.startCopyFlash(copyFlashTranscript))
}

// copyLastURL copies the last URL anywhere in the transcript (/copy url).
func (m *model) copyLastURL() tea.Cmd {
	url, ok := lastTranscriptURL(m.messages)
	if !ok {
		m.status = "No URL in the transcript"
		return nil
	}
	m.status = "Copied " + url
	return tea.Batch(copyToClipboardCmd(url), m.startCopyFlash(copyFlashTranscript))
}

// lastCodeBlock returns the final ``` fenced block in a markdown body.
func lastCodeBlock(markdown string) (string, bool) {
	blocks := make([]string, 0)
	var current []string
	inBlock := false
	for _, line := range strings.Split(markdown, "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "```") {
			if inBlock {
				blocks = append(blocks, strings.Join(current, "\n"))
				current = nil
			}
			inBlock = !inBlock
			continue
		}
		if inBlock {
			current = append(current, line)
		}
	}
	if len(blocks) == 0 {
		return "", false
	}
	return blocks[len(blocks)-1], true
}

var urlPattern = regexp.MustCompile(`https?://[^\s<>"')\]]+`)

// lastTranscriptURL scans messages newest-first and returns the last URL in
// the newest message that contains one, trimming trailing punctuation that
// prose attaches to links.
func lastTranscriptURL(messages []message) (string, bool) {
	for index := len(messages) - 1; index >= 0; index-- {
		found := urlPattern.FindAllString(messages[index].body, -1)
		if len(found) == 0 {
			continue
		}
		return strings.TrimRight(found[len(found)-1], ".,;:!?"), true
	}
	return "", false
}
