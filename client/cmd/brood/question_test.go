package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

func askFixture() *questionPayload {
	return &questionPayload{Questions: []askQuestion{
		{
			Question: "Which database should the service use?",
			Header:   "Database",
			Options: []questionOption{
				{Label: "Postgres (Recommended)", Description: "battle-tested relational store"},
				{Label: "SQLite", Description: "zero-ops single file"},
			},
		},
		{
			Question:    "Which regions must it serve?",
			MultiSelect: true,
			Options: []questionOption{
				{Label: "us-east"},
				{Label: "eu-west", Description: "GDPR residency"},
				{Label: "ap-south"},
			},
		},
	}}
}

func questionModel() model {
	m := testModel()
	m.loading = false
	m.activeAgentID = "a1"
	m.agents = []agentSummary{{ID: "a1"}, {ID: "a2"}}
	return m
}

// framedQuestionModel is a questionModel laid out as a real 80x24 alt-screen
// frame with transcript content, so panel tests can assert on the full view.
func framedQuestionModel() model {
	m := questionModel()
	m.width, m.height = 80, 24
	m.messages = []message{{role: "You", body: "the conversation stays visible"}}
	m.resize()
	m.conversation.GotoBottom()
	return m
}

// normalizedView flattens the rendered frame into single-spaced text so
// assertions can check full wrapped strings regardless of where lines break.
func normalizedView(m model) string {
	return strings.Join(strings.Fields(xansi.Strip(m.View())), " ")
}

func TestSnapshotWithPendingQuestionOpensPanel(t *testing.T) {
	m := framedQuestionModel()
	snapshot := `{"conversation":{"agent_id":"a1","messages":[],"status":"idle","pending_question":{"questions":[{"question":"Which database should the service use?","header":"Database","multi_select":false,"options":[{"label":"Postgres","description":"relational"},{"label":"SQLite"}]}]}}}`
	m.applyProtocol(protocolMessage{Type: "response", Result: json.RawMessage(snapshot)})
	if m.pendingQuestion == nil || !m.questionPanelActive() {
		t.Fatalf("snapshot with pending_question should open the panel: pending=%v open=%v", m.pendingQuestion, m.questionPanelOpen)
	}
	view := normalizedView(m)
	if !strings.Contains(view, "Which database should the service use?") ||
		!strings.Contains(view, "Postgres") || !strings.Contains(view, "relational") ||
		!strings.Contains(view, "Other") || !strings.Contains(view, "1/1") {
		t.Fatalf("panel view missing question content: %q", view)
	}
}

// The panel is part of the main frame, not a separate screen: the transcript
// stays visible above it, and it replaces the composer, plan, and attachment
// chips instead of covering the window.
func TestPendingQuestionRendersPanelWithinChatFrame(t *testing.T) {
	m := framedQuestionModel()
	m.todos = []todoItem{{Task: "ship the release"}}
	m.setPendingQuestion(askFixture())

	rows := strings.Split(xansi.Strip(m.View()), "\n")
	if len(rows) != m.height {
		t.Fatalf("panel frame = %d rows, want the window height %d", len(rows), m.height)
	}
	view := normalizedView(m)
	if !strings.Contains(view, "the conversation stays visible") {
		t.Fatalf("transcript must stay visible above the panel: %q", view)
	}
	if !strings.Contains(view, "Which database should the service use?") {
		t.Fatalf("panel must show the question: %q", view)
	}
	if strings.Contains(view, "● ship the release") {
		t.Fatalf("the plan must be suppressed while the panel is active: %q", view)
	}

	// Esc restores the normal bottom chrome.
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEsc})
	restored := normalizedView(m)
	if !strings.Contains(restored, "● ship the release") {
		t.Fatalf("esc must restore the plan and composer chrome: %q", restored)
	}
	if rows := strings.Split(xansi.Strip(m.View()), "\n"); len(rows) != m.height {
		t.Fatalf("restored frame = %d rows, want %d", len(rows), m.height)
	}
}

