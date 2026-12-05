package main

import (
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

func toastRowOf(rows []string, text string) int {
	for i, row := range rows {
		if strings.Contains(row, text) {
			return i
		}
	}
	return -1
}

// lastChangedRow is the last row the overlay rewrote, starting at from.
// Used to check that chrome below a (possibly wrapped) toast stays put.
func toastTextColumn(contentWidth, cardWidth int) int {
	return framePadX + contentWidth - toastPadX - cardWidth + toastInnerPadX
}

func toastHugsRight(row, needle string, contentWidth, cardWidth int) bool {
	idx := strings.Index(row, needle)
	return idx == toastTextColumn(contentWidth, cardWidth)
}

func lastChangedRow(before, after []string, from int) int {
	last := -1
	for i := from; i < len(after) && i < len(before); i++ {
		if after[i] != before[i] {
			last = i
			continue
		}
		if last >= 0 {
			break
		}
	}
	return last
}

func toastCardLines(t *testing.T, text string) []string {
	t.Helper()
	block := renderToastStack([]toastItem{{text: text, kind: noticeFeedback}}, 80)
	if block == "" {
		t.Fatal("empty toast card")
	}
	return strings.Split(xansi.Strip(block), "\n")
}

// Toasts overwrite the transcript under the navbar on the top right. They
// are not a chip in the bar, they do not add rows, and the left side of the
// overwritten row still belongs to the conversation.
func TestToastsOverlayTranscriptUnderTheNavbar(t *testing.T) {
	m := longTranscriptModel()
	before := frameRows(m)
	m.status = "Feedback cancelled"
	m.statusChangedAt = time.Now()
	rows := frameRows(m)

	if len(rows) != m.height {
		t.Fatalf("frame with a toast = %d rows, want %d", len(rows), m.height)
	}
	if strings.Contains(rows[0], "Feedback") {
		t.Fatalf("toast leaked into the navbar: %q", rows[0])
	}
	if !strings.Contains(rows[0], "Brood Agent") {
		t.Fatalf("navbar lost branding: %q", rows[0])
	}
	at := toastRowOf(rows, "Feedback cancelled")
	if at < topBarHeight {
		t.Fatalf("toast should sit under the navbar, found row %d\n%s", at, strings.Join(rows, "\n"))
	}
	cardW := toastStackWidth(m.toastStack(time.Now()), m.contentWidth())
	if !toastHugsRight(rows[at], "Feedback cancelled", m.contentWidth(), cardW) {
		t.Fatalf("toast should hug the top right (start=%d): %q", strings.Index(rows[at], "Feedback cancelled"), rows[at])
	}
	if before[at] == rows[at] {
		t.Fatalf("toast did not overwrite the transcript under the navbar:\nbefore %q\nafter  %q", before[at], rows[at])
	}
	end := lastChangedRow(before, rows, topBarHeight)
	if end < at {
		t.Fatalf("toast overwrite ended before the text row: text=%d end=%d", at, end)
	}
	if strings.Join(rows[end+1:], "\n") != strings.Join(before[end+1:], "\n") {
		t.Fatalf("toast moved the frame below itself")
	}
}

// Live notices stack instead of multiplexing into one chip: a fresh copy
// confirmation sits above an update notice, both visible, both right-aligned,
// with a gap so they read as two cards.
func TestToastsStackLikeWebToasts(t *testing.T) {
	m := longTranscriptModel()
	before := frameRows(m)
	m.status = "Feedback cancelled"
	m.statusChangedAt = time.Now()
	m.updateAvailable = "v9.9.9"
	rows := frameRows(m)

	copyAt := toastRowOf(rows, "Feedback cancelled")
	updateAt := toastRowOf(rows, "v9.9.9 available")
	if copyAt < topBarHeight || updateAt < 0 {
		t.Fatalf("stack missing a toast (feedback=%d update=%d)\n%s", copyAt, updateAt, strings.Join(rows, "\n"))
	}
	if copyAt >= updateAt {
		t.Fatalf("feedback toast should stack above the update toast: feedback=%d update=%d", copyAt, updateAt)
	}
	if strings.Contains(rows[0], "Feedback") || strings.Contains(rows[0], "v9.9.9") {
		t.Fatalf("stacked toasts leaked into the navbar: %q", rows[0])
	}
	cardW := toastStackWidth(m.toastStack(time.Now()), m.contentWidth())
	if !toastHugsRight(rows[copyAt], "Feedback cancelled", m.contentWidth(), cardW) {
		t.Fatalf("feedback toast is not right-aligned: %q", rows[copyAt])
	}
	if !toastHugsRight(rows[updateAt], "v9.9.9 available", m.contentWidth(), cardW) {
		t.Fatalf("update toast is not right-aligned: %q", rows[updateAt])
	}
	gap := false
	for i := copyAt + 1; i < updateAt; i++ {
		if rows[i] == before[i] {
			gap = true
			break
		}
	}
	if !gap {
		t.Fatalf("stacked toasts should leave a gap so they read as separate cards\n%s", strings.Join(rows[copyAt:updateAt+1], "\n"))
	}
}

func TestConnectedDoesNotToast(t *testing.T) {

	m := longTranscriptModel()
	m.status = "Connected"
	m.statusChangedAt = time.Now()
	rows := frameRows(m)
	if toastRowOf(rows, "Connected") >= 0 {
		t.Fatalf("idle Connected sentinel must not toast:\n%s", strings.Join(rows, "\n"))
	}
}

// Creating a conversation used to raise two Connecting… toasts: one from
// creatingAgent and one from the stamped m.status copy. The handshake
// belongs once, on the top bar, in the idle/active slot.
func TestConnectingLivesOnTheTopBarNotAsToasts(t *testing.T) {
	m := longTranscriptModel()
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "backend", Status: "idle"},
		{ID: "agent-2", Status: "running"},
	}
	m.creatingAgent = true
	m.status = connectingStatusLabel
	m.statusChangedAt = time.Now()
	m.loading = true

	rows := frameRows(m)
	joined := strings.Join(rows, "\n")
	if count := strings.Count(joined, connectingStatusLabel); count != 1 {
		t.Fatalf("Connecting… should render once, got %d:\n%s", count, joined)
	}
	if !strings.Contains(rows[0], connectingStatusLabel) {
		t.Fatalf("Connecting… belongs on the top bar: %q", rows[0])
	}
	if toastRowOf(rows[topBarHeight:], connectingStatusLabel) >= 0 {
		t.Fatalf("Connecting… must not toast under the navbar:\n%s", joined)
	}
	if strings.Contains(rows[0], "idle") || strings.Contains(rows[0], "active") {
		t.Fatalf("Connecting… should replace idle/active: %q", rows[0])
	}
}

