package main

import (
	"bytes"
	"os"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func inlineModel(t *testing.T, width, height int) model {
	t.Helper()
	m := testModel()
	m.inline = true
	next, _ := m.Update(tea.WindowSizeMsg{Width: width, Height: height})
	return next.(model)
}

// inlineFlush runs the commit pass and returns exactly the blocks it would
// have printed, in order — tea.Println's message is unexported, so the blocks
// are recomputed from the frontier the pass advanced.
func inlineFlushBlocks(m *model) []string {
	before := m.committedThrough
	m.inlineFlush()
	blocks := make([]string, 0, m.committedThrough-before)
	for index := before; index < m.committedThrough; index++ {
		blocks = append(blocks, inlinePrintBlock(m.conv, index, m.width))
	}
	return blocks
}

func inlineChat(turns int) []message {
	messages := make([]message, 0, turns*2)
	for i := 0; i < turns; i++ {
		messages = append(messages, message{role: "You", body: "question " + string(rune('a'+i))})
		messages = append(messages, message{role: "Brood", body: "answer " + string(rune('a'+i))})
	}
	return messages
}

type inlineOrderMsg int

type inlineOrderModel struct {
	seen []int
}

func (m inlineOrderModel) Init() tea.Cmd {
	return orderedInlineCommands(
		func() tea.Msg {
			time.Sleep(30 * time.Millisecond)
			return inlineOrderMsg(1)
		},
		func() tea.Msg { return inlineOrderMsg(2) },
	)
}

func (m inlineOrderModel) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	if value, ok := msg.(inlineOrderMsg); ok {
		m.seen = append(m.seen, int(value))
		if len(m.seen) == 2 {
			return m, tea.Quit
		}
	}
	return m, nil
}

func (m inlineOrderModel) View() string { return "" }

func TestSequenceInlineFlushKeepsPrintsAheadOfTheOriginatingCommand(t *testing.T) {
	flush := func() tea.Msg { return inlineOrderMsg(1) }
	next := func() tea.Msg { return inlineOrderMsg(2) }
	if sequenceInlineFlush(nil, next) == nil {
		t.Fatal("nil flush dropped the originating command")
	}
	if sequenceInlineFlush(flush, nil) == nil {
		t.Fatal("nil command dropped the flush")
	}
	if sequenceInlineFlush(flush, next) == nil {
		t.Fatal("flush and command must stay sequenced")
	}
}

func TestInlinePrintCommandsRunInTranscriptOrder(t *testing.T) {
	program := tea.NewProgram(
		inlineOrderModel{},
		tea.WithInput(strings.NewReader("")),
		tea.WithOutput(&bytes.Buffer{}),
		tea.WithoutRenderer(),
		tea.WithoutSignalHandler(),
	)
	result, err := program.Run()
	if err != nil {
		t.Fatal(err)
	}
	got := result.(inlineOrderModel).seen
	if len(got) != 2 || got[0] != 1 || got[1] != 2 {
		t.Fatalf("inline commands completed out of order: %v", got)
	}
}

func TestInlineActivationPrefersFlagOverEnvironment(t *testing.T) {
	for _, tc := range []struct {
		flag bool
		env  string
		want bool
	}{
		{false, "", false},
		{false, "0", false},
		{false, "1", true},
		{false, "true", true},
		{true, "", true},
		{true, "0", true},
	} {
		if got := inlineRequested(tc.flag, tc.env); got != tc.want {
			t.Fatalf("inlineRequested(%v, %q) = %v, want %v", tc.flag, tc.env, got, tc.want)
		}
	}
	parsed, err := parseArgs([]string{"--inline"})
	if err != nil || parsed.kind != commandTerminal || !parsed.inline {
		t.Fatalf("parseArgs(--inline) = %+v, %v", parsed, err)
	}
	if parsed, err := parseArgs(nil); err != nil || parsed.inline {
		t.Fatalf("the default terminal must stay alt-screen: %+v, %v", parsed, err)
	}
	os.Setenv("BROOD_INLINE", "1")
	defer os.Unsetenv("BROOD_INLINE")
	if !inlineRequested(false, inlineFromEnvironment()) {
		t.Fatal("BROOD_INLINE=1 must select inline mode")
	}
}