// Long option descriptions wrap across lines at the panel width; nothing is
// truncated to a single row anymore.
func TestLongOptionDescriptionWrapsWithoutTruncation(t *testing.T) {
	tail := "and escalates unresolved pages to the on-call raccoon at midnight"
	payload := &questionPayload{Questions: []askQuestion{{
		Question: "How should alerts route when the primary channel is unreachable for more than five minutes?",
		Options: []questionOption{
			{Label: "PagerDuty escalation policy", Description: "notifies the whole rotation, retries every channel in order, " + tail},
			{Label: "Email digest", Description: "batches alerts hourly"},
		},
	}}}
	m := framedQuestionModel()
	m.width = 44
	m.resize()
	m.setPendingQuestion(payload)
	view := normalizedView(m)
	if !strings.Contains(view, tail) {
		t.Fatalf("wrapped description must be fully present: %q", view)
	}
	if !strings.Contains(view, "unreachable for more than five minutes?") {
		t.Fatalf("wrapped question text must be fully present: %q", view)
	}
	if rows := strings.Split(xansi.Strip(m.View()), "\n"); len(rows) != m.height {
		t.Fatalf("wrapped panel frame = %d rows, want %d", len(rows), m.height)
	}
}

// A panel taller than its share of the window scrolls internally, keeping the
// selected row fully visible instead of silently cutting text.
func TestOversizedPanelKeepsSelectedRowVisible(t *testing.T) {
	long := strings.Repeat("every word of this description matters and must remain reachable ", 3)
	payload := &questionPayload{Questions: []askQuestion{{
		Question: "Pick a deployment strategy for the new region rollout?",
		Options: []questionOption{
			{Label: "Blue-green", Description: long},
			{Label: "Canary", Description: long},
			{Label: "Rolling", Description: long},
			{Label: "Big-bang", Description: long + "distinctive final option marker"},
		},
	}}}
	m := framedQuestionModel()
	m.height = 13
	m.resize()
	m.setPendingQuestion(payload)

	// Cursor on the first option: its label is visible.
	if view := normalizedView(m); !strings.Contains(view, "Blue-green") {
		t.Fatalf("selected first option must be visible: %q", view)
	}
	// Walk to the last option: the panel scrolls to keep it visible.
	for i := 0; i < 3; i++ {
		m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	}
	view := normalizedView(m)
	if !strings.Contains(view, "Big-bang") || !strings.Contains(view, "distinctive final option marker") {
		t.Fatalf("scrolled panel must keep the whole selected option visible: %q", view)
	}
	if rows := strings.Split(xansi.Strip(m.View()), "\n"); len(rows) != m.height {
		t.Fatalf("oversized panel frame = %d rows, want %d", len(rows), m.height)
	}
}

// Picker keys are consumed while the panel is open; they must not leak into
// the composer underneath.
func TestPanelKeysDoNotLeakIntoComposer(t *testing.T) {
	m := framedQuestionModel()
	m.setPendingQuestion(askFixture())
	for _, r := range "jk" {
		next, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}})
		m = next.(model)
	}
	if got := m.composer.Value(); got != "" {
		t.Fatalf("panel keys leaked into the composer: %q", got)
	}
	if !m.questionPanelActive() {
		t.Fatal("navigation keys must keep the panel open")
	}
}

func TestSnapshotWithoutPendingQuestionClearsPanel(t *testing.T) {
	m := questionModel()
	m.setPendingQuestion(askFixture())
	if !m.questionPanelActive() {
		t.Fatal("fixture should open the panel")
	}
	m.applyProtocol(protocolMessage{Type: "response", Result: json.RawMessage(`{"conversation":{"agent_id":"a1","messages":[],"status":"idle"}}`)})
	if m.pendingQuestion != nil || m.questionPanelOpen {
		t.Fatal("a snapshot without pending_question must clear question state")
	}
}

