package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func foldableModel(t *testing.T, messages []message) model {
	t.Helper()
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 24
	m.messages = messages
	m.resize()
	m.conversation.GotoBottom()
	return m
}

func clickCard(t *testing.T, m model, needle string) model {
	t.Helper()
	row, line := transcriptRowOf(t, m, needle)
	col := 2
	if idx := strings.Index(xansi.Strip(line), strings.TrimSpace(needle)); idx >= 0 {
		col = idx + 1
	}
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	return next.(model)
}

func TestClickExpandsAndCollapsesToolCard(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "You", body: "run it"},
		{role: "ToolSuccess", toolName: "elixir_repl", toolID: "call-1", toolDescription: "Reading the file", code: "File.read!(path)"},
	})
	key := toolKey(m.messages[1], 1)
	if m.toolCallExpanded(m.messages[1], 1) {
		t.Fatal("settled tool should start collapsed")
	}
	if view := xansi.Strip(m.View()); !strings.Contains(view, foldCollapsedGlyph+" ✓") {
		t.Fatalf("collapsed card should show the gutter chevron:\n%s", view)
	}

	expanded := clickCard(t, m, "Reading the file")
	if !expanded.expandedTools[key] {
		t.Fatalf("click should expand the tool card; status=%q view=%q", expanded.status, xansi.Strip(expanded.View()))
	}
	view := xansi.Strip(expanded.View())
	if !strings.Contains(view, "File.read!(path)") {
		t.Fatalf("expanded card should show the script:\n%s", view)
	}
	if !strings.Contains(view, foldExpandedGlyph+" ✓") {
		t.Fatalf("expanded card should flip the gutter chevron:\n%s", view)
	}

	collapsed := clickCard(t, expanded, "Reading the file")
	if collapsed.expandedTools[key] {
		t.Fatal("second click on the header should collapse the tool card")
	}
}

func TestClickExpandsOnlyTheClickedEnvelope(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "Peer", body: "[from: agent-a]\n\nfirst body"},
		{role: "Peer", body: "[from: agent-b]\n\nsecond body"},
	})
	first := peerMessageKey(m.messages[0])
	second := peerMessageKey(m.messages[1])
	if first == "" || second == "" {
		t.Fatalf("expected fold keys, got %q %q", first, second)
	}

	next := clickCard(t, m, "agent-a")
	if !next.expandedPeers[first] {
		t.Fatalf("clicked envelope should expand; status=%q keys=%v", next.status, next.expandedPeers)
	}
	if next.expandedPeers[second] {
		t.Fatal("the other envelope must stay collapsed")
	}
	if !strings.Contains(xansi.Strip(next.View()), "first body") {
		t.Fatalf("expanded envelope should show its body:\n%s", xansi.Strip(next.View()))
	}
	if strings.Contains(xansi.Strip(next.View()), "second body") {
		t.Fatal("uncicked envelope body leaked into the view")
	}
}

func TestClickOnProseDoesNotToggleFolds(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "You", body: "plain user prose"},
		{role: "Brood", body: "plain assistant prose"},
		{role: "ToolSuccess", toolName: "elixir_repl", toolID: "call-1", code: "1 + 1"},
	})
	next := clickCard(t, m, "plain user prose")
	if len(next.expandedTools) != 0 || len(next.expandedPeers) != 0 {
		t.Fatalf("prose click toggled a fold: tools=%v peers=%v", next.expandedTools, next.expandedPeers)
	}
	if next.selectedText() != "" {
		t.Fatalf("a click on prose should not create a selection: %q", next.selectedText())
	}
}

func TestDragStillSelectsInsteadOfToggling(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "Brood", body: "alpha bravo charlie"},
		{role: "ToolSuccess", toolName: "elixir_repl", toolID: "call-1", code: "1 + 1"},
	})
	row, line := transcriptRowOf(t, m, "alpha bravo")
	start := strings.Index(xansi.Strip(line), "alpha")
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: start + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionMotion, Button: tea.MouseButtonLeft, X: start + 10 + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: start + 10 + framePadX, Y: row})
	m = next.(model)
	if m.expandedTools[toolKey(m.messages[1], 1)] {
		t.Fatal("a drag must not expand a tool card")
	}
	if m.selectedText() == "" {
		t.Fatal("a drag should still select transcript text")
	}
}

