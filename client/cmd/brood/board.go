package main

import (
	"encoding/json"
	"fmt"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// boardCard is one user ask on the /tasks kanban board, decoded verbatim
// from the daemon's board.snapshot contract.
type boardCard struct {
	ID          string `json:"id"`
	Title       string `json:"title"`
	Status      string `json:"status"`
	OwnerAgent  string `json:"owner_agent"`
	OpenedAt    string `json:"opened_at"`
	UpdatedAt   string `json:"updated_at"`
	Resurrected int    `json:"resurrected"`
	TurnsCount  int    `json:"turns_count"`
}

// boardSnapshot is the full board.snapshot payload: cards in status columns
// plus per-agent todo lists, joined client-side under each active card's owner.
type boardSnapshot struct {
	Cards []boardCard           `json:"cards"`
	Todos map[string][]todoItem `json:"todos"`
}

// boardColumnOrder fixes the kanban lanes left to right. Cards whose status
// matches no lane are dropped rather than invented a fifth column.
var boardColumnOrder = []struct{ status, title string }{
	{"backlog", "Backlog"},
	{"active", "Active"},
	{"done", "Done"},
	{"dropped", "Dropped"},
}

// boardCardData is one renderable card, fully derived: owner already resolved
// to a display name, todos already filtered to the open items that belong
// beneath it. Mirrors agentRowData.
type boardCardData struct {
	selected bool
	title    string
	meta     string     // "owner · 3 turns · ↺2" plain text, "" hides the line
	todos    []todoItem // open items of the owner, active column only
}

// boardColumnData is one derived kanban lane.
type boardColumnData struct {
	title   string
	focused bool
	cards   []boardCardData
}

// boardColumnsData derives the whole board in one place so key handling and
// rendering can never disagree about which cards exist where.
func (m model) boardColumnsData() []boardColumnData {
	columns := make([]boardColumnData, 0, len(boardColumnOrder))
	for at, lane := range boardColumnOrder {
		column := boardColumnData{title: lane.title, focused: at == m.boardColumn}
		for _, card := range m.board.Cards {
			if card.Status != lane.status {
				continue
			}
			data := boardCardData{title: card.Title}
			if data.title == "" {
				data.title = card.ID
			}
			pieces := []string{}
			if card.OwnerAgent != "" {
				// agentDisplayName falls back to the raw id when the roster no
				// longer lists the owner, so ownership never silently vanishes.
				pieces = append(pieces, m.agentDisplayName(card.OwnerAgent))
			}
			if card.TurnsCount > 0 {
				pieces = append(pieces, fmt.Sprintf("%d turns", card.TurnsCount))
			}
			if card.Resurrected > 0 {
				pieces = append(pieces, fmt.Sprintf("↺%d", card.Resurrected))
			}
			data.meta = strings.Join(pieces, " · ")
			// The join the board exists for: an active card shows its owner's
			// open todo items so plan progress reads without opening the agent.
			if lane.status == "active" && card.OwnerAgent != "" {
				for _, item := range m.board.Todos[card.OwnerAgent] {
					if !item.Done {
						data.todos = append(data.todos, item)
					}
				}
			}
			column.cards = append(column.cards, data)
		}
		if column.focused && len(column.cards) > 0 {
			column.cards[clamp(m.boardSelected, 0, len(column.cards)-1)].selected = true
		}
		columns = append(columns, column)
	}
	return columns
}

// boardCardCount is the focused column's card total, for selection clamping.
func (m model) boardCardCount(columnIndex int) int {
	if columnIndex < 0 || columnIndex >= len(boardColumnOrder) {
		return 0
	}
	count := 0
	for _, card := range m.board.Cards {
		if card.Status == boardColumnOrder[columnIndex].status {
			count++
		}
	}
	return count
}

// boardMinColumnWidth is the narrowest a lane may render side by side; below
// it the board stacks lanes vertically instead of truncating titles away.
const (
	boardMinColumnWidth = 16
	boardColumnGutter   = 2
)

// renderBoardColumnLines renders one lane's cards as styled lines bounded to
// width. Shared by the side-by-side and the stacked narrow layout.
func renderBoardColumnLines(column boardColumnData, width int) (lines []string, selectedLine int) {
	headerStyle := todoHeaderStyle
	if column.focused {
		headerStyle = userStyle
	}
	lines = append(lines, xansi.Truncate(headerStyle.Render(fmt.Sprintf("%s (%d)", column.title, len(column.cards))), width, "…"), "")
	if len(column.cards) == 0 {
		lines = append(lines, hintStyle.Render(xansi.Truncate("—", width, "…")))
		return lines, 0
	}
	for _, card := range column.cards {
		marker, style := "  ", bodyStyle
		if card.selected {
			marker, style = "❯ ", userStyle
			selectedLine = len(lines)
		}
		lines = append(lines, xansi.Truncate(style.Render(marker+card.title), width, "…"))
		if card.meta != "" {
			lines = append(lines, xansi.Truncate(hintStyle.Render("  "+card.meta), width, "…"))
		}
		for _, item := range card.todos {
			badge := ""
			if priorityStyle, ok := priorityStyles[item.Priority]; ok {
				badge = priorityStyle.Render(item.Priority) + " "
			}
			lines = append(lines, xansi.Truncate(todoPendingStyle.Render("    ○ ")+badge+todoPendingStyle.Render(item.Task), width, "…"))
		}
		lines = append(lines, "")
	}
	return lines[:len(lines)-1], selectedLine
}

// renderBoard lays the derived lanes out for the overlay frame: side by side
// when every lane gets at least boardMinColumnWidth, stacked otherwise. The
// returned selectedRow keeps the focused card in view when the frame scrolls.
func renderBoard(columns []boardColumnData, width int) (rows []string, selectedRow int) {
	if width <= 0 {
		width = 80
	}
	columnWidth := (width - boardColumnGutter*(len(columns)-1)) / max(1, len(columns))
	if columnWidth < boardMinColumnWidth {
		// Narrow terminal: lanes stack vertically, each keeping the full width.
		for at, column := range columns {
			lines, selectedLine := renderBoardColumnLines(column, width)
			if column.focused {
				selectedRow = len(rows) + selectedLine
			}
			rows = append(rows, lines...)
			if at < len(columns)-1 {
				rows = append(rows, "")
			}
		}
		return rows, selectedRow
	}
	rendered := make([][]string, len(columns))
	height := 0
	for at, column := range columns {
		lines, selectedLine := renderBoardColumnLines(column, columnWidth)
		if column.focused {
			selectedRow = selectedLine
		}
		rendered[at] = lines
		height = max(height, len(lines))
	}
	pad := lipgloss.NewStyle().Width(columnWidth)
	gutter := strings.Repeat(" ", boardColumnGutter)
	for line := 0; line < height; line++ {
		cells := make([]string, len(rendered))
		for at, lines := range rendered {
			cell := ""
			if line < len(lines) {
				cell = lines[line]
			}
			cells[at] = pad.Render(cell)
		}
		rows = append(rows, strings.TrimRight(strings.Join(cells, gutter), " "))
	}
	return rows, selectedRow
}

// boardView renders the /tasks overlay above the shared bottom-pinned chrome.
func (m model) boardView() string {
	width := m.listWidth()
	var rows []string
	selectedRow := 0
	badge := ""
	switch {
	case m.boardLoading && len(m.board.Cards) == 0:
		rows = []string{hintStyle.Render("Loading board…")}
	case len(m.board.Cards) == 0:
		rows = []string{hintStyle.Render("No tasks yet.")}
	default:
		rows, selectedRow = renderBoard(m.boardColumnsData(), width)
		badge = fmt.Sprintf("%d cards", len(m.board.Cards))
	}
	hint := "←/→/tab column · ↑/↓ card · r refresh · esc close"
	if xansi.StringWidth(hint) > width {
		hint = "←/→ · ↑/↓ · r · esc"
	}
	return m.overlayFrame(rows, selectedRow, hint, "tasks", badge)
}

// handleBoardKey owns every keystroke while the board is on screen; the board
// is a modal like settings, so unhandled keys are swallowed rather than
// leaking into the composer underneath.
func (m model) handleBoardKey(msg tea.KeyMsg) (model, tea.Cmd) {
	switch msg.String() {
	case "esc", "q":
		m.showBoard = false
		return m, nil
	case "left", "shift+tab":
		m.boardColumn = (m.boardColumn + len(boardColumnOrder) - 1) % len(boardColumnOrder)
		m.boardSelected = 0
		return m, nil
	case "right", "tab":
		m.boardColumn = (m.boardColumn + 1) % len(boardColumnOrder)
		m.boardSelected = 0
		return m, nil
	case "up", "k":
		m.boardSelected = clamp(m.boardSelected-1, 0, max(0, m.boardCardCount(m.boardColumn)-1))
		return m, nil
	case "down", "j":
		m.boardSelected = clamp(m.boardSelected+1, 0, max(0, m.boardCardCount(m.boardColumn)-1))
		return m, nil
	case "r":
		m.boardLoading = true
		return m, requestCmd(m.backend, "board.snapshot", nil)
	}
	return m, nil
}

// applyBoardSnapshot folds a board.snapshot response into the model. The
// payload is decoded on its own rather than through applyResponse's shared
// result struct so the contract stays in one place.
func (m *model) applyBoardSnapshot(raw json.RawMessage) {
	m.boardLoading = false
	var payload struct {
		boardSnapshot
		Error string `json:"error"`
	}
	if err := jsonUnmarshal(raw, &payload); err != nil {
		m.status = err.Error()
		return
	}
	if payload.Error != "" {
		m.status = payload.Error
		return
	}
	m.board = payload.boardSnapshot
	m.boardSelected = clamp(m.boardSelected, 0, max(0, m.boardCardCount(m.boardColumn)-1))
}