func TestToastStackDropsNothingWhileBEAMIsDown(t *testing.T) {
	m := longTranscriptModel()
	m.status = "Copied 12 characters"
	m.statusChangedAt = time.Now()
	m.updateAvailable = "v9.9.9"
	m.backendStopped = true
	rows := frameRows(m)
	if toastRowOf(rows, "BEAM disconnected") < topBarHeight {
		t.Fatalf("disconnect toast missing:\n%s", strings.Join(rows, "\n"))
	}
	if toastRowOf(rows, "Copied") >= 0 || toastRowOf(rows, "v9.9.9") >= 0 {
		t.Fatalf("stale notices stacked over a dead backend:\n%s", strings.Join(rows, "\n"))
	}
}

func TestOverlayRightPaintsTopRightWithoutChangingHeight(t *testing.T) {
	base := strings.Join([]string{
		"navbar row",
		"separator",
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
		"cccccccccccccccccccccccccccccccccccccccc",
	}, "\n")
	chip := toastStyle.Render(" hello ")
	out := overlayRight(base, chip, 2, 40, 1)
	lines := strings.Split(xansi.Strip(out), "\n")
	if len(lines) != 5 {
		t.Fatalf("overlay changed height: %d", len(lines))
	}
	if strings.Contains(lines[0], "hello") || strings.Contains(lines[1], "hello") {
		t.Fatalf("overlay painted above the start row: %#v", lines)
	}
	trimmed := strings.TrimRight(lines[2], " ")
	if !strings.HasSuffix(trimmed, "hello") {
		t.Fatalf("overlay is not right-aligned on the start row: %q", lines[2])
	}
	if strings.Index(lines[2], "hello") < 20 {
		t.Fatalf("overlay should sit on the right: %q", lines[2])
	}
	if strings.Contains(lines[3], "hello") {
		t.Fatalf("single-line overlay spilled: %q", lines[3])
	}
}

func TestToastCardHasPaddingAndMinimumWidth(t *testing.T) {
	lines := toastCardLines(t, "Copied 12 characters")
	if len(lines) < 1+2*toastInnerPadY {
		t.Fatalf("card too short to include padding: %#v", lines)
	}
	if strings.TrimSpace(lines[0]) != "" || strings.TrimSpace(lines[len(lines)-1]) != "" {
		t.Fatalf("card is missing vertical padding: %#v", lines)
	}
	if !strings.Contains(strings.Join(lines, "\n"), "Copied 12 characters") {
		t.Fatalf("card lost its text: %#v", lines)
	}
	width := lipgloss.Width(lines[0])
	if width < toastMinWidth {
		t.Fatalf("card width = %d, want at least %d: %q", width, toastMinWidth, lines[0])
	}
	for i, line := range lines {
		if got := lipgloss.Width(line); got != width {
			t.Fatalf("card line %d width = %d, want %d: %q", i, got, width, line)
		}
	}
}