func TestClickExpandKeepsHeaderOnSameRow(t *testing.T) {
	filler := strings.Repeat("line of history\n", 60)
	m := foldableModel(t, []message{
		{role: "Brood", body: filler + "keep me here"},
		{role: "ToolSuccess", toolID: "call-1", toolDescription: "Inspecting workspace", code: "alpha = 1\nbeta = 2\ngamma = 3"},
		{role: "Brood", body: strings.Repeat("tail after the tool\n", 20)},
	})
	if m.conversation.YOffset == 0 {
		t.Fatal("precondition: transcript must overflow so the camera can hold still")
	}
	beforeRow, _ := transcriptRowOf(t, m, "Inspecting workspace")
	offset := m.conversation.YOffset
	next := clickCard(t, m, "Inspecting workspace")
	afterRow, _ := transcriptRowOf(t, next, "Inspecting workspace")
	if afterRow != beforeRow {
		t.Fatalf("header jumped from screen row %d to %d (offset %d -> %d)", beforeRow, afterRow, offset, next.conversation.YOffset)
	}
	if next.focusedTool != "" {
		t.Fatalf("a click must not paint the tab caret, focused=%q", next.focusedTool)
	}
}

func TestClickExpandsToolCardToShowTheREPLAndDiff(t *testing.T) {
	m := foldableModel(t, []message{{
		role:            "ToolSuccess",
		toolName:        "elixir_repl",
		toolID:          "call-1",
		toolDescription: "Updating project files",
		code:            "File.write!(path, contents)",
		filesChanged:    1,
		linesChanged:    1,
		diff:            encodeDiffFiles([]diffFileEntry{{Path: "app.ex", Status: "modified", Added: 1, Removed: 0, Patch: "diff --git a/app.ex b/app.ex\n--- a/app.ex\n+++ b/app.ex\n@@ -1,0 +1,1 @@\n+def hello, do: :world\n"}}),
	}})
	plain := xansi.Strip(m.View())
	if strings.Contains(plain, "def hello") {
		t.Fatalf("collapsed card should hide the code change:\n%s", plain)
	}
	if !strings.Contains(plain, "+1 −0") {
		t.Fatalf("collapsed card should keep the stats annotation:\n%s", plain)
	}

	expanded := clickCard(t, m, "Updating project files")
	view := xansi.Strip(expanded.View())
	if !expanded.expandedTools[toolKey(expanded.messages[0], 0)] {
		t.Fatalf("click should expand the tool card; status=%q view=%q", expanded.status, view)
	}
	if strings.Contains(view, "File.write!(path, contents)") {
		t.Fatalf("expanded ToolSuccess card with diff should omit the raw REPL script:\n%s", view)
	}
	if !strings.Contains(view, "app.ex") || !strings.Contains(view, "+def hello, do: :world") {
		t.Fatalf("expanded card should show the folded code change:\n%s", view)
	}
}

// Stacked activity rows used to double-count the joining newline, so a
// click on the third tool landed on the second and expanding one card
// made later clicks walk into the REPL body as if it were more tools.
func TestClickTargetsTheNthStackedToolCard(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "ToolSuccess", toolID: "one", toolDescription: "First lookup", code: "alpha = 1"},
		{role: "ToolSuccess", toolID: "two", toolDescription: "Second lookup", code: "beta = 2"},
		{role: "ToolSuccess", toolID: "three", toolDescription: "Third lookup", code: "gamma = 3"},
	})

	next := clickCard(t, m, "Third lookup")
	if !next.expandedTools["three"] {
		t.Fatalf("click on the third header should expand that card; tools=%v status=%q", next.expandedTools, next.status)
	}
	if next.expandedTools["one"] || next.expandedTools["two"] {
		t.Fatalf("earlier cards must stay collapsed: %#v", next.expandedTools)
	}
	view := xansi.Strip(next.View())
	if !strings.Contains(view, "gamma = 3") {
		t.Fatalf("third script should be visible:\n%s", view)
	}
	if strings.Contains(view, "alpha = 1") && strings.Count(view, "alpha = 1") > 1 {
		t.Fatalf("first script leaked open:\n%s", view)
	}
}

func TestClickOnExpandedScriptDoesNotToggleATool(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "ToolSuccess", toolID: "one", toolDescription: "Inspecting workspace", code: "alpha = 1\nbeta = 2\ngamma = 3"},
		{role: "ToolSuccess", toolID: "two", toolDescription: "Writing output", code: "File.write!(path, body)"},
	})
	expanded := clickCard(t, m, "Inspecting workspace")
	if !expanded.expandedTools["one"] {
		t.Fatal("precondition: first card should be open")
	}

	// The script body is the card's view. A click there must not collapse
	// this card or expand the next one — that was the "everything else
	// opens" bug when hit-testing walked rendered lines as more tools.
	next := clickCard(t, expanded, "beta = 2")
	if !next.expandedTools["one"] {
		t.Fatal("clicking the REPL body must not collapse the open card")
	}
	if next.expandedTools["two"] {
		t.Fatal("clicking the REPL body must not expand another tool")
	}
}

