package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

// modifiedPatch is a realistic "+++ "-terminated unified patch for app.ex.
const modifiedPatch = "diff --git a/app.ex b/app.ex\n" +
	"index 111..222 100644\n" +
	"--- a/app.ex\n" +
	"+++ b/app.ex\n" +
	"@@ -1,3 +1,4 @@\n" +
	" defmodule App do\n" +
	"-  def old, do: 1\n" +
	"+  def hello, do: :world\n" +
	"+  def hi, do: 2\n" +
	" end\n"

func TestDiffViewRendersHeaderSummaryAndHunks(t *testing.T) {
	files := []diffFileEntry{{
		Path: "app.ex", Status: "modified", Added: 2, Removed: 1, Patch: modifiedPatch,
	}}
	rows := xansi.Strip(renderDiffView(deriveDiffView(files), 80))
	for _, want := range []string{
		// Header summary carries the counts the bare annotation used to show.
		"+2 −1",
		"  app.ex · +2 −1",
		"   @@ -1,3 +1,4 @@",
		"   defmodule App do",
		"  -  def old, do: 1",
		"  +  def hello, do: :world",
		"  +  def hi, do: 2",
	} {
		if !strings.Contains(rows, want) {
			t.Fatalf("diff rows missing %q:\n%s", want, rows)
		}
	}
}

// forceDiffColorProfile pins the color profile for a test: lipgloss strips all
// styling when it cannot detect a terminal, which would make every assertion
// about diff coloring vacuously pass.
func forceDiffColorProfile(t *testing.T) {
	t.Helper()
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	t.Cleanup(func() { lipgloss.SetColorProfile(restore) })
}

// diffRowFor finds the rendered row whose visible text contains want.
func diffRowFor(t *testing.T, out, want string) string {
	t.Helper()
	for _, row := range strings.Split(out, "\n") {
		if strings.Contains(xansi.Strip(row), want) {
			return row
		}
	}
	t.Fatalf("no rendered row contains %q in:\n%s", want, out)
	return ""
}

func bgSequence(color string) string { return "48;5;" + color }

func TestDiffViewPaintsAddedAndRemovedLineBands(t *testing.T) {
	forceDiffColorProfile(t)
	const width = 48
	files := []diffFileEntry{{
		Path: "app.ex", Status: "modified", Added: 2, Removed: 1, Patch: modifiedPatch,
	}}
	out := renderDiffView(deriveDiffView(files), width)

	added := diffRowFor(t, out, "+  def hello, do: :world")
	if !strings.Contains(added, bgSequence(diffAddedBg)) {
		t.Fatalf("added row carries no green background: %q", added)
	}
	removed := diffRowFor(t, out, "-  def old, do: 1")
	if !strings.Contains(removed, bgSequence(diffRemovedBg)) {
		t.Fatalf("removed row carries no red background: %q", removed)
	}
	if strings.Contains(added, bgSequence(diffRemovedBg)) || strings.Contains(removed, bgSequence(diffAddedBg)) {
		t.Fatalf("added and removed bands crossed:\nadded=%q\nremoved=%q", added, removed)
	}
	// The bands run to the edge of the block, otherwise they read as ragged
	// highlights rather than as rows.
	for label, row := range map[string]string{"added": added, "removed": removed} {
		if got := xansi.StringWidth(xansi.Strip(row)); got != width {
			t.Fatalf("%s band width = %d, want %d: %q", label, got, width, row)
		}
	}
	// Context stays unpainted so the changed rows keep their contrast.
	context := diffRowFor(t, out, "defmodule App do")
	if strings.Contains(context, bgSequence(diffAddedBg)) || strings.Contains(context, bgSequence(diffRemovedBg)) {
		t.Fatalf("context row picked up a diff band: %q", context)
	}
	// Hunk headers stay visually distinct from both bands and from context.
	hunk := diffRowFor(t, out, "@@ -1,3 +1,4 @@")
	if strings.Contains(hunk, bgSequence(diffAddedBg)) || strings.Contains(hunk, bgSequence(diffRemovedBg)) {
		t.Fatalf("hunk header wears a change band: %q", hunk)
	}
	if !strings.Contains(hunk, "48;5;") {
		t.Fatalf("hunk header has no distinguishing background: %q", hunk)
	}
	// The per-file header keeps its foreground-only counts: no band there.
	header := diffRowFor(t, out, "app.ex · +2 −1")
	if strings.Contains(header, "48;5;") {
		t.Fatalf("file header picked up a background band: %q", header)
	}
}

