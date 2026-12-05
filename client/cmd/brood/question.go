package main

import (
	"fmt"
	"reflect"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
)

// questionPayload mirrors the server's Brood.ask contract: 1-4 questions,
// each with 2-4 options, an optional short header, and a multi_select flag.
// It arrives on conversation snapshots as `pending_question` and on the
// live "question.pending" event as `question`.
type questionOption struct {
	Label       string `json:"label"`
	Description string `json:"description"`
}

type askQuestion struct {
	Question    string           `json:"question"`
	Header      string           `json:"header"`
	Options     []questionOption `json:"options"`
	MultiSelect bool             `json:"multi_select"`
}

type questionPayload struct {
	Questions []askQuestion `json:"questions"`
}

const questionPendingHint = "Question pending — /answer opens the picker, or just type a reply"
const questionComposerHint = "Type your answer — sending any message answers the question (/answer reopens the picker)"

// setPendingQuestion records the active conversation's pending ask and opens
// the answer panel unless another modal owns the screen (then only the
// status hint appears; /answer opens the picker later).
func (m *model) setPendingQuestion(payload *questionPayload) {
	if payload == nil || len(payload.Questions) == 0 {
		m.clearPendingQuestion()
		return
	}
	// The same pending ask re-delivered by a snapshot must not reset the
	// user's in-progress answers.
	if m.pendingQuestion != nil && reflect.DeepEqual(m.pendingQuestion.Questions, payload.Questions) {
		m.pendingQuestion = payload
		return
	}
	m.pendingQuestion = payload
	if m.questionPanelBlocked() {
		m.questionPanelOpen = false
		m.status = questionPendingHint
		return
	}
	m.openQuestionPanel()
}

// clearPendingQuestion drops all question state; question.cleared and
// snapshots without pending_question both land here. The status hint is only
// replaced when it is still a question hint, so unrelated status text stays.
func (m *model) clearPendingQuestion() {
	hadQuestion := m.pendingQuestion != nil
	m.pendingQuestion = nil
	m.questionPanelOpen = false
	m.questionIndex = 0
	m.questionCursor = 0
	m.questionChecked = nil
	m.questionAnswers = nil
	if hadQuestion && (m.status == questionPendingHint || m.status == questionComposerHint || strings.HasPrefix(m.status, "Answering question")) {
		m.status = "Connected"
	}
	m.layoutConversation()
}

func (m *model) openQuestionPanel() {
	if m.pendingQuestion == nil || len(m.pendingQuestion.Questions) == 0 {
		return
	}
	m.questionPanelOpen = true
	m.questionIndex = 0
	m.questionCursor = 0
	m.questionChecked = nil
	m.questionAnswers = nil
	m.status = fmt.Sprintf("Answering question (1/%d) — esc postpones", len(m.pendingQuestion.Questions))
	m.layoutConversation()
}

// questionPanelBlocked reports whether another modal owns the screen; the
// question panel never steals focus from an open picker or form.
func (m model) questionPanelBlocked() bool {
	return m.secretPanelActive() || m.manualPanelActive() || m.showAgentSearch || m.showAgentList || m.showLogin || m.showSettings ||
		m.showHelp || m.showModelList || m.showClaudeSessionChoice
}

// questionPanelActive reports whether the pending ask owns the bottom of the
// frame. While active the panel replaces the composer, plan, attachment
// chips, pending dock, and command menu — the conversation stays visible
// above it instead of being covered by a separate screen.
func (m model) questionPanelActive() bool {
	return m.questionPanelOpen && m.pendingQuestion != nil
}

func (m model) currentQuestion() (askQuestion, bool) {
	if m.pendingQuestion == nil || m.questionIndex < 0 || m.questionIndex >= len(m.pendingQuestion.Questions) {
		return askQuestion{}, false
	}
	return m.pendingQuestion.Questions[m.questionIndex], true
}