func TestLongToastWrapsInsteadOfClipping(t *testing.T) {
	text := strings.Repeat("daemon request failed: connection reset by peer; ", 4)
	lines := toastCardLines(t, text)
	joined := strings.Join(lines, "\n")
	if strings.Contains(joined, "…") {
		t.Fatalf("long toast clipped instead of wrapping: %#v", lines)
	}
	body := 0
	for _, line := range lines {
		if strings.TrimSpace(line) != "" {
			body++
		}
	}
	if body < 2 {
		t.Fatalf("long toast stayed on one line: %#v", lines)
	}
	plain := strings.Join(strings.Fields(joined), " ")
	want := strings.Join(strings.Fields(text), " ")
	if plain != want {
		t.Fatalf("wrapped toast lost copy:\n got %q\nwant %q", plain, want)
	}
}

func TestToastKeepsUpdateWordIntact(t *testing.T) {
	m := longTranscriptModel()
	m.updateAvailable = "v0.3.15"
	rows := frameRows(m)
	joined := strings.Join(rows, "\n")
	if !strings.Contains(joined, "install") {
		t.Fatalf("update toast lost install: %q", joined)
	}
	if strings.Contains(joined, "instal…") || strings.Contains(joined, "instal ") {
		t.Fatalf("update toast was clipped mid-word: %q", joined)
	}
	if strings.Contains(rows[0], "v0.3.15") {
		t.Fatalf("update toast leaked into the navbar: %q", rows[0])
	}
}

// Overlay screens share the conversation navbar, so a toast must still start
// under that bar rather than painting over Brood Agent.
func TestToastsStayUnderSharedNavbarOnOverlays(t *testing.T) {
	m := longTranscriptModel()
	m.showAgentList = true
	m.status = "Feedback cancelled"
	m.statusChangedAt = time.Now()
	rows := frameRows(m)
	if !strings.Contains(rows[0], "Brood Agent") {
		t.Fatalf("overlay navbar missing branding: %q", rows[0])
	}
	if strings.Contains(rows[0], "Feedback") {
		t.Fatalf("toast painted over the shared navbar: %q", rows[0])
	}
	if toastRowOf(rows, "Feedback cancelled") < topBarHeight {
		t.Fatalf("toast should sit under the shared navbar\n%s", strings.Join(rows, "\n"))
	}
}

func TestFeedbackToastUsesGrayChipOnTheOverlay(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := longTranscriptModel()
	m.status = "Feedback cancelled"
	m.statusChangedAt = time.Now()
	view := m.View()
	if !strings.Contains(xansi.Strip(view), "Feedback cancelled") {
		t.Fatalf("feedback toast missing from the frame: %q", xansi.Strip(view))
	}
	if strings.Contains(xansi.Strip(renderTopBar(m.topBarData())), "Feedback") {
		t.Fatalf("feedback toast leaked into the navbar")
	}
	if !strings.Contains(view, "48;5;236") {
		t.Fatalf("toast is not painted on the gray chip: %q", view)
	}
}

func TestCopyDoesNotToastOnTheOverlay(t *testing.T) {
	m := longTranscriptModel()
	m.status = "Copied 42 characters"
	m.statusChangedAt = time.Now()
	view := m.View()
	if strings.Contains(xansi.Strip(view), "Copied 42 characters") {
		t.Fatalf("copy confirmation must flash in-place and not spawn a toast: %q", xansi.Strip(view))
	}
}

func TestStandingGoalDoesNotToast(t *testing.T) {
	m := longTranscriptModel()
	m.goal = "ship the feature"
	m.goalStatus = "active"
	m.goalTurns = 2
	if items := m.toastStack(time.Now()); len(items) != 0 {
		t.Fatalf("standing goal must not produce toast items: %#v", items)
	}
	rows := frameRows(m)
	// Must not toast under the navbar (the overlay area).
	if toastRowOf(rows[:topBarHeight+6], "Goal (active)") >= 0 {
		t.Fatalf("standing goal must not overlay the transcript under the navbar:\n%s", strings.Join(rows, "\n"))
	}
	view := xansi.Strip(m.View())
	if !strings.Contains(view, "Goal (active · turn 2): ship the feature") {
		t.Fatalf("goal missing from activity/plan area: %q", view)
	}
}