func TestDiffViewWordWrapsLongHunkLines(t *testing.T) {
	line := "alpha beta gamma delta epsilon zeta"
	files := []diffFileEntry{{
		Path: "app.ex", Status: "modified", Added: 1,
		Patch: "diff --git a/app.ex b/app.ex\n--- a/app.ex\n+++ b/app.ex\n@@ -1 +1 @@\n+" + line + "\n",
	}}

	const width = 18
	rows := strings.Split(xansi.Strip(renderDiffView(deriveDiffView(files), width)), "\n")
	var wrapped []string
	collecting := false
	for _, row := range rows {
		if strings.Contains(row, "+alpha") {
			collecting = true
		}
		if collecting {
			wrapped = append(wrapped, strings.TrimSpace(row))
		}
	}
	if len(wrapped) < 3 {
		t.Fatalf("long added line rendered as %d row(s), want at least 3: %q", len(wrapped), rows)
	}
	for _, row := range rows {
		if got := xansi.StringWidth(row); got > width {
			t.Fatalf("wrapped row width = %d, want <= %d: %q", got, width, row)
		}
	}
	wrapped[0] = strings.TrimPrefix(wrapped[0], "+")
	if got := strings.Join(wrapped, " "); got != line {
		t.Fatalf("wrapped line = %q, want %q", got, line)
	}
}

func TestDiffViewBandsSurviveCroppedAndNarrowRows(t *testing.T) {
	forceDiffColorProfile(t)
	long := "diff --git a/app.ex b/app.ex\n--- a/app.ex\n+++ b/app.ex\n@@ -1,2 +1,2 @@\n" +
		"-" + strings.Repeat("old ", 60) + "\n" +
		"+" + strings.Repeat("new ", 60) + "\n"
	files := []diffFileEntry{{Path: "app.ex", Status: "modified", Added: 1, Removed: 1, Patch: long}}
	for _, width := range []int{2, 8, 24, 40} {
		out := renderDiffView(deriveDiffView(files), width)
		for _, row := range strings.Split(out, "\n") {
			if got := xansi.StringWidth(xansi.Strip(row)); got > width {
				t.Fatalf("width %d: row width %d: %q", width, got, row)
			}
			if strings.Contains(row, "\x1b[") && !strings.HasSuffix(row, "\x1b[0m") {
				t.Fatalf("width %d: styled row leaks its escape state: %q", width, row)
			}
		}
		if width >= 8 {
			// A cropped band still paints the whole visible row.
			added := diffRowFor(t, out, "new")
			if !strings.Contains(added, bgSequence(diffAddedBg)) {
				t.Fatalf("width %d: cropped added row lost its band: %q", width, added)
			}
			if got := xansi.StringWidth(xansi.Strip(added)); got != width {
				t.Fatalf("width %d: cropped band width = %d: %q", width, got, added)
			}
		}
	}
}

// The bands must survive the whole path a real diff takes: protocol event →
// transcript message → conversation viewport, which re-wraps and clips rows.
func TestTranscriptViewportKeepsDiffBands(t *testing.T) {
	forceDiffColorProfile(t)
	m := testModel()
	m.width, m.height = 60, 24
	m.resize()
	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "c1", Code: "1 + 1"})
	m.applyProtocol(protocolMessage{
		Type: "event", Event: "tool.completed", Tool: "elixir_repl", CallID: "c1",
		Code: "1 + 1", Status: "success", Output: "2", FilesChanged: 1, LinesChanged: 3,
		Diff: []diffFileEntry{{Path: "app.ex", Status: "modified", Added: 2, Removed: 1, Patch: modifiedPatch}},
	})
	m.expandedTools = map[string]bool{"c1": true}
	m.renderedMessages = nil
	m.refreshConversation()
	view := m.conversation.View()
	added := diffRowFor(t, view, "+  def hello, do: :world")
	if !strings.Contains(added, bgSequence(diffAddedBg)) {
		t.Fatalf("added band lost between the event and the viewport: %q", added)
	}
	removed := diffRowFor(t, view, "-  def old, do: 1")
	if !strings.Contains(removed, bgSequence(diffRemovedBg)) {
		t.Fatalf("removed band lost between the event and the viewport: %q", removed)
	}
	for _, row := range []string{added, removed} {
		if got := xansi.StringWidth(xansi.Strip(row)); got != m.contentWidth() {
			t.Fatalf("band row width = %d, want the viewport width %d: %q", got, m.contentWidth(), row)
		}
	}
}

