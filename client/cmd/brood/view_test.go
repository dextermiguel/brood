package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

func TestThemeKeepsAssistantCodeNeutralAndTodoStatesDistinct(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	inlineCode := m.renderMarkdown("Use `mix test`.")
	if strings.Contains(inlineCode, "[38;5;203m") {
		t.Fatalf("assistant inline code should not use the failure-red color: %q", inlineCode)
	}
	if !strings.Contains(inlineCode, "[38;5;255;48;5;238m") {
		t.Fatalf("assistant inline code should use the neutral foreground: %q", inlineCode)
	}

	m.todos = []todoItem{{Task: "finished", Done: true}, {Task: "current"}, {Task: "next"}}
	if todos := todoItemText(m.renderTodos()); todos != "  ✓ finished\n  ● current\n  ○ next" {
		t.Fatalf("todo state labels should remain distinct: %q", todos)
	}
}

// Every full-screen overlay shares one frame: content anchored to the bottom
// the conversation top bar, content under it, and the white Agents ← navbar
// pinned to the last row — so switching screens never moves the chrome.
func TestEveryOverlayPinsTheBroodNavbarToTheBottomRow(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{{ID: "agent-1", Status: "idle"}}
	m.provider, m.model = "codex", "gpt-5.6-terra"

	views := map[string]string{
		"agents":   m.agentListView(),
		"model":    m.modelListView(),
		"login":    m.loginView(),
		"help":     m.helpView(),
		"settings": m.settingsView(),
	}
	for name, view := range views {
		lines := strings.Split(xansi.Strip(view), "\n")
		if len(lines) != m.contentHeight() {
			t.Errorf("%s view is %d lines, want the content height %d", name, len(lines), m.contentHeight())
		}
		if last := lines[len(lines)-1]; !strings.HasPrefix(last, "Agents ←") {
			t.Errorf("%s view must end on the pinned Agents ← navbar: %q", name, last)
		}
		if !strings.HasPrefix(lines[0], "Brood Agent") {
			t.Errorf("%s view must start on the shared Brood Agent top bar: %q", name, lines[0])
		}
	}
}

func TestTodoBlockFoldsLongListsAndShowsPriorityBadges(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	m.todos = []todoItem{
		{Task: "shipped", Done: true},
		{Task: "fix auth loop", Priority: "P0"},
		{Task: "wire supervisor", Priority: "P1"},
		{Task: "add tests"},
		{Task: "polish styling", Priority: "P2"},
		{Task: "write docs"},
	}
	block := todoItemText(m.renderTodos())
	want := "  ✓ shipped\n  ● P0 fix auth loop\n  ○ P1 wire supervisor\n  ○ add tests\n  … +2 more"
	if block != want {
		t.Fatalf("todo block = %q, want %q", block, want)
	}
	if height := m.todoHeight(); height != 5 {
		t.Fatalf("todoHeight = %d, want the rendered plan rows", height)
	}

	m.todos = []todoItem{{Task: "one", Done: true}, {Task: "two", Done: true}}
	if block := xansi.Strip(m.renderTodos()); block != "  ✓ 2/2 done" {
		t.Fatalf("a finished todo list should collapse to a single summary line: %q", block)
	}
}

// ctrl+t folds the TODO block down to its header row and back, reclaiming the
// transcript rows it occupied.
func TestCtrlTTogglesTheTodoBlock(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.todos = []todoItem{{Task: "done", Done: true}, {Task: "current"}, {Task: "next"}}
	if height := m.todoHeight(); height != 3 {
		t.Fatalf("expanded todo block = %d rows, want 3", height)
	}

	folded, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlT})
	if !consumed {
		t.Fatal("ctrl+t should be consumed as the todo toggle")
	}
	if block := xansi.Strip(folded.renderTodos()); block != "" {
		t.Fatalf("folded todo block = %q, want empty (tally is hidden with the plan)", block)
	}
	if height := folded.todoHeight(); height != 0 {
		t.Fatalf("folded todo block = %d rows, want 0", height)
	}

	restored, _, _ := folded.handleKey(tea.KeyMsg{Type: tea.KeyCtrlT})
	if height := restored.todoHeight(); height != 3 {
		t.Fatalf("toggling again should restore the block, got %d rows", height)
	}
}

// The plan block gives each color one meaning: the bold completion green
// (shared with the footer's copy confirmation) marks the progress counter,
// the tool-call green (114) marks every ✓, accent red marks only the current
// glyph, and the current task text is neutral white. Backfilled done rows
// recede into the same gray as the header so they read as context, not work.
func TestTodoBlockColorsMatchToolCallSemantics(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	m.todos = []todoItem{{Task: "shipped", Done: true}, {Task: "current"}, {Task: "next"}}
	lines := strings.Split(m.renderTodos(), "\n")
	if !strings.Contains(lines[0], "38;5;114") || strings.Contains(lines[0], "\x1b[1mshipped") {
		t.Fatalf("a backfilled done row wants the tool-call green ✓ and quiet task text: %q", lines[0])
	}
	if !strings.Contains(lines[1], "38;5;196") || !strings.Contains(lines[1], "\x1b[1mcurrent") {
		t.Fatalf("current row wants an accent glyph and bold uncolored task text: %q", lines[1])
	}
	if strings.Contains(lines[2], "38;5;196") || strings.Contains(lines[2], "38;5;114") {
		t.Fatalf("pending rows should stay quiet gray: %q", lines[2])
	}

	m.todos = []todoItem{{Task: "one", Done: true}}
	finished := m.renderTodos()
	if !strings.Contains(finished, "38;5;114") {
		t.Fatalf("finished plan wants the ✓ in tool-call green: %q", finished)
	}
	if !strings.Contains(xansi.Strip(finished), "1/1 done") {
		t.Fatalf("finished plan should show 1/1 done summary: %q", finished)
	}
	m.todos = []todoItem{{Task: "one", Done: true}, {Task: "two", Done: false}}
	tally := m.renderTodos()
	if !strings.Contains(xansi.Strip(tally), "1/2 done") {
		t.Fatalf("mixed plan tally belongs on the last TODO row: %q", tally)
	}
	if !strings.Contains(tally, "38;5;"+completionColorANSI) {
		t.Fatalf("plan tally should use the completion green: %q", tally)
	}
}