func TestQuestionPendingEventOpensPanelAndClearedCloses(t *testing.T) {
	m := questionModel()
	m.applyProtocol(protocolMessage{Event: "question.pending", Question: askFixture()})
	if !m.questionPanelActive() {
		t.Fatal("question.pending should open the panel for the active agent")
	}
	m.applyProtocol(protocolMessage{Event: "question.cleared"})
	if m.questionPanelOpen || m.pendingQuestion != nil {
		t.Fatal("question.cleared should close the panel and clear pending state")
	}
}

func TestEscKeepsQuestionPendingAndAnswerReopens(t *testing.T) {
	m := questionModel()
	m.setPendingQuestion(askFixture())
	next, _ := m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEsc})
	if next.questionPanelOpen || next.pendingQuestion == nil {
		t.Fatal("esc should close the panel but keep the question pending")
	}
	if !strings.Contains(next.status, "/answer") {
		t.Fatalf("status should mention /answer, got %q", next.status)
	}
	reopened, _, ok := next.runSlashCommand("/answer")
	if !ok || !reopened.questionPanelOpen {
		t.Fatal("/answer should reopen the panel while a question is pending")
	}
	cleared := reopened
	cleared.clearPendingQuestion()
	after, _, ok := cleared.runSlashCommand("/answer")
	if !ok || after.questionPanelOpen || after.status != "No pending question" {
		t.Fatalf("/answer without a pending question should explain itself, got %q", after.status)
	}
}

func TestAnsweringAllQuestionsSubmitsCombinedComposerMessage(t *testing.T) {
	m := questionModel()
	m.setPendingQuestion(askFixture())

	// Question 1 (single select): pick the second option.
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEnter})
	if m.questionIndex != 1 || m.questionPanelOpen != true {
		t.Fatalf("first confirm should advance to question 2, index=%d", m.questionIndex)
	}
	if !strings.Contains(xansi.Strip(m.questionPanelView()), "2/2") {
		t.Fatal("panel should show progress 2/2 on the second question")
	}

	// Question 2 (multi select): toggle us-east and eu-west, then confirm.
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeySpace})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeySpace})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEnter})

	if m.questionPanelOpen || m.pendingQuestion != nil {
		t.Fatal("confirming the last question should close the panel and clear pending state")
	}
	want := "Database: SQLite; Which regions must it serve?: us-east, eu-west"
	if len(m.messages) == 0 {
		t.Fatal("the combined answer should render as an optimistic user row")
	}
	last := m.messages[len(m.messages)-1]
	if last.role != "You" || last.body != want {
		t.Fatalf("combined answer = %q %q, want You %q", last.role, last.body, want)
	}
	if !m.loading {
		t.Fatal("submitting the answer should enter the normal send/loading path")
	}
}

func TestMultiSelectEnterWithNothingToggledPicksHighlighted(t *testing.T) {
	single := &questionPayload{Questions: []askQuestion{{
		Question:    "Deploy targets?",
		MultiSelect: true,
		Options:     []questionOption{{Label: "staging"}, {Label: "production"}},
	}}}
	m := questionModel()
	m.setPendingQuestion(single)
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEnter})
	want := "Deploy targets?: production"
	last := m.messages[len(m.messages)-1]
	if last.body != want {
		t.Fatalf("answer = %q, want %q", last.body, want)
	}
}

func TestOtherRowDropsToComposerAndKeepsQuestionPending(t *testing.T) {
	m := questionModel()
	m.setPendingQuestion(askFixture())
	// Cursor past the options lands on "Other".
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEnter})
	if m.questionPanelOpen || m.pendingQuestion == nil {
		t.Fatal("Other should close the panel but keep the question pending")
	}
	if !strings.Contains(m.status, "composer") && !strings.Contains(m.status, "answer") {
		t.Fatalf("status should point at the composer, got %q", m.status)
	}
	// Sending any composer message clears the pending question optimistically.
	m, _ = m.sendMessage("we should use CockroachDB instead")
	if m.pendingQuestion != nil {
		t.Fatal("a plain composer message should clear the pending question")
	}
}