func TestDiffViewExpandsTabsInsideBands(t *testing.T) {
	patch := "diff --git a/main.go b/main.go\n--- a/main.go\n+++ b/main.go\n@@ -1,1 +1,1 @@\n" +
		"+\tif err != nil {\n"
	files := []diffFileEntry{{Path: "main.go", Status: "modified", Added: 1, Patch: patch}}
	rows := xansi.Strip(renderDiffView(deriveDiffView(files), 80))
	if strings.Contains(rows, "\t") {
		t.Fatalf("tab survived into a banded row (it would render unpainted):\n%q", rows)
	}
	if !strings.Contains(rows, "+    if err != nil {") {
		t.Fatalf("tab-indented added line not expanded:\n%s", rows)
	}
}

func TestDiffViewStatusLabelsAndServerTruncation(t *testing.T) {
	files := []diffFileEntry{
		{Path: "new.ex", Status: "added", Added: 3, Removed: 0, Patch: "--- /dev/null\n+++ b/new.ex\n@@ -0,0 +1,3 @@\n+one\n+two\n+three\n"},
		{Path: "old.ex", Status: "deleted", Added: 0, Removed: 2, Patch: "--- a/old.ex\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-one\n-two\n"},
		{Path: "moved.ex", Status: "renamed", Added: 0, Removed: 0, Patch: "similarity index 100%\nrename from a.ex\nrename to moved.ex\n"},
		{Path: "logo.bin", Status: "binary", Added: 0, Removed: 0, Patch: "Binary files /dev/null and b/logo.bin differ\n"},
		{Path: "big.ex", Status: "modified", Added: 5, Removed: 0, Patch: "--- a/big.ex\n+++ b/big.ex\n@@ -1 +1,6 @@\n+line\n", Truncated: true},
	}
	rows := xansi.Strip(renderDiffView(deriveDiffView(files), 80))
	for _, want := range []string{
		"new.ex (added) · +3 −0",
		"old.ex (deleted) · +0 −2",
		"moved.ex (renamed) · +0 −0",
		"logo.bin (binary)",
		"big.ex · +5 −0 · (truncated)",
	} {
		if !strings.Contains(rows, want) {
			t.Fatalf("diff header missing %q:\n%s", want, rows)
		}
	}
	// Binary blocks carry no hunk body and no +/- counts.
	if strings.Contains(rows, "logo.bin (binary) · +") {
		t.Fatalf("binary header leaked counts:\n%s", rows)
	}
	if strings.Contains(rows, "Binary files") || strings.Contains(rows, "rename from") {
		t.Fatalf("scaffolding leaked into hunk rows:\n%s", rows)
	}
}

func TestDiffViewBudgetCroppingAddsMoreLinesMarker(t *testing.T) {
	patch := headerPatch(250)
	files := []diffFileEntry{{Path: "big.ex", Status: "added", Added: 250, Removed: 0, Patch: patch}}
	d := deriveDiffView(files)
	if got := d.files[0].cropLines; got != 51 {
		t.Fatalf("cropLines = %d, want 51 (200 lines + hunk header budgeted)", got)
	}
	rows := xansi.Strip(renderDiffView(d, 80))
	if !strings.Contains(rows, "+51 more lines") {
		t.Fatalf("per-file crop marker missing:\n%s", rows)
	}
	if strings.Contains(rows, "+line 249") {
		t.Fatalf("cropped hunk line leaked:\n%s", rows)
	}
}

