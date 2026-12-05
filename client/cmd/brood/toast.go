package main

import (
	"strings"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// Toasts are a floating overlay, not chrome. They sit under the navbar on the
// top right, overwrite the transcript in that corner, and stack downward the
// way a web app's toasts do. Each toast is a padded card with a minimum width
// so a short notice still reads as a toast; long copy wraps onto extra lines
// instead of clipping. They never add rows or steal width from the top bar.
const (
	toastPadX      = 1
	toastInnerPadX = 3
	toastInnerPadY = 1
	toastMinWidth  = 32
	toastMaxWidth  = 48
	toastMaxStack  = 4
)

type toastItem struct {
	text string
	kind footerNoticeKind
}

var toastStyle = lipgloss.NewStyle().
	Background(lipgloss.Color("236")).
	Foreground(lipgloss.Color("250"))

func toastStyleFor(kind footerNoticeKind) lipgloss.Style {
	switch kind {
	case noticeCopy:
		return toastStyle.Foreground(lipgloss.Color(completionColor))
	case noticeConnection:
		return toastStyle.Foreground(lipgloss.Color(attentionColor))
	default:
		return toastStyle
	}
}

// toastStack lists every notice that should paint as a toast, highest-urgency
// first so the stack reads newest/most important at the top. Connection state
// while the BEAM is down is the only exclusive toast: nothing else is
// trustworthy then. Otherwise critical alerts (updates, retrieval, system warnings)
// coexist and stack. Persistent goals live in the plan/activity area; in-place copy
// confirmations flash without spawning toasts.
func (m model) toastStack(now time.Time) []toastItem {
	if m.beamStatus() != "" {
		if m.updateRestarting {
			return []toastItem{{text: updateRestartingStatus, kind: noticeConnection}}
		}
		return []toastItem{{text: "BEAM disconnected · /daemon restart", kind: noticeConnection}}
	}

	items := make([]toastItem, 0, toastMaxStack)
	frame := spinnerFrames[m.spinnerFrame%len(spinnerFrames)]
	// Connecting… lives on the top-bar idle/active slot. Retrieving an
	// existing conversation is still a toast: it is not a fleet status.
	if !m.creatingAgent && m.retrieving && m.activeAgentID != "" {
		items = append(items, toastItem{text: frame + " Retrieving…", kind: noticeConnection})
	}
	if m.status != "" && m.status != "Connected" && m.status != connectingStatusLabel && !m.statusChangedAt.IsZero() && now.Sub(m.statusChangedAt) < noticeTTL(m.status) {
		// Routine copy confirmations flash in-place and must not spawn toasts.
		if !strings.HasPrefix(m.status, "Copied") {
			items = append(items, toastItem{text: m.status, kind: noticeFeedback})
		}
	}
	if m.updateReady {
		items = append(items, toastItem{text: updateReadyNotice, kind: noticeUpdate})
	} else if m.updateAvailable != "" && !m.updating {
		items = append(items, toastItem{text: m.updateAvailable + " available — /update to install", kind: noticeUpdate})
	}
	if len(items) > toastMaxStack {
		items = items[:toastMaxStack]
	}
	return items
}

func toastAvailableWidth(contentWidth int) int {
	return max(1, contentWidth-toastPadX)
}

func toastStackWidth(items []toastItem, contentWidth int) int {
	available := toastAvailableWidth(contentWidth)
	maxW := min(toastMaxWidth, available)
	minW := min(toastMinWidth, maxW)
	width := minW
	for _, item := range items {
		text := strings.TrimSpace(item.text)
		if text == "" {
			continue
		}
		want := lipgloss.Width(text) + 2*toastInnerPadX
		if want > width {
			width = want
		}
	}
	if width > maxW {
		return maxW
	}
	return width
}

func renderToastCard(item toastItem, width int) []string {
	text := strings.TrimSpace(item.text)
	if text == "" || width < 1 {
		return nil
	}
	inner := max(1, width-2*toastInnerPadX)
	body := strings.Split(wrapPlain(text, inner), "\n")
	style := toastStyleFor(item.kind)
	side := strings.Repeat(" ", toastInnerPadX)
	blank := style.Render(strings.Repeat(" ", width))
	lines := make([]string, 0, len(body)+2*toastInnerPadY)
	for i := 0; i < toastInnerPadY; i++ {
		lines = append(lines, blank)
	}
	for _, line := range body {
		padded := line + strings.Repeat(" ", max(0, inner-lipgloss.Width(line)))
		lines = append(lines, style.Render(side+padded+side))
	}
	for i := 0; i < toastInnerPadY; i++ {
		lines = append(lines, blank)
	}
	return lines
}

func renderToastStack(items []toastItem, contentWidth int) string {
	width := toastStackWidth(items, contentWidth)
	lines := make([]string, 0, len(items)*4)
	for _, item := range items {
		card := renderToastCard(item, width)
		if len(card) == 0 {
			continue
		}
		if len(lines) > 0 {
			// A blank overlay row lets the transcript show through between
			// cards so the stack reads as separate toasts, not one slab.
			lines = append(lines, "")
		}
		lines = append(lines, card...)
	}
	return strings.Join(lines, "\n")
}

// toastStartRow is the first content row a toast may overwrite: under the
// shared navbar and its blank separator. Inline mode has no top bar, so
// the stack starts at the top of the painted view.
func (m model) toastStartRow() int {
	if m.inline {
		return 0
	}
	return topBarHeight
}

func (m model) overlayToasts(view string) string {
	items := m.toastStack(time.Now())
	if len(items) == 0 {
		return view
	}
	width := m.contentWidth()
	block := renderToastStack(items, width)
	if strings.TrimSpace(xansi.Strip(block)) == "" {
		return view
	}
	return overlayRight(view, block, m.toastStartRow(), width, toastPadX)
}

// overlayRight paints block on top of view, right-aligned with rightPad columns
// of inset. Literally empty overlay lines are skipped so a stack gap shows the
// base content through; padded (space-filled) card rows still paint. The
// view's line count is unchanged.
func overlayRight(view, block string, startRow, width, rightPad int) string {
	if width < 1 || block == "" {
		return view
	}
	overlayLines := strings.Split(block, "\n")
	lines := strings.Split(view, "\n")
	for i, overlayLine := range overlayLines {
		if overlayLine == "" {
			continue
		}
		row := startRow + i
		if row < 0 || row >= len(lines) {
			continue
		}
		ow := lipgloss.Width(overlayLine)
		if ow < 1 {
			continue
		}
		x := max(0, width-rightPad-ow)
		dst := lines[row]
		if pad := width - lipgloss.Width(dst); pad > 0 {
			dst += strings.Repeat(" ", pad)
		}
		left := xansi.Cut(dst, 0, x)
		// The toast owns the corner through the right edge: leftover
		// transcript must not peek out beside the chip. rightPad is empty
		// inset, not a strip of the overwritten line.
		pad := strings.Repeat(" ", max(0, width-x-ow))
		lines[row] = left + "\x1b[0m" + overlayLine + "\x1b[0m" + pad
	}
	return strings.Join(lines, "\n")
}