func clickColumn(t *testing.T, m model, needle string, col int) model {
	t.Helper()
	row, _ := transcriptRowOf(t, m, needle)
	next, _ := m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	m = next.(model)
	next, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: col + framePadX, Y: row})
	return next.(model)
}

func TestExpandedCardDrawsACollapseRailWithoutAModelName(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "ToolSuccess", toolID: "call-1", toolDescription: "Inspecting workspace", code: "alpha = 1\nbeta = 2"},
	})
	m.provider, m.model = "xai", "grok-4.6"
	expanded := clickCard(t, m, "Inspecting workspace")
	plain := xansi.Strip(expanded.View())
	if !strings.Contains(plain, foldRailGlyph) {
		t.Fatalf("expanded card should draw the left-edge rail:\n%s", plain)
	}
	// The rail is fold chrome. The session model belongs on the composer,
	// not next to the chevron or the rail.
	header := ""
	for _, line := range strings.Split(plain, "\n") {
		if strings.Contains(line, "Inspecting workspace") || strings.Contains(line, "alpha = 1") || strings.Contains(line, "beta = 2") {
			header += line + "\n"
		}
	}
	if strings.Contains(header, "grok-4.6") || strings.Contains(header, "xai") {
		t.Fatalf("fold chrome leaked the model name:\n%s", header)
	}
}

func TestClickOnExpandedRailCollapsesTheCard(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "ToolSuccess", toolID: "one", toolDescription: "Inspecting workspace", code: "alpha = 1\nbeta = 2\ngamma = 3"},
		{role: "ToolSuccess", toolID: "two", toolDescription: "Writing output", code: "File.write!(path, body)"},
	})
	expanded := clickCard(t, m, "Inspecting workspace")
	if !expanded.expandedTools["one"] {
		t.Fatal("precondition: first card should be open")
	}

	next := clickColumn(t, expanded, "beta = 2", 0)
	if next.expandedTools["one"] {
		t.Fatal("clicking the left rail must collapse the open card")
	}
	if next.expandedTools["two"] {
		t.Fatal("clicking the rail must not expand another tool")
	}
}

func TestClickOnExpandedEnvelopeRailCollapsesIt(t *testing.T) {
	m := foldableModel(t, []message{
		{role: "Peer", body: "[from: agent-a]\n\nfirst body line\nsecond body line"},
	})
	key := peerMessageKey(m.messages[0])
	expanded := clickCard(t, m, "agent-a")
	if !expanded.expandedPeers[key] {
		t.Fatal("precondition: envelope should be open")
	}
	if !strings.Contains(xansi.Strip(expanded.View()), foldRailGlyph) {
		t.Fatalf("expanded envelope missing rail:\n%s", xansi.Strip(expanded.View()))
	}

	next := clickColumn(t, expanded, "first body line", 0)
	if next.expandedPeers[key] {
		t.Fatal("clicking the envelope rail must collapse it")
	}
}

func TestCollapseRestoresScrollFromWhenExpanded(t *testing.T) {
	script := strings.Repeat("body line of the script\n", 30)
	m := foldableModel(t, []message{
		{role: "Brood", body: strings.Repeat("line of history\n", 40) + "keep me here"},
		{role: "ToolSuccess", toolID: "call-1", toolDescription: "Inspecting workspace", code: script},
		{role: "Brood", body: strings.Repeat("tail after the tool\n", 20)},
	})
	if m.conversation.YOffset == 0 {
		t.Fatal("precondition: transcript must overflow so the camera can move")
	}

	expanded := clickCard(t, m, "Inspecting workspace")
	if !expanded.expandedTools["call-1"] {
		t.Fatal("precondition: card should be open")
	}
	saved := expanded.conversation.YOffset

	// Scroll into the expanded body so the header is no longer the click
	// target. Collapse from the rail should jump back to `saved`.
	expanded.conversation.SetYOffset(expanded.conversation.YOffset + 12)
	if expanded.conversation.YOffset == saved {
		t.Fatal("precondition: camera should have moved after expand")
	}

	next := clickColumn(t, expanded, "body line of the script", 0)
	if next.expandedTools["call-1"] {
		t.Fatal("rail click should collapse the card")
	}
	if next.conversation.YOffset != saved {
		t.Fatalf("collapse should restore expand-time scroll %d, got %d", saved, next.conversation.YOffset)
	}
}