func TestDiffViewTotalBudgetSkipsWholeFiles(t *testing.T) {
	files := make([]diffFileEntry, 0, 12)
	for index := 0; index < 12; index++ {
		files = append(files, diffFileEntry{
			Path: fmt.Sprintf("file_%d.ex", index), Status: "added", Added: 250, Removed: 0,
			Patch: headerPatch(250),
		})
	}
	d := deriveDiffView(files)
	if d.moreTotal != 502 {
		t.Fatalf("moreTotal = %d, want 502 (12 files x 251 rows minus 10 x 200 shown)", d.moreTotal)
	}
	rows := xansi.Strip(renderDiffView(d, 80))
	if !strings.Contains(rows, "+502 more lines") {
		t.Fatalf("total crop marker missing:\n%s", rows)
	}
	if !strings.Contains(rows, "file_11.ex (added) · +250 −0") {
		t.Fatalf("skipped file header missing:\n%s", rows)
	}
}

func TestDiffViewNarrowWidthsTruncateEveryRow(t *testing.T) {
	files := []diffFileEntry{{
		Path: "a/very/long/path/that/does/not/fit.ex", Status: "modified", Added: 2, Removed: 1,
		Patch: modifiedPatch,
	}}
	for _, width := range []int{8, 12, 24} {
		out := renderDiffView(deriveDiffView(files), width)
		for _, line := range strings.Split(out, "\n") {
			if got := xansi.StringWidth(xansi.Strip(line)); got > width {
				t.Fatalf("width %d: row width %d: %q", width, got, line)
			}
		}
	}
}

func TestDiffFilesEncodeDecodeRoundTrip(t *testing.T) {
	if got := encodeDiffFiles(nil); got != "" {
		t.Fatalf("empty encoding = %q, want \"\"", got)
	}
	if decodeDiffFiles("") != nil {
		t.Fatal("empty decoding should be nil")
	}
	files := []diffFileEntry{
		{Path: "a.ex", Status: "modified", Added: 1, Removed: 2, Patch: "p\nq", Truncated: true},
		{Path: "b.bin", Status: "binary"},
	}
	encoded := encodeDiffFiles(files)
	decoded := decodeDiffFiles(encoded)
	if len(decoded) != 2 || decoded[0].Path != "a.ex" || !decoded[0].Truncated || decoded[0].Patch != "p\nq" {
		t.Fatalf("round trip = %#v", decoded)
	}
	// The encoding is canonical: identical payloads compare equal as strings,
	// which is exactly what the render memo relies on.
	if encodeDiffFiles(decoded) != encoded {
		t.Fatalf("re-encoding drifted: %q vs %q", encodeDiffFiles(decoded), encoded)
	}
	if decodeDiffFiles("not json") != nil {
		t.Fatal("malformed payload should decode to nil")
	}
}

func TestDiffDecodesFromToolCompletedJSON(t *testing.T) {
	line := `{"type":"event","event":"tool.completed","agent_id":"a","tool":"elixir_repl","call_id":"c","code":"1 + 1","status":"success","output":"2","files_changed":1,"lines_changed":1,"diff":[{"path":"app.ex","status":"modified","added":1,"removed":0,"patch":"+l","truncated":false}]}`
	var msg protocolMessage
	if err := json.Unmarshal([]byte(line), &msg); err != nil {
		t.Fatal(err)
	}
	if len(msg.Diff) != 1 || msg.Diff[0].Path != "app.ex" || msg.Diff[0].Added != 1 {
		t.Fatalf("decoded diff = %#v", msg.Diff)
	}
}

func TestToolCallWithDiffPayloadRendersDiffBlock(t *testing.T) {
	entry := message{
		role:            "ToolSuccess",
		toolName:        "elixir_repl",
		toolDescription: "Updating project files",
		code:            "File.write!(path, contents)",
		filesChanged:    1,
		linesChanged:    1,
		diff:            encodeDiffFiles([]diffFileEntry{{Path: "app.ex", Status: "modified", Added: 1, Removed: 0, Patch: modifiedPatch}}),
	}
	collapsed := xansi.Strip(renderToolCall(entry, 80, false))
	if !strings.Contains(collapsed, "✓ Updating project files") || !strings.Contains(collapsed, "+1 −0") {
		t.Fatalf("collapsed tool row should stay one line with stats: %q", collapsed)
	}
	if strings.Contains(collapsed, "app.ex · +1 −0") || strings.Contains(collapsed, "+  def hello") {
		t.Fatalf("collapsed tool row leaked the diff block: %q", collapsed)
	}
	row := xansi.Strip(renderToolCall(entry, 80, true))
	for _, want := range []string{
		"✓ Updating project files",
		"app.ex · +1 −0",
		"+  def hello, do: :world",
	} {
		if !strings.Contains(row, want) {
			t.Fatalf("expanded tool row missing %q:\n%s", want, row)
		}
	}
	if strings.Contains(row, "File.write!(path, contents)") {
		t.Fatalf("expanded ToolSuccess with diff should omit raw Elixir script:\n%s", row)
	}
	if strings.Contains(row, "· 1 file, 1 line ·") {
		t.Fatalf("inline stats annotation still rendered once the diff is open: %q", row)
	}
}