// Not capturing the mouse is the feature: with no mouse reporting and no alt
// screen, the emulator keeps the wheel, its scrollbar and click-drag selection.
func TestInlineProgramLeavesScrollbackAndMouseToTheEmulator(t *testing.T) {
	if opts := terminalProgramOptions(true); len(opts) != 0 {
		t.Fatalf("inline mode must add no screen options, got %d", len(opts))
	}
	var out bytes.Buffer
	options := append(terminalProgramOptions(true),
		tea.WithInput(strings.NewReader("")),
		tea.WithOutput(&out),
		tea.WithoutSignalHandler(),
	)
	program := tea.NewProgram(quitModel{}, options...)
	done := make(chan error, 1)
	go func() { _, err := program.Run(); done <- err }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("program run: %v", err)
		}
	case <-time.After(5 * time.Second):
		program.Kill()
		t.Fatal("program did not settle")
	}
	for _, sequence := range []string{"[?1049h", "[?1002h", "[?1006h"} {
		if strings.Contains(out.String(), sequence) {
			t.Fatalf("inline mode emitted %q; the emulator must keep scrollback and selection", sequence)
		}
	}
}

// Overflow spill, not eager commit: a finished turn that still fits stays in
// the live region, because committing it would shrink a top-anchored inline
// frame and pull the composer up the screen.
func TestInlineDoesNotCommitOnTurnCompletion(t *testing.T) {
	m := inlineModel(t, 60, 40)
	m.messages = inlineChat(2)
	m.refreshConversation()
	before := m.View()
	if blocks := inlineFlushBlocks(&m); len(blocks) != 0 {
		t.Fatalf("a settled short transcript must not commit: %d blocks", len(blocks))
	}
	if m.committedThrough != 0 {
		t.Fatalf("frontier moved without overflow: %d", m.committedThrough)
	}
	if after := m.View(); strings.Count(after, "\n") != strings.Count(before, "\n") {
		t.Fatal("committing changed the live frame height; the composer would jump")
	}
}

func TestInlineSpillsOldestEntriesWhenLiveRegionOverflows(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = inlineChat(12)
	m.refreshConversation()
	blocks := inlineFlushBlocks(&m)
	if len(blocks) == 0 {
		t.Fatal("an overflowing live region must spill its oldest entries")
	}
	if m.committedThrough != len(blocks) {
		t.Fatalf("frontier %d does not match %d printed blocks", m.committedThrough, len(blocks))
	}
	live := inlineLiveTranscript(m.conv, m.committedThrough)
	if rows := strings.Count(live, "\n") + 1; rows > m.conversation.Height {
		t.Fatalf("live region still overflows: %d rows in %d", rows, m.conversation.Height)
	}
	// Oldest first: the first printed block carries the first entry.
	if !strings.Contains(blocks[0], "question a") {
		t.Fatalf("commits are out of order, first block = %q", blocks[0])
	}
}

// The committed prefix plus the live tail must reconstruct the transcript
// byte for byte: identical spacing on both sides of the frontier is what keeps
// the composer from jumping as entries cross it.
func TestInlineRendersIdenticallyOnBothSidesOfTheFrontier(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = append(inlineChat(6), message{role: "ToolSuccess", toolID: "1", toolName: "elixir_repl", code: "1 + 1", body: "2"})
	m.refreshConversation()
	blocks := inlineFlushBlocks(&m)
	if len(blocks) == 0 {
		t.Fatal("expected commits to compare across the frontier")
	}
	rebuilt := strings.Join(append(blocks, inlineLiveTranscript(m.conv, m.committedThrough)), "\n")
	if rebuilt != renderConversation(m.conv) {
		t.Fatalf("printed history + live tail is not the transcript:\n%q\n\n%q", rebuilt, renderConversation(m.conv))
	}
}