// A short conversation hugs the composer: blank padding goes above the
// transcript, never between the newest message and the input.
// The transcript viewport and all fixed chrome must occupy exactly the window.
// An extra row makes the terminal scroll and exposes its default gray surface
// below the status bar.
func TestConversationFrameNeverOverflowsPastTheStatusBar(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 20, 24
	m.messages = []message{{role: "You", body: strings.Repeat("x\\n", 40)}}
	m.resize()
	m.conversation.GotoBottom()

	if got := lipgloss.Height(m.View()); got != m.height {
		t.Fatalf("frame height = %d, want window height %d", got, m.height)
	}
}

func TestShortTranscriptsAnchorToTheBottomOfTheViewport(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.messages = []message{{role: "Brood", body: "hello"}}
	m.resize()

	lines := plainViewportLines(m)
	if got := len(lines); got != m.conversation.Height {
		t.Fatalf("padded transcript is %d lines, want the viewport height %d", got, m.conversation.Height)
	}
	if last := lines[len(lines)-1]; !strings.Contains(last, "hello") {
		t.Fatalf("newest message should sit on the last transcript row: %q", last)
	}
	for _, line := range lines[:len(lines)-1] {
		if strings.TrimSpace(line) != "" {
			t.Fatalf("padding above a short transcript must be blank, got %q", line)
		}
	}
}

// Peer messages are routine fleet traffic: a single dim annotation with no
// body, no background band, and never the failure red, so they cannot be
// mistaken for the user speaking.
func TestPeerMessagesCollapseToADimAnnotation(t *testing.T) {
	// Tests run without a TTY, so force a profile to make styles observable.
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	// A registered sender shows its name; an unknown one falls back to the id.
	m.agents = []agentSummary{{ID: "ember-wasp", Name: "client-tui"}}
	row := m.renderTranscriptEntry(message{role: "Peer", body: "[from: ember-wasp]\n\nstatus?"})
	if xansi.Strip(row) != "  ▸ Received a message from client-tui" {
		t.Fatalf("peer message should collapse to its annotation: %q", row)
	}
	unknown := m.renderTranscriptEntry(message{role: "Peer", body: "[from: gone-agent]\n\nstatus?"})
	if xansi.Strip(unknown) != "  ▸ Received a message from gone-agent" {
		t.Fatalf("unknown sender should fall back to the id: %q", unknown)
	}
	sent := message{role: "Sent", body: "[to: ember-wasp]\n\nfindings attached"}
	m.expandedPeers = make(map[string]bool)
	row = m.renderTranscriptEntry(sent)
	if xansi.Strip(row) != "  ▸ Sent a message to client-tui" {
		t.Fatalf("sent message should collapse to its annotation: %q", row)
	}
	m.expandedPeers[peerMessageKey(sent)] = true
	row = m.renderTranscriptEntry(sent)
	if xansi.Strip(row) != "  ▾ Sent a message to client-tui\n  │ findings attached" {
		t.Fatalf("expanded sent message should reveal its body: %q", row)
	}
	if strings.Contains(row, "48;5;237") {
		t.Fatalf("peer messages must not carry the queue background band: %q", row)
	}
	if strings.Contains(row, "38;5;196") {
		t.Fatalf("peer annotation must not use the failure red: %q", row)
	}
	if !strings.Contains(row, "38;5;245") {
		t.Fatalf("peer annotation should use the quiet reasoning dim: %q", row)
	}

	// Pending messages use the same background-free surface, with their state
	// communicated by list order and the inline action instead of a badge.
	m.queuedInbox = []message{{role: "Queued", body: "[from: ember-wasp]\n\nlater"}}
	queued := m.renderTranscriptEntry(m.queuedInbox[0])
	if strings.Contains(queued, "48;5;237") {
		t.Fatalf("queued rows must not carry a background band: %q", queued)
	}
	plainQueued := xansi.Strip(queued)
	queuedLines := strings.Split(plainQueued, "\n")
	if len(queuedLines) != 2 || !strings.HasPrefix(strings.TrimSpace(queuedLines[1]), "#1 client-tui · later") ||
		!strings.HasSuffix(queuedLines[1], "queued") || lipgloss.Width(queuedLines[1]) != m.contentWidth() {
		t.Fatalf("queued row should right-anchor its state label: %q", plainQueued)
	}
	if strings.Contains(plainQueued, "⌛") || strings.Contains(plainQueued, "Queued") {
		t.Fatalf("queued row should not need a badge or repeated label: %q", plainQueued)
	}
}

func TestQueuedAndTodoBlocksStartWithGridlines(t *testing.T) {
	m := testModel()
	m.width = 40

	queued := xansi.Strip(m.renderPendingLane([]message{
		{role: "Queued", body: "first"},
		{role: "Queued", body: "second"},
	}, 3, "queued", "Enter to send · ↑ to edit"))
	queueLines := strings.Split(queued, "\n")
	if len(queueLines) != 3 || queueLines[0] != strings.Repeat(" ", m.contentWidth()) ||
		!strings.HasPrefix(strings.TrimSpace(queueLines[1]), "#1 first") || !strings.HasSuffix(queueLines[1], "Enter to send · ↑ to edit") ||
		lipgloss.Width(queueLines[1]) != m.contentWidth() || strings.TrimSpace(queueLines[2]) != "#2 second" {
		t.Fatalf("queued block should right-anchor actions on the FIFO head: %q", queued)
	}

	m.todos = []todoItem{{Task: "current"}}
	todo := xansi.Strip(m.renderTodos())
	if strings.HasPrefix(strings.TrimSpace(todo), "TODO") {
		t.Fatalf("TODO block should start on items, not a header: %q", todo)
	}
	if !strings.HasPrefix(strings.TrimSpace(todo), "● current") {
		t.Fatalf("TODO block should start on the current item: %q", todo)
	}
}

