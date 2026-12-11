package main

import (
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

func agentListRows(d agentListData) []agentRowData {
	rows := []agentRowData{}
	for _, line := range d.lines {
		if line.kind == agentLineRow {
			rows = append(rows, line.row)
		}
	}
	return rows
}

func TestAgentListDataDerivesRowsAndSelection(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 30
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "harness", Status: "running", QueueCount: 2, BackgroundJobCount: 1},
		{ID: "agent-2", Status: "idle", Preview: "last reply text", LastActiveAt: "2026-08-09T00:00:00Z"},
	}
	m.selectedAgent = 1

	d := m.agentListData(time.Date(2026, 8, 9, 1, 0, 0, 0, time.UTC))
	rows := agentListRows(d)
	if len(rows) != 2 {
		t.Fatalf("rows = %d, want 2: %+v", len(rows), d.lines)
	}
	// Group ordering is agentListEntries' concern; assert rows by identity.
	byLabel := map[string]agentRowData{}
	for _, row := range rows {
		byLabel[row.label] = row
	}
	running := byLabel["harness"]
	if running.suffix != " · 2 queued · 1 jobs" || running.activity != "" {
		t.Fatalf("running row = %+v", running)
	}
	idle := byLabel["agent-2"]
	if !idle.selected || idle.detail != "last reply text" || idle.activity != "1h ago" {
		t.Fatalf("idle row = %+v", idle)
	}
	if d.lines[d.selectedRow].kind != agentLineRow || !d.lines[d.selectedRow].row.selected {
		t.Fatalf("selectedRow %d does not point at the selected row", d.selectedRow)
	}
}

func TestAgentListDataWarnsAtAgentLimit(t *testing.T) {
	m := testModel()
	m.agentLimit, m.liveAgentCount = 4, 4
	d := m.agentListData(time.Now())
	if len(d.warnings) != 1 {
		t.Fatalf("warnings = %v", d.warnings)
	}
}

func TestAgentListDataEmptyStates(t *testing.T) {
	m := testModel()
	m.agents = nil
	d := m.agentListData(time.Now())
	if len(d.lines) != 1 || d.lines[0].kind != agentLineHint || d.lines[0].text != "No agents yet." {
		t.Fatalf("empty state lines = %+v", d.lines)
	}
}

// Rendering stays bounded: every row is at most the overlay width, and the
// activity column keeps its right anchor at any width.
func TestRenderAgentRowBoundsWidthAndAnchorsActivity(t *testing.T) {
	row := agentRowData{
		label:    "an-agent-with-a-really-long-name",
		suffix:   " · idle",
		detail:   "a very long description that will need truncation to fit narrow widths",
		activity: "3h",
	}
	for _, width := range []int{20, 40, 80} {
		out := renderAgentRow(row, width)
		if got := lipgloss.Width(out); got > width {
			t.Fatalf("width %d: row rendered %d cols", width, got)
		}
		if plain := xansi.Strip(out); !stringsHasSuffix(plain, "3h") {
			t.Fatalf("width %d: activity lost its right anchor: %q", width, plain)
		}
	}
}

func stringsHasSuffix(s, suffix string) bool {
	return len(s) >= len(suffix) && s[len(s)-len(suffix):] == suffix
}

// Channel-owned rows must remain visible and identifiable in the roster:
// they carry a telegram marker in the suffix even when unnamed.
func TestAgentListDataMarksTelegramOwnedRows(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 30
	m.agents = []agentSummary{
		{ID: "chan-1", Status: "running", ChannelOwner: "telegram"},
	}
	d := m.agentListData(time.Now())
	rows := agentListRows(d)
	if len(rows) != 1 {
		t.Fatalf("rows = %d, want 1: %+v", len(rows), d.lines)
	}
	if rows[0].label != "chan-1" || !strings.Contains(rows[0].suffix, "telegram") {
		t.Fatalf("telegram row = %+v", rows[0])
	}
}

func TestRenderAgentRowFixedWidthStatusGutterAlignsTitles(t *testing.T) {
	idle := xansi.Strip(renderAgentRow(agentRowData{label: "alpha", status: "idle"}, 40))
	running := xansi.Strip(renderAgentRow(agentRowData{label: "alpha", status: "running", spinner: "⠋"}, 40))
	unread := xansi.Strip(renderAgentRow(agentRowData{label: "alpha", status: "idle", unread: 1}, 40))
	errored := xansi.Strip(renderAgentRow(agentRowData{label: "alpha", status: "error"}, 40))

	col := func(line string) int {
		idx := strings.Index(line, "alpha")
		if idx < 0 {
			return -1
		}
		return xansi.StringWidth(line[:idx])
	}
	if col(idle) != 4 || col(running) != 4 || col(unread) != 4 || col(errored) != 4 {
		t.Fatalf("status gutter shifted title alignment: idle=%q running=%q unread=%q errored=%q", idle, running, unread, errored)
	}
}