// Print-once: every entry is committed exactly once, in order, across many
// updates — a committed entry can never be revisited or reprinted.
func TestInlineCommitsEachEntryExactlyOnceInOrder(t *testing.T) {
	m := inlineModel(t, 60, 20)
	var printed []string
	for turn := 1; turn <= 10; turn++ {
		m.messages = inlineChat(turn)
		m.refreshConversation()
		printed = append(printed, inlineFlushBlocks(&m)...)
	}
	if len(printed) == 0 {
		t.Fatal("expected commits over ten turns")
	}
	seen := map[string]bool{}
	for index, block := range printed {
		if seen[block] {
			t.Fatalf("block %d was printed twice: %q", index, block)
		}
		seen[block] = true
	}
	for index, block := range printed {
		if want := inlinePrintBlock(m.conv, index, m.width); block != want {
			t.Fatalf("block %d is out of order: %q, want %q", index, block, want)
		}
	}
}

// An unresolved tool call is rewritten in place by call id (protocol_tools.go),
// so it — and everything behind it — must stay in the live region.
func TestInlineHoldsCommitsBehindAnUnresolvedToolCall(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = append(inlineChat(1), message{role: "ToolRunning", toolID: "1", toolName: "elixir_repl", code: "run"})
	m.messages = append(m.messages, inlineChat(10)...)
	m.refreshConversation()
	inlineFlushBlocks(&m)
	if m.committedThrough > 2 {
		t.Fatalf("frontier %d crossed an unresolved tool call at index 2", m.committedThrough)
	}
	if m.inlineCommittable(2) {
		t.Fatal("a running tool call must never be committable")
	}
}

// An insert above an overlay would scroll it away, so every commit is held
// while an overlay owns the frame.
func TestInlineHoldsCommitsWhileAnOverlayIsOpen(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = inlineChat(12)
	m.refreshConversation()
	m.showHelp = true
	if blocks := inlineFlushBlocks(&m); len(blocks) != 0 {
		t.Fatalf("commits must be held while an overlay is open, printed %d", len(blocks))
	}
	m.showHelp = false
	if blocks := inlineFlushBlocks(&m); len(blocks) == 0 {
		t.Fatal("commits must resume once the overlay closes")
	}
}

// Print-once means printed history can never be rewritten: an agent switch
// prints a separator and continues below it.
func TestInlineAgentSwitchPrintsSeparatorAndKeepsPrintedHistory(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = inlineChat(12)
	m.refreshConversation()
	inlineFlushBlocks(&m)
	if m.committedThrough == 0 {
		t.Fatal("expected printed history before the switch")
	}
	m.openPendingAgent("other", "Retrieving…")
	if !m.inlinePendingSeparator || m.committedThrough != 0 {
		t.Fatalf("switch must reset the frontier and queue a separator: %v %d", m.inlinePendingSeparator, m.committedThrough)
	}
	m.refreshConversation()
	m.inlineFlush()
	if m.inlinePendingSeparator {
		t.Fatal("the separator must be printed exactly once")
	}
	if !strings.Contains(inlineSeparatorBlock(60), "─") {
		t.Fatal("the switch separator must be visible")
	}
}

// A resize is the emulator's job for printed content: reflowing it is why the
// history was printed in the first place, and re-emitting it double-prints.
func TestInlineResizeNeverReEmitsPrintedHistory(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = inlineChat(12)
	m.refreshConversation()
	inlineFlushBlocks(&m)
	frontier := m.committedThrough
	next, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: 60})
	resized := next.(model)
	if resized.committedThrough < frontier {
		t.Fatalf("the frontier moved backwards on resize: %d -> %d", frontier, resized.committedThrough)
	}
	if resized.committedThrough != frontier {
		t.Fatalf("a resize re-committed %d entries", resized.committedThrough-frontier)
	}
	source, err := os.ReadFile("inline.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"ClearScreen", "reEmit", "reprintHistory"} {
		if strings.Contains(string(source), forbidden) {
			t.Fatalf("inline.go must never clear or re-emit printed history (%s)", forbidden)
		}
	}
}