func TestQueueSitsAboveTheTodoListWithABlankBetween(t *testing.T) {
	m := testModel()
	m.width, m.height = 72, 24
	m.todos = []todoItem{{Task: "current"}, {Task: "next"}}
	m.queuedInbox = []message{{role: "Queued", body: "first"}, {role: "Queued", body: "second"}}
	m.resize()

	view := xansi.Strip(m.View())
	rows := strings.Split(view, "\n")
	todoAt, queueAt := -1, -1
	for i, row := range rows {
		trim := strings.TrimSpace(row)
		if todoAt < 0 && strings.HasPrefix(trim, "● current") {
			todoAt = i
		}
		if queueAt < 0 && strings.HasPrefix(trim, "#2 second") {
			queueAt = i
		}
	}
	if todoAt < 0 || queueAt < 0 {
		t.Fatalf("missing plan or queue in frame:\n%s", view)
	}
	if todoAt < queueAt+2 {
		t.Fatalf("plan starts at row %d, want it below the queue at %d:\n%s", todoAt, queueAt, view)
	}
	if strings.TrimSpace(rows[queueAt+1]) != "" {
		t.Fatalf("row after the queue = %q, want a blank spacer", rows[queueAt+1])
	}
	if !strings.Contains(rows[todoAt+1], "0/2 done") {
		t.Fatalf("last TODO row above the plan = %q, want the tally", rows[todoAt-1])
	}
}

func TestFooterCarriesPlanTallyWithTokenUsage(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.contextLimit, m.inputTokens, m.effort = 272_000, 7_000, "medium"
	m.todos = []todoItem{{Task: "one", Done: true}, {Task: "two"}, {Task: "three"}, {Task: "four"}, {Task: "five"}}
	m.queuedInbox = []message{{role: "Queued", body: "first"}}
	m.resize()

	rows := strings.Split(xansi.Strip(m.View()), "\n")
	footer := rows[len(rows)-2]
	if strings.Contains(footer, "1/5 done") {
		t.Fatalf("plan tally leaked onto the footer: %q", footer)
	}
	if !strings.Contains(footer, "2.6% · 7k / 272k") {
		t.Fatalf("footer missing token usage: %q", footer)
	}
	if strings.Contains(footer, "medium") {
		t.Fatalf("effort belongs on the composer box, not the footer: %q", footer)
	}
	view := strings.Join(rows, "\n")
	if !strings.Contains(view, "1/5 done") {
		t.Fatalf("plan tally missing from the last TODO row:\n%s", view)
	}
	if strings.Contains(view, "TODO ·") {
		t.Fatalf("TODO header leaked back into the frame:\n%s", view)
	}
	boxAt, queueAt := -1, -1
	for i, row := range rows {
		trim := strings.TrimSpace(row)
		if queueAt < 0 && strings.HasPrefix(trim, "#1 first") {
			queueAt = i
		}
		if boxAt < 0 && strings.HasPrefix(trim, "╭") {
			boxAt = i
		}
	}
	if queueAt < 0 || boxAt < 0 {
		t.Fatalf("missing queue or composer:\n%s", view)
	}
	if boxAt <= queueAt {
		t.Fatalf("composer at %d should sit below the queue at %d:\n%s", boxAt, queueAt, view)
	}
}

func TestPendingMessagesRenderAsSeparateNumberedLists(t *testing.T) {
	m := testModel()
	m.width = 80
	m.agents = []agentSummary{{ID: "planner", Name: "Planner"}}

	steering := xansi.Strip(m.renderPendingList([]message{
		{role: "Steering", body: "first"},
		{role: "Steering", body: "[from: planner]\n\nsecond"},
	}, "Sending after the next tool call"))
	if steering != "  1  first\n  2  Planner · second\n  Sending after the next tool call" {
		t.Fatalf("steering list = %q", steering)
	}

	queued := m.renderPendingList([]message{
		{role: "Queued", body: "third"},
		{role: "Queued", body: "fourth"},
	}, "Enter to send · ↑ to edit")
	plainQueued := xansi.Strip(queued)
	queueLines := strings.Split(plainQueued, "\n")
	if len(queueLines) != 3 || !strings.HasPrefix(strings.TrimSpace(queueLines[1]), "#1 third") ||
		!strings.HasSuffix(queueLines[1], "Enter to send · ↑ to edit") || lipgloss.Width(queueLines[1]) != m.contentWidth() ||
		strings.TrimSpace(queueLines[2]) != "#2 fourth" {
		t.Fatalf("queued list actions are not right-anchored: %q", plainQueued)
	}
	if strings.Contains(queued, "48;5;") {
		t.Fatalf("pending list should have no background color: %q", queued)
	}

	m.width = 12
	narrow := m.renderPendingList([]message{{role: "Queued", body: "a message that wraps"}}, "Enter to send · ↑ to edit")
	for _, line := range strings.Split(narrow, "\n") {
		if width := lipgloss.Width(line); width > m.contentWidth() {
			t.Fatalf("narrow queue row width = %d, want <= %d: %q", width, m.contentWidth(), line)
		}
	}
}

func TestQueueActionsStayRightAnchoredAcrossWidthsAndTruncation(t *testing.T) {
	action := "queued"
	for _, width := range []int{46, 56, 82} {
		m := testModel()
		m.width = width
		m.queuedInbox = []message{
			{role: "Queued", body: "the FIFO head has a body long enough to truncate before controls"},
			{role: "Queued", body: "tail"},
		}

		plain := xansi.Strip(m.renderPendingSection(4))
		lines := strings.Split(plain, "\n")
		if len(lines) != 3 {
			t.Fatalf("width %d pending rows = %q", width, plain)
		}
		head := lines[0]
		if !strings.HasPrefix(strings.TrimSpace(head), "#1 ") || !strings.HasSuffix(head, action) {
			t.Fatalf("width %d queue controls moved off the FIFO head: %q", width, head)
		}
		if got := lipgloss.Width(head); got != m.contentWidth() {
			t.Fatalf("width %d FIFO head row width = %d: %q", width, got, head)
		}
		if !strings.HasPrefix(strings.TrimSpace(lines[1]), "#2 ") {
			t.Fatalf("width %d second row = %q, want #2 prefix", width, lines[1])
		}
	}
}