func TestAgentListShowsSubagentsByDefaultAndTogglesWithW(t *testing.T) {
	m := testModel()
	m.width, m.height = 120, 24
	m.resize()
	if !m.showSubagents {
		t.Fatal("showSubagents should default to true")
	}
	m.agents = []agentSummary{
		{ID: "lead", Name: "Lead", Status: "idle"},
		{ID: "worker", Name: "Worker", Status: "running", Subagent: true, ParentID: "lead"},
	}

	view := xansi.Strip(m.agentListView())
	if !strings.Contains(view, "└─ Worker") || !strings.Contains(view, "w hide workers") {
		t.Fatalf("default view should show nested subagent and hide-workers hint: %q", view)
	}

	m.selectedAgent = 1
	hidden, _, ok := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("w")})
	if !ok || hidden.showSubagents {
		t.Fatalf("pressing w should hide subagents, got showSubagents=%t ok=%t", hidden.showSubagents, ok)
	}
	if hidden.agents[hidden.selectedAgent].ID != "lead" {
		t.Fatalf("hiding subagents should clamp selection to visible parent, got %q", hidden.agents[hidden.selectedAgent].ID)
	}
	hiddenView := xansi.Strip(hidden.agentListView())
	if strings.Contains(hiddenView, "Worker") || !strings.Contains(hiddenView, "w show workers") {
		t.Fatalf("hidden view should omit subagent and advertise w show workers: %q", hiddenView)
	}

	shown, _, ok := hidden.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("w")})
	if !ok || !shown.showSubagents {
		t.Fatalf("pressing w again should restore subagents")
	}
	if !strings.Contains(xansi.Strip(shown.agentListView()), "└─ Worker") {
		t.Fatalf("restored view should render nested subagent again")
	}
}

func TestAgentListMultiLevelTreeAndKeyboardNavigation(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "root", Name: "Root", Status: "idle", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "c1", Name: "ChildOne", Status: "idle", Subagent: true, ParentID: "root", LastActiveAt: "2026-03-02T00:00:00Z"},
		{ID: "gc1", Name: "GrandChild", Status: "running", Subagent: true, ParentID: "c1", LastActiveAt: "2026-03-03T00:00:00Z"},
		{ID: "c2", Name: "ChildTwo", Status: "idle", Subagent: true, ParentID: "root", LastActiveAt: "2026-03-01T12:00:00Z"},
		{ID: "orphan", Name: "Orphan", Status: "idle", Subagent: true, ParentID: "missing", LastActiveAt: "2026-02-01T00:00:00Z"},
	}

	entries := m.agentListEntries()
	gotIDs := make([]string, 0, len(entries))
	for _, e := range entries {
		gotIDs = append(gotIDs, m.agents[e.index].ID)
	}
	wantIDs := []string{"root", "c1", "gc1", "c2", "orphan"}
	if strings.Join(gotIDs, ",") != strings.Join(wantIDs, ",") {
		t.Fatalf("tree order = %v, want %v", gotIDs, wantIDs)
	}

	view := xansi.Strip(m.agentListView())
	for _, want := range []string{"├─ ChildOne", "│  └─ GrandChild", "└─ ChildTwo", "↳ Orphan (missing)"} {
		if !strings.Contains(view, want) {
			t.Fatalf("missing %q in tree view:\n%s", want, view)
		}
	}
	if strings.Contains(view, "ChildOne (Root)") || strings.Contains(view, "GrandChild (ChildOne)") {
		t.Fatalf("nested rows should not repeat parent name:\n%s", view)
	}

	m.selectedAgent = 0
	var navOrder []string
	for range wantIDs {
		navOrder = append(navOrder, m.agents[m.selectedAgent].ID)
		m, _, _ = m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("j")})
	}
	if strings.Join(navOrder, ",") != strings.Join(wantIDs, ",") {
		t.Fatalf("j navigation order = %v, want %v", navOrder, wantIDs)
	}
}