func TestCollapsedToolStatsUsePorcelainColors(t *testing.T) {
	forceDiffColorProfile(t)
	row := renderToolCall(message{
		role:            "ToolSuccess",
		toolDescription: "Updating project files",
		code:            "File.write!(path, contents)",
		filesChanged:    1,
		linesChanged:    3,
		diff: encodeDiffFiles([]diffFileEntry{{
			Path: "app.ex", Status: "modified", Added: 2, Removed: 1, Patch: modifiedPatch,
		}}),
	}, 80, false)
	plain := xansi.Strip(row)
	if !strings.Contains(plain, "+2 −1") {
		t.Fatalf("collapsed row missing porcelain stats: %q", plain)
	}
	if !strings.Contains(row, "38;5;"+successColor) {
		t.Fatalf("+added is not success green: %q", row)
	}
	if !strings.Contains(row, "38;5;203") {
		t.Fatalf("−removed is not rose red: %q", row)
	}
}

func TestToolCallWithoutDiffPayloadRendersExactlyAsToday(t *testing.T) {
	row := xansi.Strip(renderToolCall(message{
		role:            "ToolSuccess",
		toolName:        "elixir_repl",
		toolDescription: "Updating project files",
		code:            "File.write!(path, contents)",
		filesChanged:    2,
		linesChanged:    17,
	}, 80, false))

	if row != "✓ Updating project files · 2 files, 17 lines" {
		t.Fatalf("tool row = %q, want description + stats without noisy code preview", row)
	}
}

func TestToolCompletedEventCarriesDiffIntoTheTranscript(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()

	m.applyProtocol(protocolMessage{Type: "event", Event: "tool.started", Tool: "elixir_repl", CallID: "call-1", Code: "1 + 1"})
	m.applyProtocol(protocolMessage{
		Type: "event", Event: "tool.completed", Tool: "elixir_repl", CallID: "call-1",
		Code: "1 + 1", Status: "success", Output: "2", FilesChanged: 1, LinesChanged: 1,
		Diff: []diffFileEntry{{Path: "app.ex", Status: "modified", Added: 1, Removed: 0, Patch: modifiedPatch}},
	})

	if got := m.messages[0].diff; got == "" {
		t.Fatal("completed tool lost its diff payload")
	}
	content := xansi.Strip(m.conversation.View())
	if !strings.Contains(content, "+1 −0") {
		t.Fatalf("collapsed transcript should keep the stats annotation:\n%s", content)
	}
	if strings.Contains(content, "app.ex · +1 −0") || strings.Contains(content, "+  def hello") {
		t.Fatalf("collapsed transcript leaked the diff block:\n%s", content)
	}
	m.expandedTools = map[string]bool{"call-1": true}
	m.renderedMessages = nil
	m.refreshConversation()
	content = xansi.Strip(m.conversation.View())
	for _, want := range []string{"app.ex · +1 −0", "+  def hello, do: :world"} {
		if !strings.Contains(content, want) {
			t.Fatalf("expanded transcript missing %q:\n%s", want, content)
		}
	}
}

func TestConversationSnapshotDiffRendersAfterReload(t *testing.T) {
	incoming := fromAPI([]apiMessage{{
		Role: "tool", Tool: "elixir_repl", CallID: "call-1", Code: "File.write!(path, contents)",
		Status: "success", Output: "ok", FilesChanged: 1, LinesChanged: 1,
		Diff: []diffFileEntry{{Path: "app.ex", Status: "modified", Added: 1, Removed: 0, Patch: modifiedPatch}},
	}})
	if len(incoming) != 1 {
		t.Fatalf("fromAPI = %#v", incoming)
	}
	collapsed := xansi.Strip(renderToolCall(incoming[0], 80, false))
	if strings.Contains(collapsed, "app.ex · +1 −0") {
		t.Fatalf("snapshot tool should stay collapsed: %q", collapsed)
	}
	row := xansi.Strip(renderToolCall(incoming[0], 80, true))
	if !strings.Contains(row, "app.ex · +1 −0") || !strings.Contains(row, "+  def hello, do: :world") {
		t.Fatalf("expanded snapshot tool row missing diff block: %q", row)
	}
}