// handleQuestionKey drives the answer panel; every key is consumed while the
// panel is open, so picker keys never leak into the composer underneath. The
// trailing "Other" row hands off to the composer: any plain message answers
// the question server-side.
func (m model) handleQuestionKey(msg tea.KeyMsg) (model, tea.Cmd) {
	question, ok := m.currentQuestion()
	if !ok {
		m.questionPanelOpen = false
		return m, nil
	}
	lastRow := len(question.Options) // the "Other" row
	switch msg.Type {
	case tea.KeyUp:
		m.questionCursor = max(0, m.questionCursor-1)
	case tea.KeyDown:
		m.questionCursor = min(lastRow, m.questionCursor+1)
	case tea.KeySpace:
		if question.MultiSelect && m.questionCursor < len(question.Options) {
			if m.questionChecked == nil {
				m.questionChecked = map[int]bool{}
			}
			m.questionChecked[m.questionCursor] = !m.questionChecked[m.questionCursor]
		}
	case tea.KeyEsc:
		// The question stays pending server-side; /answer reopens the picker.
		m.questionPanelOpen = false
		m.status = questionPendingHint
		m.layoutConversation()
	case tea.KeyEnter:
		return m.confirmQuestionSelection(question)
	case tea.KeyRunes:
		switch string(msg.Runes) {
		case "k":
			m.questionCursor = max(0, m.questionCursor-1)
		case "j":
			m.questionCursor = min(lastRow, m.questionCursor+1)
		}
	}
	return m, nil
}

func (m model) confirmQuestionSelection(question askQuestion) (model, tea.Cmd) {
	if m.questionCursor >= len(question.Options) {
		// "Other": free text is a valid answer; the composer submit path
		// answers and clears the question like any message.
		m.questionPanelOpen = false
		m.status = questionComposerHint
		m.layoutConversation()
		return m, nil
	}
	var labels []string
	if question.MultiSelect {
		for index, option := range question.Options {
			if m.questionChecked[index] {
				labels = append(labels, option.Label)
			}
		}
	}
	// Single select — and a multi-select confirm with nothing toggled — take
	// the highlighted option.
	if len(labels) == 0 {
		labels = append(labels, question.Options[m.questionCursor].Label)
	}
	m.questionAnswers = append(m.questionAnswers, questionAnswerLine(question, labels))
	m.questionIndex++
	m.questionCursor = 0
	m.questionChecked = nil
	if m.pendingQuestion != nil && m.questionIndex < len(m.pendingQuestion.Questions) {
		m.status = fmt.Sprintf("Answering question (%d/%d) — esc postpones", m.questionIndex+1, len(m.pendingQuestion.Questions))
		return m, nil
	}
	answer := strings.Join(m.questionAnswers, "; ")
	// sendMessage clears the pending question optimistically and submits the
	// combined answer exactly like composer text.
	return m.sendMessage(answer)
}

// questionAnswerLine renders one question's answer as "Header: label" (or the
// question text when no header exists); multi-select labels join with ", ".
func questionAnswerLine(question askQuestion, labels []string) string {
	prefix := strings.TrimSpace(question.Header)
	if prefix == "" {
		prefix = strings.TrimSpace(question.Question)
	}
	return prefix + ": " + strings.Join(labels, ", ")
}

// wrapIndented word-wraps possibly styled text to the panel width and indents
// every continuation line, so wrapped option text lines up under its label
// instead of under the selection marker.
func wrapIndented(text string, width, indent int) string {
	indent = clamp(indent, 0, max(0, width-1))
	lines := strings.Split(wrapPlain(text, max(1, width-indent)), "\n")
	pad := strings.Repeat(" ", indent)
	for i := 1; i < len(lines); i++ {
		lines[i] = pad + lines[i]
	}
	return strings.Join(lines, "\n")
}

// indentBlock wraps text to the remaining width and indents every line —
// including the first — so a whole block occupies its own column. Option
// descriptions use it to sit strictly to the right of every label column.
func indentBlock(text string, width, indent int) string {
	indent = clamp(indent, 0, max(0, width-1))
	pad := strings.Repeat(" ", indent)
	lines := strings.Split(wrapPlain(text, max(1, width-indent)), "\n")
	for i := range lines {
		lines[i] = pad + lines[i]
	}
	return strings.Join(lines, "\n")
}

// descriptionOffset is how far an option's description is indented past its
// own label column. It is non-zero on purpose: a wrapped description line
// must never start in the column where the next option's label starts, which
// is what made options and continuation text indistinguishable.
const descriptionOffset = 2

// otherRowDescription is the trailing row's own hint, rendered like any other
// option description instead of being glued to its label.
const otherRowDescription = "type your own answer in the composer"