func TestSnapshotRedeliveryKeepsAnswerProgress(t *testing.T) {
	m := questionModel()
	m.setPendingQuestion(askFixture())
	m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyEnter}) // answer question 1
	if m.questionIndex != 1 {
		t.Fatal("setup: should be on question 2")
	}
	m.setPendingQuestion(askFixture())
	if m.questionIndex != 1 || !m.questionPanelOpen {
		t.Fatal("re-delivering the same pending question must not reset progress")
	}
}

func TestBackgroundAgentBecomesUnreadOnlyWhenTurnFinalizes(t *testing.T) {
	m := questionModel()
	m.applyProtocol(protocolMessage{Event: "message.created", AgentID: "a2", Message: &apiMessage{Role: "assistant", Text: "intermediate"}})
	if m.agents[1].Unread != 0 {
		t.Fatalf("durable intermediate messages must not mark unread, got %d", m.agents[1].Unread)
	}
	m.applyProtocol(protocolMessage{Event: "assistant.completed", AgentID: "a2", Message: &apiMessage{Role: "assistant", Text: "done"}})
	m.applyProtocol(protocolMessage{Event: "assistant.completed", AgentID: "a2", Message: &apiMessage{Role: "assistant", Text: "another finalized turn"}})
	if m.agents[1].Unread != 1 {
		t.Fatalf("an agent with unseen finalized turns is one unread agent, got %d", m.agents[1].Unread)
	}
}

func TestSubagentQuestionDoesNotBumpUnread(t *testing.T) {
	m := questionModel()
	m.agents[1].Subagent = true
	m.applyProtocol(protocolMessage{Event: "message.created", AgentID: "a2", Message: &apiMessage{Role: "assistant", Text: "❓ pick one"}})
	if m.agents[1].Unread != 0 {
		t.Fatalf("subagent questions must not create user-visible unread, got %d", m.agents[1].Unread)
	}
}

func TestQuestionPanelBlockedByOtherModalShowsHintOnly(t *testing.T) {
	m := questionModel()
	m.showModelList = true
	m.setPendingQuestion(askFixture())
	if m.questionPanelOpen {
		t.Fatal("the question panel must not steal focus from an open modal")
	}
	if m.status != questionPendingHint {
		t.Fatalf("status = %q, want the pending-question hint", m.status)
	}
}

func TestQuestionAnswerLineHeaderFallback(t *testing.T) {
	q := askQuestion{Question: "Pick a color?"}
	if got := questionAnswerLine(q, []string{"red"}); got != "Pick a color?: red" {
		t.Fatalf("fallback line = %q", got)
	}
	q.Header = "Color"
	if got := questionAnswerLine(q, []string{"red", "blue"}); got != "Color: red, blue" {
		t.Fatalf("header line = %q", got)
	}
}

// --- panel layout regressions -------------------------------------------
//
// The panel used to pack an option's label and description onto one line and
// wrap the description back to the column where the NEXT option's label
// starts, so continuation text and a new option were indistinguishable and no
// blank line separated them. These tests pin the structure that fixed it —
// row separation, column discipline, exact row accounting, and scrolling that
// keeps the selected option whole — without asserting any copy.

// panelLayout is a rendered panel decomposed for structural assertions.
type panelLayout struct {
	body      []string // stripped body lines, hint row excluded
	hint      string
	rowStarts []int // index of each row's label line, "Other" last
	labelCols []int // column where each row's label text begins
}

func indentOf(line string) int {
	return len(line) - len(strings.TrimLeft(line, " "))
}