func TestCollapsedQueueSummaryRightAnchorsBothActions(t *testing.T) {
	m := testModel()
	m.width = 64
	m.queuedInbox = []message{{role: "Queued", body: "first"}, {role: "Queued", body: "second"}}

	line := xansi.Strip(m.renderPendingSection(1))
	if !strings.HasPrefix(strings.TrimSpace(line), "#1 first") || !strings.HasSuffix(line, "queued") || lipgloss.Width(line) != m.contentWidth() {
		t.Fatalf("collapsed queue controls are not right-anchored: %q", line)
	}

	m.steerInbox = []message{{role: "Steering", body: "already steering"}}
	line = xansi.Strip(m.renderPendingSection(1))
	if !strings.HasPrefix(strings.TrimSpace(line), "#1 already steering") || !strings.HasSuffix(line, "queued") || lipgloss.Width(line) != m.contentWidth() {
		t.Fatalf("mixed pending controls are not right-anchored: %q", line)
	}
}

func TestPendingDockStaysVisibleWhileTranscriptIsUnpinned(t *testing.T) {
	m := testModel()
	m.showThinking = true
	m.loading = false
	m.width, m.height = 56, 16
	m.messages = []message{{role: "Reasoning", body: strings.Repeat("settled transcript row\n", 30)}}
	m.queuedInbox = []message{{role: "Queued", body: "pinned queued work"}}
	m.resize()
	m.conversation.GotoTop()
	m.noteUserScroll()

	if m.pinnedToBottom {
		t.Fatal("long transcript should be unpinned after scrolling to the top")
	}
	view := xansi.Strip(m.View())
	if !strings.Contains(view, "#1 pinned") || !strings.Contains(view, "queued") || !strings.Contains(view, "enter steer · ↑ recall") {
		t.Fatalf("pending dock disappeared while transcript was unpinned:\n%s", view)
	}
	if m.conversation.YOffset != 0 {
		t.Fatalf("rendering pending chrome changed the transcript offset to %d", m.conversation.YOffset)
	}
}

func TestPendingDockGrowthReflowsWithoutChangingFollowMode(t *testing.T) {
	m := testModel()
	m.showThinking = true
	m.loading = false
	m.width, m.height = 40, 16
	m.messages = []message{{role: "Reasoning", body: strings.Repeat("settled transcript row\n", 30)}}
	m.resize()
	m.conversation.SetYOffset(2)
	m.pinnedToBottom = false
	withoutPending := m.conversation.Height

	m.queuedInbox = []message{{role: "Queued", body: "new queued work"}}
	m.refreshFollowingBottom()
	if m.conversation.Height != withoutPending-2 {
		t.Fatalf("conversation height = %d, want gridline+row reserved from %d", m.conversation.Height, withoutPending)
	}
	if m.conversation.YOffset != 2 || m.pinnedToBottom {
		t.Fatalf("queue growth changed unpinned follow state: offset=%d pinned=%t", m.conversation.YOffset, m.pinnedToBottom)
	}

	m.queuedInbox = nil
	m.refreshFollowingBottom()
	if m.conversation.Height != withoutPending || m.conversation.YOffset != 2 || m.pinnedToBottom {
		t.Fatalf("queue drain changed unpinned layout: height=%d offset=%d pinned=%t", m.conversation.Height, m.conversation.YOffset, m.pinnedToBottom)
	}

	m.pinnedToBottom = true
	m.queuedInbox = []message{{role: "Queued", body: "follow this dock"}}
	m.refreshFollowingBottom()
	if !m.conversation.AtBottom() {
		t.Fatal("pinned transcript stopped following the bottom when pending chrome grew")
	}
}

func TestPendingDockKeepsTheFrameAtExactWindowHeight(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 32, 14
	m.messages = []message{{role: "Brood", body: strings.Repeat("transcript\n", 20)}}
	m.steerInbox = []message{{role: "Steering", body: "steer one"}, {role: "Steering", body: "steer two"}}
	m.queuedInbox = []message{{role: "Queued", body: "queue one"}, {role: "Queued", body: "queue two"}}
	m.resize()

	if got := lipgloss.Height(m.View()); got != m.height {
		t.Fatalf("frame with pending dock is %d rows, want window height %d", got, m.height)
	}
}

func TestPendingDockBoundsOverflowAndFoldsHiddenRows(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 36, 18
	for index := 0; index < 12; index++ {
		m.queuedInbox = append(m.queuedInbox, message{role: "Queued", body: fmt.Sprintf("queued item %d", index+1)})
	}
	m.resize()

	height := m.pendingHeight()
	if height > pendingMaxRows {
		t.Fatalf("pending dock height = %d, want at most %d", height, pendingMaxRows)
	}
	dock := xansi.Strip(m.renderPendingSection(height))
	if rows := strings.Count(dock, "\n") + 1; rows != height {
		t.Fatalf("rendered pending dock = %d rows, allocated %d:\n%s", rows, height, dock)
	}
	if !strings.Contains(dock, "… +7 more") {
		t.Fatalf("overflow should fold into an exact hidden-row count:\n%s", dock)
	}
	if strings.Contains(dock, "QUEUE") {
		t.Fatalf("dock should not carry a QUEUE header:\n%s", dock)
	}
	if strings.Contains(dock, "queued item 12") {
		t.Fatalf("overflow row escaped the bounded pending dock:\n%s", dock)
	}
	if got := lipgloss.Height(m.View()); got != m.height {
		t.Fatalf("overflowing pending dock grew frame to %d rows, want %d", got, m.height)
	}
}

func TestPendingDockRowsStayOutOfTheTranscript(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 40, 16
	m.messages = []message{{role: "Brood", body: "durable transcript text"}}
	m.queuedInbox = []message{{role: "Queued", body: "pending must not be selected"}}
	m.resize()

	if strings.Contains(m.transcript, "pending must not be selected") ||
		strings.Contains(strings.Join(plainViewportLines(m), "\n"), "pending must not be selected") {
		t.Fatal("pending chrome leaked into the transcript viewport")
	}
}

