package main

import (
	"strings"
	"testing"
	"time"

	xansi "github.com/charmbracelet/x/ansi"
)

// scrolledUp simulates the user scrolling off the live tail.
func scrolledUp(m model) model {
	m.conversation.SetYOffset(0)
	m.noteUserScroll()
	return m
}

// A frame scrolled off the bottom embeds a centered "more below" label in the
// gridline directly under the transcript; a pinned frame renders it plain.
func TestScrolledUpFrameEmbedsMoreBelowInGridline(t *testing.T) {
	pinned := longTranscriptModel()
	if view := xansi.Strip(pinned.View()); strings.Contains(view, "▼ more below") {
		t.Fatalf("pinned frame must not carry the indicator: %q", view)
	}

	m := scrolledUp(longTranscriptModel())
	rows := frameRows(m)
	if len(rows) != m.height {
		t.Fatalf("scrolled frame = %d rows, want %d", len(rows), m.height)
	}
	at := -1
	for index, row := range rows {
		if strings.Contains(row, "▼ more below") {
			at = index
			break
		}
	}
	if at < 0 {
		t.Fatalf("scrolled frame must embed the indicator in a gridline: %q", strings.Join(rows, "\n"))
	}
	row := rows[at]
	label := strings.Index(row, "▼ more below")
	if strings.TrimSpace(row[:label]) != "" || strings.Contains(row[label:], "─") {
		t.Fatalf("indicator must remain borderless: %q", row)
	}
}

// The indicator lives only in the gridline: the generating ticker's right
// slot no longer duplicates it.
func TestTickerNoLongerCarriesMoreBelow(t *testing.T) {
	m := scrolledUp(longTranscriptModel())
	m.loading = true
	m.generationStarted = time.Now()
	if out := xansi.Strip(renderTicker(m.tickerData(time.Now()))); strings.Contains(out, "more below") {
		t.Fatalf("ticker must not carry the more-below hint anymore: %q", out)
	}
	view := xansi.Strip(m.View())
	if got := strings.Count(view, "▼ more below"); got != 1 {
		t.Fatalf("generating scrolled frame should show the indicator exactly once, got %d: %q", got, view)
	}
}

// The plan and queue variants of the bottom chrome host the indicator on
// their own leading gridline without duplicating it further down.
func TestMoreBelowAppearsOncePerChromeVariant(t *testing.T) {
	withTodo := scrolledUp(longTranscriptModel())
	withTodo.todos = []todoItem{{Task: "ship it"}}
	view := xansi.Strip(withTodo.View())
	if got := strings.Count(view, "▼ more below"); got != 1 {
		t.Fatalf("todo frame should show the indicator exactly once, got %d: %q", got, view)
	}
	if !strings.Contains(view, "● ship it") {
		t.Fatalf("plan must still render under the indicator: %q", view)
	}

	queued := scrolledUp(longTranscriptModel())
	queued.queuedInbox = []message{{role: "Queued", body: "next instruction"}}
	view = xansi.Strip(queued.View())
	if got := strings.Count(view, "▼ more below"); got != 1 {
		t.Fatalf("queue frame should show the indicator exactly once, got %d: %q", got, view)
	}
}

// A user scrolled up mid-question still learns there is newer transcript
// below: the panel's top gridline carries the indicator too.
func TestQuestionPanelScrolledUpShowsMoreBelow(t *testing.T) {
	m := longTranscriptModel()
	m.activeAgentID = "a1"
	m.agents = []agentSummary{{ID: "a1"}}
	m.setPendingQuestion(askFixture())
	if view := xansi.Strip(m.View()); strings.Contains(view, "▼ more below") {
		t.Fatalf("pinned question frame must not carry the indicator: %q", view)
	}
	m = scrolledUp(m)
	view := xansi.Strip(m.View())
	if got := strings.Count(view, "▼ more below"); got != 1 {
		t.Fatalf("scrolled question frame should show the indicator exactly once, got %d: %q", got, view)
	}
	if !strings.Contains(view, "Which database should the service use?") {
		t.Fatalf("panel must stay active while scrolled: %q", view)
	}
}