// readPanel renders the panel and locates every row's label line by its
// label text, so the assertions never depend on marker or copy strings.
func readPanel(t *testing.T, m model) panelLayout {
	t.Helper()
	question, ok := m.currentQuestion()
	if !ok {
		t.Fatal("no current question")
	}
	rendered := strings.Split(xansi.Strip(m.questionPanelView()), "\n")
	if len(rendered) < 2 {
		t.Fatalf("panel too small to have a body and a hint row: %q", rendered)
	}
	layout := panelLayout{body: rendered[:len(rendered)-1], hint: rendered[len(rendered)-1]}
	labels := make([]string, 0, len(question.Options)+1)
	for _, option := range question.Options {
		labels = append(labels, option.Label)
	}
	labels = append(labels, "Other")
	search := 0
	for _, label := range labels {
		for i := search; i < len(layout.body); i++ {
			if at := strings.Index(layout.body[i], label); at >= 0 {
				// Byte offset != display column: the selection marker is a
				// multi-byte rune.
				layout.rowStarts = append(layout.rowStarts, i)
				layout.labelCols = append(layout.labelCols, lipgloss.Width(layout.body[i][:at]))
				search = i + 1
				break
			}
		}
	}
	return layout
}

func denseAsk(multi bool) *questionPayload {
	return &questionPayload{Questions: []askQuestion{{
		Header:      "Auth",
		Question:    "Which authentication strategy should the checkout flow use for the first release?",
		MultiSelect: multi,
		Options: []questionOption{
			{Label: "Guest checkout (Recommended)", Description: "no account required, fastest path to purchase, but no order history at all"},
			{Label: "Email magic link", Description: "passwordless, one round trip through the inbox before payment can complete"},
			{Label: "Full account", Description: "password plus verification, highest friction, best long term retention"},
			{Label: "Social sign-in", Description: "delegates identity to Google and Apple, adds one extra consent screen"},
		},
	}}}
}

// Every row — the four options and the trailing "Other" — is preceded by a
// blank line, so an option boundary is visible even before color is applied.
func TestEveryPanelRowIsSeparatedByABlankLine(t *testing.T) {
	for _, multi := range []bool{false, true} {
		m := framedQuestionModel()
		m.width, m.height = 64, 40
		m.resize()
		m.setPendingQuestion(denseAsk(multi))
		layout := readPanel(t, m)
		if len(layout.rowStarts) != 5 {
			t.Fatalf("multi=%v: found %d rows, want 4 options + Other\n%s", multi, len(layout.rowStarts), strings.Join(layout.body, "\n"))
		}
		for row, start := range layout.rowStarts {
			if start == 0 {
				t.Fatalf("multi=%v: row %d starts at the top of the panel with nothing above it", multi, row)
			}
			if above := layout.body[start-1]; strings.TrimSpace(above) != "" {
				t.Fatalf("multi=%v: row %d is not preceded by a blank line, got %q\n%s", multi, row, above, strings.Join(layout.body, "\n"))
			}
		}
	}
}

// The defect: a wrapped description started in the same column as the next
// option's label. No line inside the options region may share a label column
// unless it is itself a row label.
func TestDescriptionLinesNeverStartInALabelColumn(t *testing.T) {
	for _, multi := range []bool{false, true} {
		m := framedQuestionModel()
		m.width, m.height = 52, 48 // narrow enough that every description wraps
		m.resize()
		m.setPendingQuestion(denseAsk(multi))
		layout := readPanel(t, m)
		if len(layout.rowStarts) != 5 {
			t.Fatalf("multi=%v: setup found %d rows", multi, len(layout.rowStarts))
		}
		isRowStart := map[int]bool{}
		labelColumns := map[int]bool{}
		for i, start := range layout.rowStarts {
			isRowStart[start] = true
			labelColumns[layout.labelCols[i]] = true
		}
		wrapped := 0
		for i := layout.rowStarts[0]; i < len(layout.body); i++ {
			line := layout.body[i]
			if isRowStart[i] || strings.TrimSpace(line) == "" {
				continue
			}
			wrapped++
			if labelColumns[indentOf(line)] {
				t.Fatalf("multi=%v: continuation line %q starts in a label column %v — indistinguishable from a new option\n%s",
					multi, line, labelColumns, strings.Join(layout.body, "\n"))
			}
			if indentOf(line) <= layout.labelCols[0] {
				t.Fatalf("multi=%v: continuation line %q is not indented past the label column %d", multi, line, layout.labelCols[0])
			}
		}
		if wrapped == 0 {
			t.Fatalf("multi=%v: setup produced no wrapped description lines", multi)
		}
	}
}