// Ctrl+P replaced click-to-expand when mouse capture was removed to give
// native text selection back to the terminal emulator.
func TestCtrlPExpandsAndCollapsesPeerMessageBodies(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 12
	m.agents = []agentSummary{{ID: "daemon", Name: "daemon"}}
	m.messages = []message{{role: "Peer", body: "[from: daemon]\n\nUse the recovery skill before retrying."}}
	m.resize()

	if view := xansi.Strip(m.transcript); !strings.Contains(view, "▸ Received a message from daemon") {
		t.Fatalf("collapsed peer row missing: %q", view)
	}

	next, _, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlP})
	if !consumed {
		t.Fatal("ctrl+p must be consumed by the peer toggle")
	}
	if view := xansi.Strip(next.transcript); !strings.Contains(view, "Use the recovery skill before retrying.") || !strings.Contains(view, "▾ Received") {
		t.Fatalf("expanded peer message missing: %q", view)
	}

	next, _, _ = next.handleKey(tea.KeyMsg{Type: tea.KeyCtrlP})
	if view := xansi.Strip(next.transcript); strings.Contains(view, "Use the recovery skill before retrying.") || !strings.Contains(view, "▸ Received") {
		t.Fatalf("peer message did not collapse: %q", view)
	}
}

func TestTodoAppearanceKeepsTheViewportPinnedToTheBottom(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 8
	m.messages = []message{{role: "Brood", body: "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight"}}
	m.resize()
	m.conversation.GotoBottom()

	m.applyProtocol(protocolMessage{Type: "event", Event: "todos.updated", AgentID: "agent-1",
		Todos: []todoItem{{Task: "wire supervisor"}}})

	if !m.conversation.AtBottom() {
		t.Fatalf("viewport offset = %d, want to stay at the bottom when the todo row appears", m.conversation.YOffset)
	}
}

func TestWrapPlainBreaksLongUnspacedTerminalLines(t *testing.T) {
	wrapped := wrapPlain("────────────────────────", 6)

	for _, line := range strings.Split(wrapped, "\n") {
		if lipgloss.Width(line) > 6 {
			t.Fatalf("wrapped line %q exceeds terminal width", line)
		}
	}
}

func TestAssistantMarkdownIsRenderedWithinViewportWidth(t *testing.T) {
	m := testModel()
	m.width, m.height = 40, 24
	m.resize()

	rendered := m.renderMarkdown("## Architecture\n\n- **supervised** worker\n- `stdin` transport\n\n```text\n────────────────────────────────────────────────────────────────\n```")
	if !strings.Contains(rendered, "Architecture") {
		t.Fatalf("rendered markdown lost its content: %q", rendered)
	}
	if strings.Contains(rendered, "## ") {
		t.Fatalf("headings should drop the literal hash prefix: %q", rendered)
	}
	for _, line := range strings.Split(rendered, "\n") {
		if width := lipgloss.Width(line); width > m.width {
			t.Fatalf("rendered line width %d exceeds viewport width %d: %q", width, m.width, line)
		}
	}
}

func TestMarkdownCodeUsesTerminalSyntaxStyling(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	rendered := m.renderMarkdown("```elixir\nvalue = Enum.map([1, 2], &(&1 + 1))\n```")
	if !strings.Contains(rendered, "\x1b[") {
		t.Fatalf("expected ANSI syntax styling, got %q", rendered)
	}
}

func TestMemoryUpdateRendersACuratedMemoryLine(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.width, m.height = 80, 24
	m.resize()

	// Decoded from the wire the way the server emits it, so the JSON field
	// names stay pinned on both sides of the transport.
	var envelope protocolMessage
	line := `{"type":"event","event":"memory.updated","agent_id":"agent-1","path":"/state/agents/agent-1/SOUL.md","added":2,"removed":1,"text":"Recorded the user's mix test preference."}`
	if err := json.Unmarshal([]byte(line), &envelope); err != nil {
		t.Fatalf("unmarshal memory event: %v", err)
	}
	m.applyProtocol(envelope)

	plain := strings.Join(plainViewportLines(m), "\n")
	if !strings.Contains(plain, "✎ memory updated · +2 −1 · Recorded the user's mix test preference.") {
		t.Fatalf("transcript should show the memory update: %q", plain)
	}

	// An event for another agent must not leak into this transcript.
	m.applyProtocol(protocolMessage{Type: "event", Event: "memory.updated", AgentID: "agent-2", Text: "other"})
	if strings.Contains(strings.Join(plainViewportLines(m), "\n"), "other") {
		t.Fatalf("memory updates from other agents must not render here")
	}
}

func TestStreamingRefreshCachesSettledRowsAndInvalidatesChangedRows(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.messages = []message{
		{role: "Brood", body: "settled **markdown**"},
		{role: "Brood"},
	}
	m.resize()
	if got := len(m.renderedMessages); got != 2 {
		t.Fatalf("cached rows = %d, want 2", got)
	}
	settled := m.renderedMessages[0]

	m.onAssistantDelta(protocolMessage{Text: "live"})
	if m.renderedMessages[0] != settled {
		t.Fatal("a streaming delta must reuse the settled row cache")
	}

	m.messages[0].body = "corrected settled row"
	m.refreshConversation()
	if m.renderedMessages[0].message.body != "corrected settled row" {
		t.Fatalf("changed settled row was not invalidated: %#v", m.renderedMessages[0])
	}
}

// The top bar totals responding agents fleet-wide, so background work stays
// visible from the terminal: a spinner plus the count while anything runs,
// and a quiet bar the moment the fleet settles.
func TestStatusBarShowsWorkingAgentTotals(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 24
	m.spinnerFrame = 2
	m.agents = []agentSummary{
		{ID: "agent-a", Status: "running"},
		{ID: "agent-b", Status: "running"},
		{ID: "agent-c", Status: "idle"},
	}
	m.resize()

	view := m.View()
	if want := spinnerFrames[2] + " 2 working"; !strings.Contains(view, want) {
		t.Fatalf("status bar missing working total %q:\n%s", want, view)
	}

	m.agents = []agentSummary{{ID: "agent-c", Status: "idle"}}
	if strings.Contains(m.View(), "working") {
		t.Fatal("an idle fleet must not advertise working agents")
	}
}