func TestClickExpandBottomToolCardKeepsExpandedContentVisible(t *testing.T) {
	filler := strings.Repeat("line of history\n", 50)
	m := foldableModel(t, []message{
		{role: "Brood", body: filler + "bottom history"},
		{role: "ToolSuccess", toolID: "call-bottom", toolDescription: "Running check", code: "line1\nline2\nline3\nline4"},
	})
	if !m.pinnedToBottom {
		t.Fatal("precondition: model must start pinned at the bottom")
	}

	expanded := clickCard(t, m, "Running check")
	if !expanded.expandedTools["call-bottom"] {
		t.Fatal("precondition: bottom card should be expanded")
	}
	if !expanded.pinnedToBottom {
		t.Fatalf("expanding a bottom tool card that fits in viewport should keep pinnedToBottom=true (offset=%d)", expanded.conversation.YOffset)
	}
	if !strings.Contains(xansi.Strip(expanded.conversation.View()), "line4") {
		t.Fatalf("expanded bottom tool card body missing from viewport:\n%s", xansi.Strip(expanded.conversation.View()))
	}

	// When the expanded card is taller than the viewport, its header stays visible at the top.
	tall := foldableModel(t, []message{
		{role: "Brood", body: filler + "bottom history"},
		{role: "ToolSuccess", toolID: "call-tall", toolDescription: "Tall output", code: strings.Repeat("tall body row\n", 60)},
	})
	expandedTall := clickCard(t, tall, "Tall output")
	if !strings.Contains(xansi.Strip(expandedTall.conversation.View()), "Tall output") {
		t.Fatalf("header of tall expanded bottom card scrolled off the top:\n%s", xansi.Strip(expandedTall.conversation.View()))
	}
}

func TestClickExpandsAndCollapsesCompactionSummary(t *testing.T) {
	m := foldableModel(t, fromAPI([]apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\n### Goal\nShip clean compaction\n\n### Next action\nVerify tests"},
		{Role: "system", Kind: "compaction", Text: "✂ Context compacted · 90% → 10% · summarized 12 messages"},
		{Role: "user", Text: "looks good"},
	}))
	if view := xansi.Strip(m.View()); strings.Contains(view, "Ship clean compaction") {
		t.Fatalf("compaction summary must start collapsed:\n%s", view)
	}

	expanded := clickCard(t, m, "Context compacted")
	view := xansi.Strip(expanded.View())
	if !strings.Contains(view, "▾ Context compacted · 90% → 10% · summarized 12 messages") || !strings.Contains(view, "Ship clean compaction") {
		t.Fatalf("clicking compaction row did not expand summary:\n%s", view)
	}

	// Clicking the left collapse rail on a body line collapses it back.
	row, _ := transcriptRowOf(t, expanded, "Ship clean compaction")
	next, _ := expanded.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, X: 2 + framePadX, Y: row})
	expanded = next.(model)
	next, _ = expanded.Update(tea.MouseMsg{Action: tea.MouseActionRelease, Button: tea.MouseButtonLeft, X: 2 + framePadX, Y: row})
	collapsed := next.(model)
	if strings.Contains(xansi.Strip(collapsed.View()), "Ship clean compaction") {
		t.Fatalf("clicking left collapse rail did not collapse compaction summary:\n%s", xansi.Strip(collapsed.View()))
	}

	// A standalone summary row without a paired compaction marker still folds cleanly.
	standalone := foldableModel(t, fromAPI([]apiMessage{
		{Role: "user", Kind: "summary", Text: "## Compacted conversation summary\n\nLegacy summary detail"},
	}))
	if view := xansi.Strip(standalone.View()); !strings.Contains(view, "▸ Context compacted") || strings.Contains(view, "Legacy summary detail") {
		t.Fatalf("standalone summary did not fold cleanly:\n%s", view)
	}
	standaloneExpanded := clickCard(t, standalone, "Context compacted")
	if !strings.Contains(xansi.Strip(standaloneExpanded.View()), "Legacy summary detail") {
		t.Fatalf("clicking standalone summary did not expand body:\n%s", xansi.Strip(standaloneExpanded.View()))
	}
}