// Printed lines are clamped at print time: an unclamped wrap inflates the
// frame and ghosts the previous line, and pre-styled diff bands never reflow.
func TestInlinePrintedBlocksClampWidthAndCapRows(t *testing.T) {
	wide := "\x1b[38;5;42m" + strings.Repeat("x", 200) + "\x1b[0m"
	clamped := clampPrintedBlock(wide, 40, 10)
	if width := xansi.StringWidth(clamped); width > 40 {
		t.Fatalf("printed line is %d cells wide, want <= 40", width)
	}
	if !strings.HasSuffix(clamped, "\x1b[0m") {
		t.Fatal("a truncated styled line must be reset so color cannot bleed")
	}
	tall := strings.Repeat("row\n", 50)
	capped := clampPrintedBlock(tall, 40, 10)
	lines := strings.Split(capped, "\n")
	if len(lines) != 10 {
		t.Fatalf("capped block has %d rows, want 10", len(lines))
	}
	if !strings.Contains(lines[9], "more lines") {
		t.Fatalf("a capped block must end in a fold row, got %q", lines[9])
	}
}

// A wide diff band is fixed-width pre-styled content: printing it must clamp
// rather than let the emulator wrap it into the next row.
func TestInlinePrintedDiffBlockIsClampedToTerminalWidth(t *testing.T) {
	m := inlineModel(t, 40, 20)
	m.messages = append(inlineChat(8), message{
		role: "ToolSuccess", toolID: "d", toolName: "elixir_repl",
		body: strings.Repeat("a very long unbreakable output line ", 20),
	})
	m.refreshConversation()
	for index := range m.conv.entries {
		for _, line := range strings.Split(inlinePrintBlock(m.conv, index, m.width), "\n") {
			if xansi.StringWidth(line) > m.width {
				t.Fatalf("printed line exceeds width %d: %q", m.width, line)
			}
		}
	}
}

// Inline mode never scrolls a viewport: the emulator owns history, so the
// wheel and pgup/pgdn stay inert inside the program.
func TestInlineScrollGesturesAreInert(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = inlineChat(12)
	m.refreshConversation()
	offset := m.conversation.YOffset
	next, _ := m.handleMouse(tea.MouseMsg{Button: tea.MouseButtonWheelUp, Action: tea.MouseActionPress})
	if next.conversation.YOffset != offset {
		t.Fatal("inline mode must not scroll a viewport on the wheel")
	}
	after, _ := m.Update(tea.KeyMsg{Type: tea.KeyPgUp})
	if after.(model).conversation.YOffset != offset {
		t.Fatal("inline mode must leave pgup to the emulator")
	}
}

// Alt screen is the default and is untouched: it keeps the top bar, its
// reserved chrome row budget, and wheel scrolling.
func TestAltScreenDefaultIsUnaffectedByInlineMode(t *testing.T) {
	m := testModel()
	next, _ := m.Update(tea.WindowSizeMsg{Width: 60, Height: 24})
	alt := next.(model)
	if alt.inline {
		t.Fatal("alt screen must stay the default")
	}
	if alt.chromeRows() != topBarHeight+transcriptRuleGap+alt.statusRows()+alt.commandMenuHeight()+alt.activityRows()+alt.todoHeight()+framePadBottom {
		t.Fatal("alt-screen chrome budget changed")
	}
	inline := inlineModel(t, 60, 24)
	if inline.chromeRows() != alt.chromeRows()-topBarHeight {
		t.Fatal("inline mode must reclaim exactly the printed top bar's rows")
	}
	if strings.Contains(inline.View(), renderTopBar(inline.topBarData())) {
		t.Fatal("inline mode must not repaint the top bar; it is printed once")
	}
}

// The live frame must always fit the window, even when the frontier is stuck
// behind an unresolved tool call: otherwise the composer scrolls out of view.
func TestInlineLiveFrameNeverOutgrowsTheWindow(t *testing.T) {
	m := inlineModel(t, 60, 20)
	m.messages = append(inlineChat(1), message{role: "ToolRunning", toolID: "1", toolName: "elixir_repl", code: "run"})
	m.messages = append(m.messages, inlineChat(10)...)
	m.refreshConversation()
	m.inlineFlush()
	if m.committedThrough != 2 {
		t.Fatalf("frontier %d, want 2 (blocked by the running tool call)", m.committedThrough)
	}
	if rows := strings.Count(m.View(), "\n") + 1; rows > m.height {
		t.Fatalf("inline frame is %d rows in a %d row window", rows, m.height)
	}
}