func TestQueuedActionsShowOnlyWhenComposerIsEmpty(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.queuedMessages = 1
	m.queuedInbox = []message{{role: "Queued", body: "waiting message"}}
	m.resize()

	empty := xansi.Strip(m.View())
	if !strings.Contains(empty, "waiting message") || !strings.Contains(empty, "queued") || !strings.Contains(empty, "enter steer · ↑ recall") {
		t.Fatalf("empty composer should show queued label and hint bar: %q", empty)
	}

	m.composer.SetValue("new draft")
	m.syncComposerHeight()
	m.layoutConversation()
	withDraft := xansi.Strip(m.View())
	if !strings.Contains(withDraft, "waiting message") {
		t.Fatalf("draft should not hide queued contents: %q", withDraft)
	}
	if strings.Contains(withDraft, "enter steer · ↑ recall") || strings.Contains(xansi.Strip(m.renderPendingSection(4)), "queued") {
		t.Fatalf("visible draft should hide queued actions: %q", withDraft)
	}
}

func TestSteeredAndQueuedMessagesShareOneNumberedList(t *testing.T) {
	m := testModel()
	m.width = 72
	m.steerInbox = []message{
		{role: "Steering", body: "first promoted"},
		{role: "Steering", body: "second promoted"},
	}
	m.queuedInbox = []message{
		{role: "Queued", body: "still queued first"},
		{role: "Queued", body: "still queued second"},
	}

	plain := xansi.Strip(m.renderPendingSection(6))
	lines := strings.Split(plain, "\n")
	if len(lines) != 5 || strings.TrimSpace(lines[len(lines)-1]) != "" {
		t.Fatalf("mixed pending list should be four rows plus a blank above the plan: %q", plain)
	}
	for index, body := range []string{"first promoted", "second promoted", "still queued first", "still queued second"} {
		want := fmt.Sprintf("#%d %s", index+1, body)
		if !strings.HasPrefix(strings.TrimSpace(lines[index]), want) {
			t.Fatalf("pending row %d = %q, want prefix %q", index, lines[index], want)
		}
	}
	if !strings.HasSuffix(lines[0], "▸ steered") || !strings.HasSuffix(lines[1], "▸ steered") {
		t.Fatalf("steered rows need the shared right-side state: %q", plain)
	}
	if !strings.HasSuffix(lines[2], "queued") {
		t.Fatalf("FIFO queued row should carry queued label: %q", plain)
	}
	if strings.HasSuffix(lines[3], "queued") || strings.HasSuffix(lines[3], "steered") {
		t.Fatalf("later queued row should stay unlabeled: %q", plain)
	}
	if strings.Contains(plain, "QUEUE") {
		t.Fatalf("unified list should not paint a QUEUE header: %q", plain)
	}

	m.composer.SetValue("visible draft")
	withDraft := xansi.Strip(m.renderPendingSection(6))
	draftLines := strings.Split(withDraft, "\n")
	if strings.HasSuffix(draftLines[2], "queued") {
		t.Fatalf("draft should hide queued actions in the unified list: %q", withDraft)
	}
	if strings.Count(withDraft, "▸ steered") != 2 {
		t.Fatalf("draft must not hide steered state labels: %q", withDraft)
	}
}

func TestSteeredOnlyRowShowsSteeringNextHint(t *testing.T) {
	m := testModel()
	m.width = 72
	m.steerInbox = []message{{role: "Steering", body: "promoted message"}}

	plain := xansi.Strip(m.renderPendingSection(4))
	if !strings.Contains(plain, "#1 promoted message") {
		t.Fatalf("steered row missing body: %q", plain)
	}
	if !strings.Contains(plain, "▸ steering next") {
		t.Fatalf("steered-only row should show highlighted steering next badge: %q", plain)
	}
}

// Typing must not re-split the whole transcript: the padding application is
// skipped entirely when neither the transcript generation nor the viewport
// height changed. The viewport content is the observable product of that
// work, so a direct transcript mutation without a generation bump must not
// surface - and must surface once the height or generation moves.
func TestApplyTranscriptPaddingSkipsWhenNothingChanged(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.conversation.Width, m.conversation.Height = 80, 10
	m.messages = []message{{role: "You", body: "hello there"}}
	m.refreshConversation()

	if !strings.Contains(strings.Join(plainViewportLines(m), "\n"), "hello there") {
		t.Fatalf("initial viewport = %q", plainViewportLines(m))
	}

	// Simulate the keystroke path: same transcript, same height. A sneaky
	// direct mutation proves the guard skipped the recompute.
	m.transcript = "mutated without generation bump"
	m.applyTranscriptPadding()
	if strings.Contains(strings.Join(plainViewportLines(m), "\n"), "mutated") {
		t.Fatal("padding recomputed on an unchanged keystroke pass")
	}

	// Composer growth changes the viewport height: the guard must reapply.
	m.conversation.Height = 8
	m.applyTranscriptPadding()
	if !strings.Contains(strings.Join(plainViewportLines(m), "\n"), "mutated") {
		t.Fatal("height change did not reapply padding")
	}

	// A rebuilt transcript bumps the generation: the guard must reapply.
	m.messages = append(m.messages, message{role: "You", body: "second message"})
	m.refreshConversation()
	if !strings.Contains(strings.Join(plainViewportLines(m), "\n"), "second message") {
		t.Fatal("transcript rebuild did not reapply padding")
	}
}

// plainViewportLines is the padded transcript exactly as the viewport shows
// it, ANSI-stripped for content assertions.
func plainViewportLines(m model) []string {
	return strings.Split(xansi.Strip(m.conversation.View()), "\n")
}

