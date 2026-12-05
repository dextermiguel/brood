package main

import (
	"encoding/json"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"regexp"
	"strings"
	"testing"
	"time"
)

func todoItemText(block string) string {
	rows := strings.Split(xansi.Strip(block), "\n")
	for i, row := range rows {
		rows[i] = strings.TrimRight(regexp.MustCompile(`\s+\d+/\d+ done$`).ReplaceAllString(row, ""), " ")
	}
	return strings.Join(rows, "\n")
}

func TestTodoTallyOnLastItemAndTickerSpacing(t *testing.T) {
	for _, running := range []bool{false, true} {
		for _, inline := range []bool{false, true} {
			m := testModel()
			m.width, m.height = 80, 30
			m.inline = inline
			m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
			m.pinnedToBottom = true
			m.todos = []todoItem{{Task: "inspect", Done: true}, {Task: "implement", Done: true}, {Task: "verify", Done: false}}
			if running {
				m.loading = true
				m.generationStarted = time.Now()
			}
			m.resize()
			chrome := xansi.Strip(m.bottomChrome())
			rows := strings.Split(chrome, "\n")
			first := -1
			for i, row := range rows {
				if strings.Contains(row, "✓ inspect") {
					first = i
				}
				if strings.Contains(row, "2/3 done") && !strings.Contains(row, "● verify") {
					t.Fatalf("tally not beside last item: %q", row)
				}
			}
			if first < 0 || strings.Count(chrome, "2/3 done") != 1 {
				t.Fatalf("missing plan/tally: %s", chrome)
			}
			if !strings.HasSuffix(rows[first+2], "2/3 done") || lipgloss.Width(rows[first+2]) != m.contentWidth() {
				t.Fatalf("tally not right aligned: %q", rows[first+2])
			}
			if strings.TrimSpace(rows[first-1]) != "" {
				t.Fatalf("missing gap above plan: %s", chrome)
			}
			if running {
				if first < 2 || strings.TrimSpace(rows[first-2]) == "" {
					t.Fatalf("missing ticker above gap: %s", chrome)
				}
			} else if first != 1 {
				t.Fatalf("idle ticker left extra rows: %s", chrome)
			}
			for _, row := range rows[:first] {
				if strings.Contains(row, "─") {
					t.Fatalf("conversation divider remains: %q", row)
				}
			}
			if got := strings.Count(m.View(), "\n") + 1; !inline && got != m.height {
				t.Fatalf("frame height=%d want %d", got, m.height)
			}
		}
	}
}

func TestTodoTallyFitsNarrowAndLongRows(t *testing.T) {
	for _, width := range []int{12, 24, 80} {
		m := testModel()
		m.width, m.height = width, 24
		m.todos = []todoItem{{Task: strings.Repeat("long task ", 30), Done: false}}
		m.resize()
		row := xansi.Strip(m.renderTodos())
		if lipgloss.Width(row) > m.contentWidth() {
			t.Fatalf("overflow at %d: %q", width, row)
		}
		if !strings.Contains(row, "0/1 done") {
			t.Fatalf("missing tally at %d: %q", width, row)
		}
	}
}

func TestTodoNestedSubtaskIndentationAndJSONDecode(t *testing.T) {
	raw := `{"todos":[{"task":"parent step","done":false,"priority":"high","depth":0},{"task":"child step","done":false,"depth":1},{"task":"deep step","done":false,"depth":6}]}`
	var payload conversationPayload
	if err := json.Unmarshal([]byte(raw), &payload); err != nil {
		t.Fatalf("json.Unmarshal failed: %v", err)
	}
	if len(payload.Todos) != 3 || payload.Todos[0].Depth != 0 || payload.Todos[1].Depth != 1 || payload.Todos[2].Depth != 6 {
		t.Fatalf("decoded todos = %#v", payload.Todos)
	}

	m := testModel()
	m.width, m.height = 80, 24
	m.todos = payload.Todos
	m.resize()

	got := todoItemText(m.renderTodos())
	want := strings.Join([]string{
		"  ● parent step",
		"    ○ child step",
		"          ○ deep step",
	}, "\n")
	if got != want {
		t.Fatalf("nested todo rendering mismatch:\ngot:\n%s\nwant:\n%s", got, want)
	}
}

func TestTodoAllDoneCollapsesToSingleQuietSummaryLine(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.todos = []todoItem{
		{Task: "first finished task", Done: true},
		{Task: "second finished task", Done: true},
		{Task: "third finished task", Done: true},
		{Task: "fourth finished task", Done: true},
		{Task: "fifth finished task", Done: true},
	}
	m.resize()

	rendered := xansi.Strip(m.renderTodos())
	if lines := strings.Split(rendered, "\n"); len(lines) != 1 || m.todoHeight() != 1 {
		t.Fatalf("all-done todos should collapse to 1 line (height=%d): %q", m.todoHeight(), rendered)
	}
	if rendered != "  ✓ 5/5 done" {
		t.Fatalf("all-done summary = %q, want %q", rendered, "  ✓ 5/5 done")
	}
	for _, task := range []string{"first finished", "second finished", "fifth finished"} {
		if strings.Contains(rendered, task) {
			t.Fatalf("all-done summary should not render finished task %q: %q", task, rendered)
		}
	}

	// Mixed open + done list continues rendering open tasks normally.
	m.todos = append(m.todos, todoItem{Task: "still open", Done: false})
	mixed := xansi.Strip(m.renderTodos())
	if !strings.Contains(mixed, "● still open") || strings.Count(mixed, "\n") == 0 {
		t.Fatalf("mixed todo list should render open tasks normally: %q", mixed)
	}
}
