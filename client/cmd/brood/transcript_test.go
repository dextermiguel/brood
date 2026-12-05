package main

import (
	"strings"
	"testing"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

// The data layer owns envelope parsing, fold state, and reasoning cleanup;
// none of it should require rendering to observe.
func TestTranscriptEntryDataDerivesEnvelopesAndFoldState(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{{ID: "agent-9", Name: "researcher"}}

	entry := message{role: "Peer", body: "[from: agent-9]\n\nfindings attached"}
	d := m.transcriptEntryData(entry)
	if d.kind != transcriptEnvelope || d.label != "Received a message from researcher" || d.expanded {
		t.Fatalf("collapsed peer = %+v", d)
	}
	if d.body != "findings attached" {
		t.Fatalf("peer body = %q", d.body)
	}

	m.expandedPeers = map[string]bool{peerMessageKey(entry): true}
	if d := m.transcriptEntryData(entry); !d.expanded {
		t.Fatalf("expanded peer = %+v", d)
	}

	if d := m.transcriptEntryData(message{role: "Peer", body: "free-form text"}); d.kind != transcriptPlain {
		t.Fatalf("unparseable peer = %+v", d)
	}
}

func TestTranscriptEntryDataCleansReasoning(t *testing.T) {
	m := testModel()
	m.showThinking = true
	if d := m.transcriptEntryData(message{role: "Reasoning", body: "  \n"}); d.kind != transcriptHidden {
		t.Fatalf("blank reasoning = %+v", d)
	}
	d := m.transcriptEntryData(message{role: "Reasoning", body: "**Planning** the refactor"})
	if d.kind != transcriptReasoning || d.body != "Planning the refactor" {
		t.Fatalf("reasoning = %+v", d)
	}
}

// Thinking stays hidden by default: every reasoning row maps to
// transcriptHidden until the user opts in from Settings.
func TestTranscriptEntryDataHidesReasoningByDefault(t *testing.T) {
	m := testModel()
	if m.showThinking {
		t.Fatal("showThinking should default to off")
	}
	if d := m.transcriptEntryData(message{role: "Reasoning", body: "**Planning** the refactor"}); d.kind != transcriptHidden {
		t.Fatalf("default reasoning = %+v", d)
	}
}

func TestRenderTranscriptEntryDataFoldsAndBounds(t *testing.T) {
	collapsed := renderTranscriptEntryData(transcriptEntryData{
		kind: transcriptEnvelope, label: "Received a message from researcher", body: "hidden until expanded",
	}, 60)
	if plain := xansi.Strip(collapsed); plain != "  ▸ Received a message from researcher" {
		t.Fatalf("collapsed envelope = %q", plain)
	}
	if strings.Contains(collapsed, "hidden until expanded") {
		t.Fatal("collapsed envelope leaked its body")
	}

	expanded := renderTranscriptEntryData(transcriptEntryData{
		kind: transcriptEnvelope, label: "Sent a message to researcher", body: "the actual payload", expanded: true,
	}, 60)
	plain := xansi.Strip(expanded)
	if !strings.HasPrefix(plain, "  ▾ Sent a message to researcher\n") || !strings.Contains(plain, "the actual payload") {
		t.Fatalf("expanded envelope = %q", plain)
	}
	if !strings.Contains(plain, "  "+foldRailGlyph+" the actual payload") {
		t.Fatalf("expanded envelope should draw the collapse rail: %q", plain)
	}
	if strings.Contains(plain, "grok") || strings.Contains(strings.ToLower(plain), "model") {
		t.Fatalf("fold chrome must not include a model name: %q", plain)
	}

	for _, width := range []int{12, 40} {
		out := renderTranscriptEntryData(transcriptEntryData{
			kind: transcriptUser, body: "a user message long enough to wrap at narrow widths",
		}, width)
		for _, line := range strings.Split(out, "\n") {
			if got := lipgloss.Width(line); got > width {
				t.Fatalf("width %d: user line rendered %d cols: %q", width, got, line)
			}
		}
	}
}

// Assistant markdown must not be wrapped in an outer bold style: glamour owns
// its styling, and an outer bold leaks around glamour's internal resets.
func TestAssistantMarkdownCarriesNoOuterBold(t *testing.T) {
	m := testModel()
	m.width = 60
	m.markdownRenderer = newMarkdownRenderer(60)
	rendered := m.renderTranscriptEntryKind(message{role: "Brood", body: "just plain prose with no emphasis"})
	if strings.Contains(rendered, "[1m") || strings.Contains(rendered, ";1m") {
		t.Fatalf("plain assistant prose rendered with a bold escape: %q", rendered)
	}
}

func TestSystemNotesFoldLikeEnvelopes(t *testing.T) {
	m := testModel()

	// A short lifecycle marker stays a single plain line with no fold.
	short := message{role: "System", body: "✂ Context compacted · 82% → 31% · summarized 40 messages"}
	if d := m.transcriptEntryData(short); d.kind != transcriptSystem || d.body != short.body {
		t.Fatalf("short system note = %+v", d)
	}
	if key := peerMessageKey(short); key != "" {
		t.Fatalf("short system note should have no fold key, got %q", key)
	}

	// A background job notice collapses to the job's name and status.
	notice := message{role: "System", kind: "background", body: "[background job]\n\nA background job finished.\n\n- client go test (completed, job RU_9DBo)\nok  \tgithub.com/x/y\t2.0s"}
	d := m.transcriptEntryData(notice)
	if d.kind != transcriptEnvelope || d.expanded {
		t.Fatalf("job notice = %+v", d)
	}
	if d.label != "Background job settled — client go test (completed)" {
		t.Fatalf("job notice label = %q", d.label)
	}
	if !strings.Contains(d.body, "job RU_9DBo") {
		t.Fatalf("job notice detail lost the id: %q", d.body)
	}

	// ctrl+p reaches it: the fold key is present and expansion is honoured.
	key := peerMessageKey(notice)
	if key == "" {
		t.Fatal("verbose system note should carry a fold key")
	}
	m.expandedPeers = map[string]bool{key: true}
	if d := m.transcriptEntryData(notice); !d.expanded {
		t.Fatalf("expanded job notice = %+v", d)
	}
}

// A batched notice reports the count; the per-job lines live in the detail.
func TestSystemNotesSummarizeBatchedJobs(t *testing.T) {
	m := testModel()
	notice := message{role: "System", kind: "background", body: "[background job]\n\n2 background jobs finished.\n\n- suite (completed, job A1)\n- lint (failed, job B2)"}
	d := m.transcriptEntryData(notice)
	if d.kind != transcriptEnvelope || d.label != "Background jobs settled — 2 finished" {
		t.Fatalf("batched notice = %+v", d)
	}
}

// A run failure with a page of inspect output folds to one bounded line
// instead of painting the whole dump as if the terminal itself had crashed.
func TestSystemNotesTruncateLongFailures(t *testing.T) {
	m := testModel()
	failure := message{role: "System", body: "The assistant run failed before completing: " + strings.Repeat("{{:badfun, #Function<26>}} ", 30)}
	d := m.transcriptEntryData(failure)
	if d.kind != transcriptEnvelope {
		t.Fatalf("long failure = %+v", d)
	}
	if got := len([]rune(d.label)); got > systemLabelLimit {
		t.Fatalf("label length = %d, want <= %d", got, systemLabelLimit)
	}
	if !strings.HasSuffix(d.label, "…") {
		t.Fatalf("truncated label = %q", d.label)
	}
	if d.body != strings.TrimSpace(failure.body) {
		t.Fatal("full failure text must remain reachable in the fold")
	}
}