func TestAgentListShowsTemplateAndModelAndDropsTemplateBoilerplate(t *testing.T) {
	m := testModel()
	m.width, m.height = 160, 24
	m.resize()
	m.agents = []agentSummary{
		{
			ID:           "lead",
			Name:         "spellcraft-orchestrator",
			Description:  "Primary orchestrator lane",
			Model:        "gemini-4-neon",
			Effort:       "high",
			Status:       "running",
			LastActiveAt: "2026-08-09T01:00:00Z",
		},
		{
			ID:                      "child-1",
			Name:                    "sorcerer-cdr-balance-implementer",
			Template:                "implementer",
			Description:             "Implements a scoped change and verifies it with tests.",
			DescriptionFromTemplate: true,
			Preview:                 "Updated CDR floor in SpellStats.cs",
			Model:                   "claude-opus-5-5",
			Effort:                  "high",
			Status:                  "running",
			Subagent:                true,
			ParentID:                "lead",
			LastActiveAt:            "2026-08-09T01:00:00Z",
		},
		{
			ID:                      "child-2",
			Name:                    "custom-reviewer",
			Template:                "researcher",
			Description:             "Audits loot drop edge cases",
			DescriptionFromTemplate: false,
			Preview:                 "Checking tables...",
			Model:                   "gemini-4-hydrogen",
			Status:                  "idle",
			Subagent:                true,
			ParentID:                "lead",
			LastActiveAt:            "2026-08-09T00:45:00Z",
		},
	}

	d := m.agentListData(time.Date(2026, 8, 9, 1, 0, 0, 0, time.UTC))
	rows := agentListRows(d)
	byID := map[string]agentRowData{}
	for _, row := range rows {
		byID[row.label] = row
	}

	child1 := byID["├─ sorcerer-cdr-balance-implementer"]
	if child1.template != "implementer" || child1.model != "claude-opus-5-5 · high" || child1.detail != "Updated CDR floor in SpellStats.cs" {
		t.Fatalf("child-1 row = %+v", child1)
	}
	child2 := byID["└─ custom-reviewer"]
	if child2.template != "researcher" || child2.model != "gemini-4-hydrogen" || child2.detail != "Audits loot drop edge cases" {
		t.Fatalf("child-2 row = %+v", child2)
	}

	view := xansi.Strip(m.agentListView())
	for _, want := range []string{"[implementer]", "[researcher]", "claude-opus-5-5 · high", "gemini-4-hydrogen", "Updated CDR floor in SpellStats.cs", "Audits loot drop edge cases"} {
		if !strings.Contains(view, want) {
			t.Fatalf("missing %q in agent list view:\n%s", want, view)
		}
	}
	if strings.Contains(view, "Implements a scoped change and verifies it with tests.") {
		t.Fatalf("template boilerplate should not repeat when DescriptionFromTemplate is true:\n%s", view)
	}

	// Columns align vertically across rows with wildly different label lengths.
	rendered := renderAgentList(d)
	var rowLines []string
	for _, line := range rendered {
		rowLines = append(rowLines, xansi.Strip(line))
	}
	if len(rowLines) != 3 {
		t.Fatalf("rendered rows = %d, want 3", len(rowLines))
	}
	modelCol := func(line, needle string) int {
		idx := strings.Index(line, needle)
		if idx < 0 {
			t.Fatalf("missing %q in row %q", needle, line)
		}
		return xansi.StringWidth(line[:idx])
	}
	leadModelCol := modelCol(rowLines[0], "gemini-4-neon · high")
	child1ModelCol := modelCol(rowLines[1], "claude-opus-5-5 · high")
	child2ModelCol := modelCol(rowLines[2], "gemini-4-hydrogen")
	if leadModelCol != child1ModelCol || child1ModelCol != child2ModelCol {
		t.Fatalf("model columns drifted out of line: lead=%d child1=%d child2=%d\n%s",
			leadModelCol, child1ModelCol, child2ModelCol, strings.Join(rowLines, "\n"))
	}
	child1TplCol := modelCol(rowLines[1], "[implementer]")
	child2TplCol := modelCol(rowLines[2], "[researcher]")
	if child1TplCol != child2TplCol {
		t.Fatalf("template columns drifted out of line: child1=%d child2=%d\n%s",
			child1TplCol, child2TplCol, strings.Join(rowLines, "\n"))
	}

	// Narrow terminals degrade optional metadata without overflowing or dropping activity.
	for _, width := range []int{24, 48, 80, 140} {
		for _, row := range rows {
			out := renderAgentRow(row, width)
			if got := lipgloss.Width(out); got > width {
				t.Fatalf("width %d: row rendered %d cols: %q", width, got, xansi.Strip(out))
			}
			if row.activity != "" && !stringsHasSuffix(xansi.Strip(out), row.activity) {
				t.Fatalf("width %d: lost activity anchor %q: %q", width, row.activity, xansi.Strip(out))
			}
		}
	}
}

func TestAgentListPreservesWorktreeAtNarrowWidths(t *testing.T) {
	row := agentRowData{
		label:    "feature-lane",
		status:   "idle",
		template: "implementer",
		model:    "claude-opus-5-5 · high",
		worktree: "feat/foo",
		activity: "2m",
	}

	// At 48 columns template+model+worktree cannot all fit; worktree must survive ahead of model.
	out48 := xansi.Strip(renderAgentRow(row, 48))
	if !strings.Contains(out48, "feat/foo") {
		t.Fatalf("width 48 dropped worktree label: %q", out48)
	}
	if got := lipgloss.Width(out48); got > 48 {
		t.Fatalf("width 48 overflowed: %d cols: %q", got, out48)
	}

	// Width <= 0 must not panic.
	_ = renderAgentRow(row, 0)
	_ = renderAgentRow(row, -5)
}