// The plan's "X/Y done" progress and the footer's copy confirmation share one
// completion accent: the saturated bold green. Progress with nothing done
// stays neutral, and once anything is done the counter wears the accent —
// including the all-done header.
func TestTodoProgressSharesTheCompletionGreen(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	m.displayedAgentID = "agent-1"
	m.todos = []todoItem{{Task: "shipped", Done: true}, {Task: "current"}}
	if !strings.Contains(xansi.Strip(m.renderTodos()), "✓ shipped") {
		t.Fatalf("plan should show the completed item, not a header: %q", m.renderTodos())
	}
	tally := m.renderTodos()
	if !strings.Contains(xansi.Strip(tally), "1/2 done") {
		t.Fatalf("plan tally belongs on the last TODO row: %q", tally)
	}
	if !strings.Contains(tally, "38;5;"+completionColorANSI) {
		t.Fatalf("plan tally should use the completion green: %q", tally)
	}

	m.todos = []todoItem{{Task: "shipped", Done: true}, {Task: "also shipped", Done: true}}
	if done := xansi.Strip(m.renderTodos()); !strings.Contains(done, "2/2 done") {
		t.Fatalf("all-done tally dropped from the last TODO row: %q", done)
	}

	m.todos = []todoItem{{Task: "current"}, {Task: "next"}}
	if fresh := m.renderTodos(); strings.Contains(fresh, "38;5;"+completionColorANSI) {
		t.Fatalf("an untouched plan should not celebrate yet: %q", fresh)
	}
	if got := xansi.Strip(m.renderTodos()); !strings.Contains(got, "0/2 done") {
		t.Fatalf("untouched plan should still tally on the last TODO row: %q", got)
	}
}

func TestTodoBlockBackfillsFinishedItemsToKeepFourRows(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	// One item left: the three most recent finished items fill the window, and
	// the oldest ("map") falls out of it.
	m.todos = []todoItem{
		{Task: "map", Done: true},
		{Task: "contract", Done: true},
		{Task: "loop", Done: true},
		{Task: "adapters", Done: true},
		{Task: "verify"},
	}
	block := todoItemText(m.renderTodos())
	want := "  ✓ contract\n  ✓ loop\n  ✓ adapters\n  ● verify"
	if block != want {
		t.Fatalf("todo block = %q, want %q", block, want)
	}

	// A finished item always sits above the current one, even when the
	// remaining work would fill the window. A single leftover task is
	// shown instead of folded into "… +1 more".
	m.todos = []todoItem{
		{Task: "old", Done: true},
		{Task: "one"},
		{Task: "two"},
		{Task: "three"},
		{Task: "four"},
	}
	if block := todoItemText(m.renderTodos()); block != "  ✓ old\n  ● one\n  ○ two\n  ○ three\n  ○ four" {
		t.Fatalf("plan should keep one completed item and not fold a single leftover: %q", block)
	}

	// Too little history to fill the window shrinks it rather than padding.
	m.todos = []todoItem{{Task: "only done", Done: true}, {Task: "last"}}
	block = todoItemText(m.renderTodos())
	if want := "  ✓ only done\n  ● last"; block != want {
		t.Fatalf("short plan = %q, want %q", block, want)
	}

	// A finished plan collapses to a single quiet summary line.
	m.todos = []todoItem{{Task: "one", Done: true}, {Task: "two", Done: true}}
	if block := xansi.Strip(m.renderTodos()); block != "  ✓ 2/2 done" {
		t.Fatalf("a finished plan should collapse to 1 summary line: %q", block)
	}
}

// Switching between the conversation and the agent list must not move or
// recolor the chrome: same Brood Agent top bar, same white Agents ← footer.
func TestAgentListAndConversationShareNavbarChrome(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.workingDir = "/workspace/project"
	m.gitBranch = "main"
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.agents = []agentSummary{{ID: "agent-1", Name: "tui-chrome", Status: "idle"}}
	m.resize()

	conv := strings.Split(xansi.Strip(m.View()), "\n")
	m.showAgentList = true
	list := strings.Split(xansi.Strip(m.View()), "\n")
	if len(conv) != len(list) || len(conv) != m.height {
		t.Fatalf("frame heights conv=%d list=%d want %d", len(conv), len(list), m.height)
	}
	if conv[0] != list[0] {
		t.Fatalf("top bar moved:\n conv %q\n list %q", conv[0], list[0])
	}
	if !strings.Contains(strings.TrimSpace(conv[0]), "Brood Agent") {
		t.Fatalf("top bar missing Brood Agent branding: %q", conv[0])
	}
	if !strings.Contains(conv[0], "/workspace/project") || !strings.Contains(conv[0], "main") {
		t.Fatalf("top bar missing cwd/branch: %q", conv[0])
	}
	convFooter := strings.TrimSpace(conv[len(conv)-2])
	listFooter := strings.TrimSpace(list[len(list)-2])
	if !strings.HasPrefix(convFooter, "Agents") {
		t.Fatalf("conversation footer = %q, want Agents", convFooter)
	}
	if !strings.HasPrefix(listFooter, "Agents ←") {
		t.Fatalf("agent list footer = %q, want Agents ←", listFooter)
	}
	if strings.Contains(listFooter, "Brood Agent") {
		t.Fatalf("agent list footer still uses the red Brood Agent label: %q", listFooter)
	}
}

func TestRenderHintBarStatesAndPriorities(t *testing.T) {
	m := testModel()
	m.width = 80
	m.loading = false

	// Plain idle stays blank.
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "" {
		t.Fatalf("plain idle hint bar = %q, want blank", got)
	}

	// Idle with dock activity stays blank (no duplicate hint clutter).
	m.schedules = []scheduleItem{{ID: "s1", Name: "nightly", Kind: "watch"}}
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "" {
		t.Fatalf("idle with dock activity hint bar = %q, want blank", got)
	}

	// Generating states.
	m.loading = true
	m.generationStarted = time.Now()
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "esc stop · enter queue" {
		t.Fatalf("generating default hint bar = %q", got)
	}
	m.steerInbox = []message{{role: "Steering", body: "steer"}}
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "esc stop · ↑ recall steered" {
		t.Fatalf("generating steered hint bar = %q", got)
	}
	m.queuedInbox = []message{{role: "Queued", body: "queued"}}
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "esc stop · enter steer · ↑ recall" {
		t.Fatalf("generating queued hint bar = %q", got)
	}

	// Dock pill and drawer states override generating/pending hints.
	m.dockMode = dockPillFocused
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "←/→ select · enter open · ↑ back" {
		t.Fatalf("multi-pill focused hint bar = %q", got)
	}
	m.dockMode = dockDrawerOpen
	if got := strings.TrimSpace(xansi.Strip(m.renderHintBar())); got != "↑/↓ select · x cancel · enter open agent · esc close" {
		t.Fatalf("drawer open hint bar = %q", got)
	}
}

