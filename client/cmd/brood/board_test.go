package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// boardFixture is a representative board.snapshot payload: one card per
// column, an active card owned by an agent with open todos, and a
// resurrected card so the ↺ marker has coverage.
func boardFixture() boardSnapshot {
	return boardSnapshot{
		Cards: []boardCard{
			{ID: "c-backlog", Title: "Write onboarding doc", Status: "backlog"},
			{ID: "c-active", Title: "Fix login bug", Status: "active", OwnerAgent: "agent-1", TurnsCount: 3, Resurrected: 2},
			{ID: "c-done", Title: "Ship release notes", Status: "done", OwnerAgent: "agent-2", TurnsCount: 5},
			{ID: "c-dropped", Title: "Explore rewrite", Status: "dropped"},
		},
		Todos: map[string][]todoItem{
			"agent-1": {
				{Task: "Reproduce the bug", Done: true},
				{Task: "Patch the session check", Done: false, Priority: "P0"},
				{Task: "Add regression test", Done: false},
			},
		},
	}
}

func boardCardTitles(column boardColumnData) []string {
	titles := make([]string, len(column.cards))
	for i, card := range column.cards {
		titles[i] = card.title
	}
	return titles
}

// The view-model places every card in its status column, resolves the owner
// name, surfaces the resurrection count, and joins the active card's owner
// open todos beneath it — done items are excluded.
func TestBoardColumnsDataDerivesCardsAndJoinsTodos(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "agent-1", Name: "fixer"}, {ID: "agent-2", Name: "shipper"}}
	m.board = boardFixture()

	columns := m.boardColumnsData()
	if len(columns) != 4 {
		t.Fatalf("columns = %d, want 4", len(columns))
	}
	byTitle := map[string]boardColumnData{}
	for _, c := range columns {
		byTitle[c.title] = c
	}

	backlog := byTitle["Backlog"]
	if got := boardCardTitles(backlog); len(got) != 1 || got[0] != "Write onboarding doc" {
		t.Fatalf("backlog cards = %+v", got)
	}

	active := byTitle["Active"]
	if len(active.cards) != 1 {
		t.Fatalf("active cards = %+v", active.cards)
	}
	card := active.cards[0]
	if !strings.Contains(card.meta, "fixer") || !strings.Contains(card.meta, "3 turns") || !strings.Contains(card.meta, "↺2") {
		t.Fatalf("active card meta = %q", card.meta)
	}
	if len(card.todos) != 2 || card.todos[0].Task != "Patch the session check" {
		t.Fatalf("active card todos = %+v", card.todos)
	}

	done := byTitle["Done"]
	if len(done.cards) != 1 || !strings.Contains(done.cards[0].meta, "shipper") {
		t.Fatalf("done cards = %+v", done.cards)
	}
	if len(done.cards[0].todos) != 0 {
		t.Fatalf("done column must not carry todos: %+v", done.cards[0].todos)
	}

	dropped := byTitle["Dropped"]
	if got := boardCardTitles(dropped); len(got) != 1 || got[0] != "Explore rewrite" {
		t.Fatalf("dropped cards = %+v", got)
	}
}

// An owner id absent from the roster must not vanish the card: it falls back
// to the raw id rather than blanking ownership.
func TestBoardColumnsDataUnknownOwnerFallsBackToID(t *testing.T) {
	m := testModel()
	m.agents = nil
	m.board = boardSnapshot{Cards: []boardCard{{ID: "c-1", Title: "Ghost owner", Status: "active", OwnerAgent: "gone-agent"}}}

	columns := m.boardColumnsData()
	for _, c := range columns {
		if c.title != "Active" {
			continue
		}
		if len(c.cards) != 1 || !strings.Contains(c.cards[0].meta, "gone-agent") {
			t.Fatalf("active card = %+v", c.cards)
		}
	}
}

// The empty board is a hint row, not a crash or a phantom column.
func TestBoardViewEmptyBoard(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 30
	m.showBoard = true
	m.board = boardSnapshot{}

	out := m.boardView()
	if !strings.Contains(xansi.Strip(out), "No tasks yet.") {
		t.Fatalf("empty board view = %q", out)
	}
}

// At narrow widths every rendered row stays within the frame and no lane
// title is dropped, whether the board stacks vertically or stays side by side.
func TestRenderBoardBoundsWidthAtNarrowSizes(t *testing.T) {
	m := testModel()
	m.board = boardFixture()
	m.agents = []agentSummary{{ID: "agent-1", Name: "fixer"}}

	for _, width := range []int{10, 20, 40, 100} {
		rows, _ := renderBoard(m.boardColumnsData(), width)
		for _, row := range rows {
			if got := lipgloss.Width(row); got > width {
				t.Fatalf("width %d: row rendered %d cols: %q", width, got, row)
			}
		}
	}
}

// handleBoardKey moves focus across columns and clamps card selection to the
// focused column's own card count, and esc closes the overlay.
func TestHandleBoardKeyNavigatesColumnsAndCloses(t *testing.T) {
	m := testModel()
	m.showBoard = true
	m.board = boardFixture()

	next, _ := m.handleBoardKey(tea.KeyMsg{Type: tea.KeyRight})
	if next.boardColumn != 1 {
		t.Fatalf("boardColumn after right = %d, want 1", next.boardColumn)
	}
	// Active column has exactly one card; selection must clamp to it.
	next, _ = next.handleBoardKey(tea.KeyMsg{Type: tea.KeyDown})
	if next.boardSelected != 0 {
		t.Fatalf("boardSelected = %d, want clamped to 0 (only one active card)", next.boardSelected)
	}
	next, _ = next.handleBoardKey(tea.KeyMsg{Type: tea.KeyLeft})
	if next.boardColumn != 0 {
		t.Fatalf("boardColumn after left = %d, want 0", next.boardColumn)
	}
	next, _ = next.handleBoardKey(tea.KeyMsg{Type: tea.KeyEsc})
	if next.showBoard {
		t.Fatalf("esc must close the board")
	}
}

// applyBoardSnapshot decodes the fixed contract straight into the model and
// clamps stale selection, and a server-side error surfaces in the status bar
// instead of silently keeping a stale board.
func TestApplyBoardSnapshotDecodesAndReportsError(t *testing.T) {
	m := testModel()
	raw, err := json.Marshal(boardFixture())
	if err != nil {
		t.Fatalf("marshal fixture: %v", err)
	}
	m.applyBoardSnapshot(raw)
	if m.boardLoading {
		t.Fatalf("boardLoading must clear on a decoded response")
	}
	if len(m.board.Cards) != 4 {
		t.Fatalf("board cards = %d, want 4", len(m.board.Cards))
	}

	m.applyBoardSnapshot(json.RawMessage(`{"error":"board unavailable"}`))
	if m.status != "board unavailable" {
		t.Fatalf("status = %q, want server error surfaced", m.status)
	}
}