// A row's description belongs to that row: it sits between its own label and
// the next row's separator, never on the label line.
func TestDescriptionSitsUnderItsOwnLabel(t *testing.T) {
	m := framedQuestionModel()
	m.width, m.height = 64, 48
	m.resize()
	payload := denseAsk(false)
	m.setPendingQuestion(payload)
	layout := readPanel(t, m)
	for i, option := range payload.Questions[0].Options {
		start := layout.rowStarts[i]
		if strings.Contains(layout.body[start], option.Description[:12]) {
			t.Fatalf("row %d packs its description onto the label line: %q", i, layout.body[start])
		}
		group := strings.Join(layout.body[start+1:layout.rowStarts[i+1]-1], " ")
		if !strings.Contains(strings.Join(strings.Fields(group), " "), strings.Join(strings.Fields(option.Description), " ")) {
			t.Fatalf("row %d description is not wholly under its own label, got %q", i, group)
		}
	}
}

// fixedChromeRows reserves exactly questionPanelRows() lines, so the rendered
// panel must occupy exactly that many rows — both when it fits and when it
// scrolls — or the transcript above it is miscropped.
func TestPanelRowsMatchesRenderedHeight(t *testing.T) {
	for _, height := range []int{40, 24, 16, 12, 9} {
		m := framedQuestionModel()
		m.width, m.height = 60, height
		m.resize()
		m.setPendingQuestion(denseAsk(false))
		rendered := len(strings.Split(xansi.Strip(m.questionPanelView()), "\n"))
		if got := m.questionPanelRows(); got != rendered {
			t.Fatalf("height %d: questionPanelRows()=%d but the panel renders %d rows", height, got, rendered)
		}
		if frame := strings.Split(xansi.Strip(m.View()), "\n"); len(frame) != height {
			t.Fatalf("height %d: frame = %d rows", height, len(frame))
		}
	}
}

// When the panel scrolls, the selected option stays whole — label and every
// description line — and the window never opens on a blank separator.
func TestScrollWindowKeepsSelectedRowWholeWithoutLeadingBlank(t *testing.T) {
	m := framedQuestionModel()
	m.width, m.height = 56, 16
	m.resize()
	m.setPendingQuestion(denseAsk(false))
	full, _, _ := m.questionPanelLines(m.listWidth())
	if len(full) <= m.questionPanelRows()-1 {
		t.Fatalf("setup: panel is not oversized (%d lines fit in %d)", len(full), m.questionPanelRows()-1)
	}
	for cursor := 0; cursor < 5; cursor++ {
		lines, selStart, selEnd := m.questionPanelLines(m.listWidth())
		window := strings.Split(xansi.Strip(m.questionPanelView()), "\n")
		body := window[:len(window)-1]
		if strings.TrimSpace(body[0]) == "" {
			t.Fatalf("cursor %d: scrolled window opens on a blank separator:\n%s", cursor, strings.Join(body, "\n"))
		}
		for i := selStart; i <= selEnd; i++ {
			want := strings.TrimSpace(xansi.Strip(lines[i]))
			found := false
			for _, got := range body {
				if strings.TrimSpace(got) == want {
					found = true
					break
				}
			}
			if !found {
				t.Fatalf("cursor %d: selected row line %q was scrolled out of view:\n%s", cursor, want, strings.Join(body, "\n"))
			}
		}
		m, _ = m.handleQuestionKey(tea.KeyMsg{Type: tea.KeyDown})
	}
}