// questionPanelLines builds the fully wrapped panel body — header, question
// text, every option label and description at full length — plus the line
// range of the selected row, so rendering can scroll within the panel while
// keeping the whole highlighted option visible. Nothing is truncated.
//
// Layout contract, relied on by the tests:
//   - every row (each option plus the trailing "Other") is preceded by one
//     blank line, so option boundaries are unambiguous;
//   - a row's label starts at the marker width (2, or 4 in multi-select) and
//     any wrapped label line is indented past that column;
//   - a row's description is on its own line(s), indented descriptionOffset
//     columns past the label, so no continuation line can be mistaken for the
//     next option.
func (m model) questionPanelLines(width int) (lines []string, selStart, selEnd int) {
	question, ok := m.currentQuestion()
	if !ok {
		return nil, 0, 0
	}
	width = max(1, width)
	add := func(text string) {
		lines = append(lines, strings.Split(text, "\n")...)
	}
	if header := strings.TrimSpace(question.Header); header != "" {
		add(wrapPlain(userStyle.Render(header), width))
	}
	add(wrapIndented(bodyStyle.Render("❓ "+question.Question), width, 2))

	// One row per option plus the trailing "Other" row; they render
	// identically so "Other" reads as a choice, never as a description.
	for index := 0; index <= len(question.Options); index++ {
		marker, style := "  ", hintStyle
		if index == m.questionCursor {
			marker, style = "❯ ", userStyle
		}
		check := ""
		if question.MultiSelect {
			check = "  "
			if index < len(question.Options) {
				check = "☐ "
				if m.questionChecked[index] {
					check = "✓ "
				}
			}
		}
		label, description := "Other", otherRowDescription
		if index < len(question.Options) {
			label, description = question.Options[index].Label, question.Options[index].Description
		}
		labelIndent := lipgloss.Width(marker + check)

		lines = append(lines, "")
		start := len(lines)
		add(wrapIndented(style.Render(marker+check+label), width, labelIndent+descriptionOffset))
		if description != "" {
			add(indentBlock(hintStyle.Render(description), width, labelIndent+descriptionOffset))
		}
		if index == m.questionCursor {
			selStart, selEnd = start, len(lines)-1
		}
	}
	return lines, selStart, selEnd
}

// questionPanelRows is the exact number of frame rows the panel occupies:
// every wrapped body line plus the pinned hint row, clamped so the transcript
// always keeps at least one row. fixedChromeRows reserves exactly this many.
func (m model) questionPanelRows() int {
	if !m.questionPanelActive() {
		return 0
	}
	lines, _, _ := m.questionPanelLines(m.listWidth())
	intrinsic := len(lines) + 1
	if m.height <= 0 {
		return intrinsic
	}
	top := topBarHeight
	if m.inline {
		top = 0
	}
	available := m.contentHeight() - top - 2 - m.statusRows() - 1
	return min(intrinsic, max(2, available))
}

// questionPanelView renders the pinned bottom panel. When the wrapped body is
// taller than the panel's share of the frame it scrolls within the panel,
// keeping the selected row fully visible — long text pages instead of being
// cut. The hint row stays pinned to the panel's bottom edge.
func (m model) questionPanelView() string {
	question, ok := m.currentQuestion()
	if !ok {
		return ""
	}
	width := m.listWidth()
	lines, selStart, selEnd := m.questionPanelLines(width)
	body := m.questionPanelRows() - 1
	if body > 0 && len(lines) > body {
		span := selEnd - selStart + 1
		offset := clamp(selStart-max(0, body-span)/2, 0, len(lines)-body)
		if selEnd >= offset+body {
			offset = clamp(selEnd-body+1, 0, len(lines)-body)
		}
		if selStart < offset {
			offset = selStart
		}
		// Never open the scrolled window on a row separator: a leading blank
		// row reads as a rendering glitch and wastes a scarce line.
		if offset > 0 && strings.TrimSpace(lines[offset]) == "" {
			switch {
			case offset+body < len(lines) && selEnd < offset+body:
				offset++
			case selEnd <= offset+body-2:
				offset--
			}
		}
		lines = lines[offset : offset+body]
	}
	hints := "↑/↓ select · enter confirm · esc answer later"
	if question.MultiSelect {
		hints = "↑/↓ select · space toggle · enter confirm · esc answer later"
	}
	progress := fmt.Sprintf("question %d/%d", m.questionIndex+1, len(m.pendingQuestion.Questions))
	hintLine := rightAnchoredPendingLine(hintStyle.Render(hints), progress, width)
	return strings.Join(append(lines, hintLine), "\n")
}