func TestDeriveConversationMemoizesDiffRows(t *testing.T) {
	renders := 0
	render := func(entry message) string {
		renders++
		return entry.code
	}
	withDiff := message{
		role: "ToolSuccess", code: "File.write!(path, contents)",
		filesChanged: 1, linesChanged: 1,
		diff: encodeDiffFiles([]diffFileEntry{{Path: "app.ex", Status: "modified", Added: 1, Removed: 0, Patch: modifiedPatch}}),
	}
	messages := []message{withDiff, {role: "Brood", code: "reply"}}
	d, memo := deriveConversation(messages, nil, nil, render)
	if renders != 2 || len(d.entries) != 2 {
		t.Fatalf("initial derivation: renders=%d entries=%d", renders, len(d.entries))
	}
	renders = 0
	if _, memo = deriveConversation(messages, nil, memo, render); renders != 0 {
		t.Fatalf("unchanged diff rows re-rendered %d times", renders)
	}
	messages[1].code = "streaming reply"
	if _, _ = deriveConversation(messages, nil, memo, render); renders != 1 {
		t.Fatalf("streamed delta re-rendered %d rows, want 1", renders)
	}
}

// headerPatch builds a "<<+++ b/...>>"-terminated patch with count added lines.
func headerPatch(count int) string {
	var b strings.Builder
	b.WriteString("diff --git a/new.ex b/new.ex\n")
	b.WriteString("new file mode 100644\n")
	b.WriteString("index 000..111 100644\n")
	b.WriteString("--- /dev/null\n")
	b.WriteString("+++ b/new.ex\n")
	b.WriteString("@@ -0,0 +1," + fmt.Sprintf("%d", count) + " @@\n")
	for index := 0; index < count; index++ {
		fmt.Fprintf(&b, "+line %d\n", index)
	}
	return b.String()
}

// goPatch is a Go hunk with enough structure (keywords, identifiers, a string)
// that a lexer must produce several distinct token colors.
const goPatch = "diff --git a/main.go b/main.go\n" +
	"--- a/main.go\n" +
	"+++ b/main.go\n" +
	"@@ -1,4 +1,4 @@\n" +
	" package main\n" +
	"-func old() int { return 1 }\n" +
	"+func hello() string { return \"world\" }\n"

// styledRuns splits a rendered row into its (SGR parameters, visible text)
// pairs so a test can assert per-cell styling rather than per-row substrings.
func styledRuns(row string) [][2]string {
	var runs [][2]string
	for _, chunk := range strings.Split(row, "\x1b[")[1:] {
		end := strings.Index(chunk, "m")
		if end < 0 {
			continue
		}
		params, text := chunk[:end], chunk[end+1:]
		if params == "0" || text == "" {
			continue
		}
		runs = append(runs, [2]string{params, text})
	}
	return runs
}

func TestDiffViewHighlightsTokensInsideBands(t *testing.T) {
	forceDiffColorProfile(t)
	const width = 60
	files := []diffFileEntry{{Path: "main.go", Status: "modified", Added: 1, Removed: 1, Patch: goPatch}}
	out := renderDiffView(deriveDiffView(files), width)

	added := diffRowFor(t, out, "+func hello() string")
	foregrounds := map[string]bool{}
	for _, run := range styledRuns(added) {
		// Every painted cell of an added row keeps the green band.
		if !strings.Contains(run[0], bgSequence(diffAddedBg)) {
			t.Fatalf("added row cell %q lost its band (params %q): %q", run[1], run[0], added)
		}
		if fg, _, ok := strings.Cut(run[0], ";48;5;"); ok {
			foregrounds[fg] = true
		}
	}
	if len(foregrounds) < 2 {
		t.Fatalf("added row carries %d token foregrounds, want at least 2: %q", len(foregrounds), added)
	}
	if got := xansi.StringWidth(xansi.Strip(added)); got != width {
		t.Fatalf("highlighted added row width = %d, want %d: %q", got, width, added)
	}
	if !strings.HasSuffix(added, "\x1b[0m") {
		t.Fatalf("highlighted row leaks escape state: %q", added)
	}

	// Removed rows are highlighted against the red band, never the green one.
	removed := diffRowFor(t, out, "-func old() int")
	if !strings.Contains(removed, bgSequence(diffRemovedBg)) || strings.Contains(removed, bgSequence(diffAddedBg)) {
		t.Fatalf("removed row band wrong: %q", removed)
	}

	// Context rows get token colors but stay unbanded.
	context := diffRowFor(t, out, "package main")
	if strings.Contains(context, "48;5;") {
		t.Fatalf("context row picked up a background: %q", context)
	}
	contextForegrounds := map[string]bool{}
	for _, run := range styledRuns(context) {
		contextForegrounds[run[0]] = true
	}
	if len(contextForegrounds) < 2 {
		t.Fatalf("context row carries %d foregrounds, want token colors: %q", len(contextForegrounds), context)
	}
}