func TestPeerMessageLabelsRefreshWhenAgentNamesArriveAndResolveCrossProject(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 30
	m.resize()

	// Seed a background cached conversation whose memoized peer row has a raw id.
	m.displayedAgentID = "bg-conv"
	m.activeAgentID = "bg-conv"
	m.messages = []message{
		{role: "Peer", body: "[from: sub-123]\n\nFinished pass 1"},
	}
	m.refreshConversation()
	m.saveConversationView()
	if !strings.Contains(xansi.Strip(m.transcript), "Received a message from sub-123") {
		t.Fatalf("precondition: expected raw id before roster arrived, got:\n%s", xansi.Strip(m.transcript))
	}

	// Switch to the active conversation with both a same-project subagent and a
	// cross-project sender (e.g. telegram-7), rendered before roster names arrive.
	m.displayedAgentID = "lead"
	m.activeAgentID = "lead"
	m.renderedMessages = nil
	m.messages = []message{
		{role: "Sent", body: "[to: sub-123]\n\nPlease adjust CDR"},
		{role: "Peer", body: "[from: sub-123]\n\nAdjusted CDR"},
		{role: "Peer", body: "[from: cross-tg]\n\nOwner approved"},
	}
	m.refreshConversation()
	if !strings.Contains(xansi.Strip(m.transcript), "Received a message from sub-123") {
		t.Fatalf("precondition: expected raw id in active transcript, got:\n%s", xansi.Strip(m.transcript))
	}

	// agents.updated arrives with the in-scope subagent and daemon-wide agent_names
	// (cross-tg is out of project scope, so it is only in agent_names).
	m.onAgentsUpdated(protocolMessage{
		Event: "agents.updated",
		Agents: []agentSummary{
			{ID: "lead", Name: "spellcraft-orchestrator", Status: "idle"},
			{ID: "sub-123", Name: "sorcerer-cdr-balance-implementer", Status: "idle", Subagent: true, ParentID: "lead"},
		},
		AgentNames: map[string]string{
			"lead":     "spellcraft-orchestrator",
			"sub-123":  "sorcerer-cdr-balance-implementer",
			"cross-tg": "telegram-7",
		},
	})

	view := xansi.Strip(m.transcript)
	for _, want := range []string{
		"Sent a message to sorcerer-cdr-balance-implementer",
		"Received a message from sorcerer-cdr-balance-implementer",
		"Received a message from telegram-7",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("active transcript did not re-resolve %q:\n%s", want, view)
		}
	}

	// Restoring the background cached conversation must also rebuild with fresh names.
	if !m.restoreConversationView("bg-conv") {
		t.Fatal("expected cached background conversation to restore")
	}
	m.refreshConversation()
	if bg := xansi.Strip(m.transcript); !strings.Contains(bg, "Received a message from sorcerer-cdr-balance-implementer") {
		t.Fatalf("cached conversation kept stale raw id:\n%s", bg)
	}

	// Single-agent rename via agent.updated also refreshes memoized transcript rows.
	m.onAgentUpdated(protocolMessage{
		Event: "agent.updated",
		Agent: &agentSummary{ID: "sub-123", Name: "sorcerer-cdr-v2", Status: "idle"},
	})
	if renamed := xansi.Strip(m.transcript); !strings.Contains(renamed, "Received a message from sorcerer-cdr-v2") {
		t.Fatalf("agent.updated rename did not refresh transcript:\n%s", renamed)
	}

	// Mesh remote sender address (<node>/<id>) resolves to <node>/<name> on mesh.changed.
	m.messages = []message{{role: "Peer", body: "[from: macbook/remote-9]\n\nBuild green"}}
	m.renderedMessages = nil
	m.refreshConversation()
	next, _ := m.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{
		Type:  "event",
		Event: "mesh.changed",
		Mesh: &meshStatus{
			Enabled: true,
			RemoteAgents: []meshRemoteAgent{
				{ID: "remote-9", Name: "release-builder", Node: "macbook", Address: "macbook/remote-9"},
			},
		},
	}})
	if remote := xansi.Strip(next.transcript); !strings.Contains(remote, "Received a message from macbook/release-builder") {
		t.Fatalf("mesh.changed did not resolve remote sender name:\n%s", remote)
	}

	// Deleting a peer from the roster must not regress its transcript label to raw ID,
	// and updating peer names must keep non-peer rendered memos intact.
	next.displayedAgentID = "lead"
	next.activeAgentID = "lead"
	next.messages = []message{
		{role: "Assistant", body: "Settled markdown body"},
		{role: "Peer", body: "[from: sub-123]\n\nDone"},
	}
	next.renderedMessages = nil
	next.refreshConversation()
	// Sentinel value proves the Assistant memo entry is preserved, not wiped.
	next.renderedMessages[0].rendered = "CACHED_ASSISTANT_SENTINEL"

	next.onAgentsUpdated(protocolMessage{
		Event: "agents.updated",
		Agents: []agentSummary{
			{ID: "lead", Name: "spellcraft-orchestrator", Status: "idle"},
		},
		AgentNames: map[string]string{
			"lead": "spellcraft-orchestrator",
		},
	})
	if kept := xansi.Strip(next.transcript); !strings.Contains(kept, "Received a message from sorcerer-cdr-v2") {
		t.Fatalf("deleted peer regressed to raw id:\n%s", kept)
	}

	// Renaming another peer triggers selective invalidation: Peer row updates,
	// while the settled Assistant memo sentinel remains untouched.
	next.onAgentUpdated(protocolMessage{
		Event: "agent.updated",
		Agent: &agentSummary{ID: "sub-123", Name: "sorcerer-cdr-v3", Status: "idle"},
	})
	if next.renderedMessages[0].rendered != "CACHED_ASSISTANT_SENTINEL" {
		t.Fatalf("non-peer memo entry was unnecessarily wiped on name update: %q", next.renderedMessages[0].rendered)
	}
	if renamed := xansi.Strip(next.transcript); !strings.Contains(renamed, "Received a message from sorcerer-cdr-v3") {
		t.Fatalf("peer row did not re-render after rename:\n%s", renamed)
	}
}