// A language chroma cannot identify must render exactly like the pre-chroma
// path: band, near-white text, lipgloss padding — byte for byte.
func TestDiffViewUnknownLanguageMatchesPlainRendering(t *testing.T) {
	forceDiffColorProfile(t)
	const width = 40
	patch := "--- a/notes.zqx\n+++ b/notes.zqx\n@@ -1 +1 @@\n+alpha beta\n"
	files := []diffFileEntry{{Path: "notes.zqx", Status: "modified", Added: 1, Patch: patch}}
	if h := newDiffHighlighter("notes.zqx", parsePatchLines(patch)); h != nil {
		t.Fatalf("unknown extension produced a highlighter: %#v", h)
	}
	got := diffRowFor(t, renderDiffView(deriveDiffView(files), width), "+alpha beta")
	content := width - diffBlockIndentWidth
	want := diffBlockIndent + diffAddedLineStyle.Width(content).Render(xansi.Truncate("+alpha beta", content, "…"))
	if got != want {
		t.Fatalf("unknown-language row drifted from the plain path:\n got %q\nwant %q", got, want)
	}
}

// Highlighted rows are clipped by printable width, not by bytes: the escape
// sequences of a cropped token must not spill past the viewport.
func TestDiffViewHighlightedRowsCropBalancedAtExactWidth(t *testing.T) {
	forceDiffColorProfile(t)
	files := []diffFileEntry{{Path: "main.go", Status: "modified", Added: 1, Removed: 1, Patch: goPatch}}
	for _, width := range []int{2, 3, 8, 24, 40} {
		out := renderDiffView(deriveDiffView(files), width)
		for _, row := range strings.Split(out, "\n") {
			if got := xansi.StringWidth(xansi.Strip(row)); got > width {
				t.Fatalf("width %d: row width %d: %q", width, got, row)
			}
			if strings.Contains(row, "\x1b[") && !strings.HasSuffix(row, "\x1b[0m") {
				t.Fatalf("width %d: styled row leaks its escape state: %q", width, row)
			}
		}
		if width >= 8 {
			added := diffRowFor(t, out, "+func")
			if got := xansi.StringWidth(xansi.Strip(added)); got != width {
				t.Fatalf("width %d: cropped highlighted row width = %d: %q", width, got, added)
			}
			if !strings.Contains(added, bgSequence(diffAddedBg)) {
				t.Fatalf("width %d: cropped highlighted row lost its band: %q", width, added)
			}
		}
	}
}

// Lexer state spans the rows of a file, so a string opened on one added line
// and closed on the next keeps a single literal color instead of restarting.
func TestDiffViewHighlightingSpansMultipleLines(t *testing.T) {
	forceDiffColorProfile(t)
	patch := "--- a/main.go\n+++ b/main.go\n@@ -1,3 +1,3 @@\n" +
		"+var doc = `first\n" +
		"+second` + tail\n"
	lines := parsePatchLines(patch)
	h := newDiffHighlighter("main.go", lines)
	if h == nil {
		t.Fatal("go file produced no highlighter")
	}
	second := h.segments[2]
	if len(second) == 0 {
		t.Fatalf("second added line has no segments: %#v", h.segments)
	}
	if !strings.HasPrefix(second[0].text, "second`") {
		t.Fatalf("multi-line raw string restarted tokenisation: %#v", second)
	}
}
