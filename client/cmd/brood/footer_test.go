package main

import (
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

// The footer must occupy exactly one terminal row at any width and with any
// system-slot payload; overflow historically scrolled the terminal onto its
// default surface, and extra rows re-budgeted the transcript viewport.
func TestRenderFooterIsAlwaysSingleRow(t *testing.T) {
	long := strings.Repeat("No provider configured — anthropic: configure credentials · ", 4)
	for _, width := range []int{20, 40, 80, 200} {
		for _, status := range []string{"", "xai/grok-4.6 · 50k / 500k (10.0%)", long} {
			d := footerData{
				width:          width,
				spinner:        "⠋",
				runningAgents:  3,
				backgroundJobs: 2,
				unread:         5,
				status:         status,
			}
			out := renderFooter(d)
			if got := lipgloss.Height(out); got != 1 {
				t.Fatalf("width %d status %q: footer height = %d, want 1", width, status, got)
			}
			if d.rows() != 1 {
				t.Fatalf("rows() = %d, want constant 1", d.rows())
			}
		}
	}
}

// The regression behind this suite: footer height (and therefore the viewport
// budget) must be invariant across every transient state that used to add or
// remove rows — failed commands, goal updates, provider hints, update notices,
// and the stopped banner.
func TestFooterRowsInvariantAcrossTransientStates(t *testing.T) {
	states := []func(m *model){
		func(m *model) {},
		func(m *model) { m.status = "run failed: provider exploded"; m.statusChangedAt = time.Now() },
		func(m *model) { m.goal = "ship footer"; m.goalStatus = "active" },
		func(m *model) { m.goal = ""; m.goalStatus = "paused" },
		func(m *model) {
			m.modelsLoaded = true
			m.modelAvailability = map[string]modelStatus{"anthropic/x": {Provider: "anthropic"}}
		},
		func(m *model) { m.updateAvailable = "v9.9.9" },
		func(m *model) { m.updateReady = true },
		func(m *model) { m.backendStopped = true },
	}
	for at, mutate := range states {
		m := testModel()
		m.width = 80
		mutate(&m)
		d := m.footerData(time.Now())
		if d.rows() != footerHeight {
			t.Fatalf("state %d: rows() = %d, want %d", at, d.rows(), footerHeight)
		}
		if got := lipgloss.Height(renderFooter(d)); got != footerHeight {
			t.Fatalf("state %d: rendered footer height = %d, want %d", at, got, footerHeight)
		}
	}
}

// systemSlot multiplexes one message by priority: connection state > fresh
// transient feedback > update notice > goal line > provider hint.
func TestFooterSystemSlotPriority(t *testing.T) {
	now := time.Now()
	m := testModel()
	m.width = 80
	m.status = "Copied 42 characters"
	m.statusChangedAt = now
	m.updateAvailable = "v9.9.9"
	m.goal = "ship footer"
	m.goalStatus = "active"
	m.modelsLoaded = true
	m.modelAvailability = map[string]modelStatus{"anthropic/x": {Provider: "anthropic"}}

	stopped := m
	stopped.backendStopped = true
	if got, kind := stopped.systemSlot(now); got != "BEAM disconnected · /daemon restart" || kind != noticeConnection {
		t.Fatalf("stopped slot = %q (kind %d)", got, kind)
	}

	if got, kind := m.systemSlot(now); got != "Copied 42 characters" || kind != noticeCopy {
		t.Fatalf("fresh copy slot = %q (kind %d)", got, kind)
	}

	// Once feedback ages past the TTL the slot falls back to the update notice.
	later := now.Add(statusNoticeTTL + time.Second)
	if got, kind := m.systemSlot(later); got != "v9.9.9 available — /update to install" || kind != noticeUpdate {
		t.Fatalf("update slot = %q (kind %d)", got, kind)
	}

	m.updateAvailable = ""
	if got, kind := m.systemSlot(later); !strings.HasPrefix(got, "Goal (active)") || kind != noticeGoal {
		t.Fatalf("goal slot = %q (kind %d)", got, kind)
	}

	m.goal, m.goalStatus = "", "none"
	if got, kind := m.systemSlot(later); !strings.HasPrefix(got, "No provider configured") || kind != noticeProvider {
		t.Fatalf("provider slot = %q (kind %d)", got, kind)
	}

	m.modelAvailability = nil
	if got, kind := m.systemSlot(later); got != "" || kind != noticeNone {
		t.Fatalf("idle slot = %q (kind %d), want blank", got, kind)
	}
}

// trackStatus stamps ordinary status changes as fresh feedback but marks
// failure-envelope writes stale: run errors belong only in the transcript.
func TestTrackStatusExcludesFailureEnvelopesFromTheSystemSlot(t *testing.T) {
	now := time.Now()
	m := testModel()
	m.status = "Copied 42 characters"
	m.trackStatus(tea.KeyMsg{}, now)
	if !m.statusChangedAt.Equal(now) {
		t.Fatalf("feedback change not stamped: %v", m.statusChangedAt)
	}

	m.status = "provider exploded"
	m.trackStatus(protocolEnvelopeMsg{message: protocolMessage{Type: "event", Event: "assistant.failed", Error: "provider exploded"}}, now)
	if !m.statusChangedAt.IsZero() {
		t.Fatal("assistant.failed status write must be stale")
	}

	m.status = "compact failed: boom"
	m.trackStatus(protocolEnvelopeMsg{message: protocolMessage{Type: "error", Error: "compact failed: boom"}}, now)
	if !m.statusChangedAt.IsZero() {
		t.Fatal("request-error status write must be stale")
	}

	// Generation-lifecycle labels mirror the ticker and must stay out of the
	// system slot. Connected is the idle sentinel after a snapshot, not a notice.
	m.status = "Thinking…"
	m.trackStatus(tea.KeyMsg{}, now)
	if !m.statusChangedAt.IsZero() {
		t.Fatal("generation-lifecycle status write must be stale")
	}

	m.status = "Connected"
	m.trackStatus(tea.KeyMsg{}, now)
	if !m.statusChangedAt.IsZero() {
		t.Fatal("Connected must not toast")
	}

	m.status = connectingStatusLabel
	m.trackStatus(tea.KeyMsg{}, now)
	if !m.statusChangedAt.IsZero() {
		t.Fatal("Connecting… belongs on the top bar and must not toast")
	}

	// An unchanged status must not refresh its own stamp.
	m.status = "Copied 42 characters"
	m.trackStatus(tea.KeyMsg{}, now)
	stamp := m.statusChangedAt
	m.trackStatus(tea.KeyMsg{}, now.Add(time.Minute))
	if !m.statusChangedAt.Equal(stamp) {
		t.Fatal("unchanged status refreshed its freshness stamp")
	}
}

func TestRenderFooterBadges(t *testing.T) {
	d := footerData{width: 120, spinner: "⠙", runningAgents: 2, backgroundJobs: 1, watches: 3, unread: 4, system: "x"}
	out := xansi.Strip(renderFooter(d))
	for _, want := range []string{"⠙ 2 working", "1 job", "3 watches", "4 unread"} {
		if !strings.Contains(out, want) {
			t.Fatalf("footer %q missing %q", out, want)
		}
	}
	activeOnly := xansi.Strip(renderFooter(footerData{width: 120, spinner: "⠙", runningAgents: 1, activeRunning: true, watches: 1}))
	for _, want := range []string{"⠙ working", "1 watch"} {
		if !strings.Contains(activeOnly, want) {
			t.Fatalf("active-only footer %q missing %q", activeOnly, want)
		}
	}
	quiet := xansi.Strip(renderFooter(footerData{width: 120, system: "x"}))
	for _, absent := range []string{"working", "job", "watch", "unread"} {
		if strings.Contains(quiet, absent) {
			t.Fatalf("quiet footer %q unexpectedly contains %q", quiet, absent)
		}
	}
}

// footerData gating: a stopped backend suppresses activity badges and every
// lower-priority notice, but the footer keeps its constant height.
func TestFooterDataStoppedBackendKeepsConstantHeight(t *testing.T) {
	m := newModel(&backend{messages: make(chan protocolMessage)})
	m.width = 80
	m.backendStopped = true
	m.goal = "ship footer"
	m.goalStatus = "active"
	m.agents = []agentSummary{{Status: "running", Unread: 2, BackgroundJobCount: 1}}
	d := m.footerData(time.Now())
	if d.rows() != footerHeight {
		t.Fatalf("stopped footer rows = %d, want %d", d.rows(), footerHeight)
	}
	if d.system != "BEAM disconnected · /daemon restart" || d.systemKind != noticeConnection {
		t.Fatalf("stopped footer slot = %q (kind %d)", d.system, d.systemKind)
	}
	if d.runningAgents != 0 || d.unread != 0 || d.backgroundJobs != 0 {
		t.Fatalf("stopped footer kept activity badges: %+v", d)
	}
}

func TestRenderTickerExactWidth(t *testing.T) {
	for _, width := range []int{30, 60, 120} {
		d := tickerData{width: width, generating: true, base: "⠋ Thinking…", elapsed: "12s", tokens: "↓ 1.2k tokens"}
		out := renderTicker(d)
		if got := lipgloss.Width(out); got != width {
			t.Fatalf("width %d: ticker width = %d", width, got)
		}
		if got := lipgloss.Height(out); got != 1 {
			t.Fatalf("width %d: ticker height = %d, want 1", width, got)
		}
	}
	if renderTicker(tickerData{width: 80}) != "" {
		t.Fatal("idle ticker should render empty")
	}
}

// Elapsed time and tokens read on the left directly after the spinner/label.
func TestRenderTickerAnchorsElapsedAndTokensLeft(t *testing.T) {
	d := tickerData{width: 60, generating: true, base: "⠋ Coding…", elapsed: "12s", tokens: "↓ 1.2k tokens"}
	out := xansi.Strip(renderTicker(d))
	if !strings.HasPrefix(strings.TrimSpace(out), "⠋ Coding… · 12s · ↓ 1.2k tokens") {
		t.Fatalf("left side must read spinner · elapsed · tokens: %q", out)
	}
}

// Narrow widths drop tokens before elapsed; spinner+elapsed truncate only as
// a last resort.
func TestRenderTickerDropsTokensBeforeElapsedWhenNarrow(t *testing.T) {
	d := tickerData{width: 20, generating: true, base: "⠋ Coding…", elapsed: "12s", tokens: "↓ 1.2k tokens"}
	out := xansi.Strip(renderTicker(d))
	if strings.Contains(out, "tokens") {
		t.Fatalf("tokens must drop before elapsed at narrow widths: %q", out)
	}
	if !strings.Contains(out, "12s") {
		t.Fatalf("elapsed must survive when tokens drop: %q", out)
	}
	if got := lipgloss.Width(renderTicker(d)); got != 20 {
		t.Fatalf("ticker width = %d, want 20", got)
	}
}

// The conversation footer labels the agent-list shortcut in white, not the
// brand-red used on the top bar. The ← hint stays in the quieter hint gray.
func TestFooterBrandIsWhiteAgentsArrow(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	out := renderFooter(footerData{width: 80})
	plain := xansi.Strip(out)
	if !strings.HasPrefix(strings.TrimSpace(plain), "Agents") {
		t.Fatalf("footer brand = %q, want Agents", plain)
	}
	if strings.Contains(plain, "Brood Agent") {
		t.Fatalf("footer still shows Brood Agent: %q", plain)
	}
	if !strings.Contains(out, "1;38;5;255") {
		t.Fatalf("Agents is not painted in bold white: %q", out)
	}
	if strings.Contains(out, "38;5;"+accentColor) {
		t.Fatalf("footer brand must not use accent red: %q", out)
	}
}

// Narrow widths drop footer badges in a defined order — jobs, then unread —
// before truncating the system message. Active count is no longer a footer badge.
func TestFooterPaintsFastModeInBrandRed(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	out := renderFooter(footerData{width: 80, status: "fast · 12.5% · 25k / 200k"})
	plain := xansi.Strip(out)
	if !strings.Contains(plain, "fast · 12.5% · 25k / 200k") {
		t.Fatalf("footer missing fast status: %q", plain)
	}
	if !strings.Contains(out, "1;38;5;"+accentColor) {
		t.Fatalf("fast is not painted in brand red: %q", out)
	}
	if !strings.Contains(out, "38;5;250") {
		t.Fatalf("token cluster is not hint gray: %q", out)
	}

	idle := renderFooter(footerData{width: 80, status: "12.5% · 25k / 200k"})
	if strings.Contains(idle, "38;5;"+accentColor) {
		t.Fatalf("idle footer must not use brand red: %q", idle)
	}
}

func TestFooterFocusedDockPillKeepsBrandAndUsesCalmSlate(t *testing.T) {
	d := footerData{
		width:          80,
		watches:        1,
		backgroundJobs: 1,
		dockMode:       dockPillFocused,
		status:         "fast · 12%",
	}
	rendered := renderFooter(d)
	plain := xansi.Strip(rendered)
	if !strings.Contains(plain, "Agents ←") || !strings.Contains(plain, "1 job · 1 watch") {
		t.Fatalf("focused dock footer = %q", plain)
	}
	if strings.Contains(rendered, "48;5;52") {
		t.Fatalf("focused dock pill must not use harsh maroon accentDeep background: %q", rendered)
	}

	// Column offset of every pill must stay identical whether unfocused or focused.
	unfocused := xansi.Strip(renderFooter(footerData{
		width: 80, watches: 1, backgroundJobs: 1, dockMode: dockClosed, status: "fast · 12%",
	}))
	focusedIdx2 := xansi.Strip(renderFooter(footerData{
		width: 80, watches: 1, backgroundJobs: 1, dockMode: dockPillFocused, dockPillIndex: 2, status: "fast · 12%",
	}))
	wantCol := strings.Index(unfocused, "1 watch")
	if got0, got2 := strings.Index(plain, "1 watch"), strings.Index(focusedIdx2, "1 watch"); wantCol < 0 || got0 != wantCol || got2 != wantCol {
		t.Fatalf("pill column shifted on focus: unfocused=%d idx0=%d idx2=%d\n%q\n%q\n%q", wantCol, got0, got2, unfocused, plain, focusedIdx2)
	}
}

func TestFooterDropsBadgesBeforeTruncatingTheSystemMessage(t *testing.T) {

	d := footerData{spinner: "⠋", runningAgents: 2, backgroundJobs: 1, watches: 1, unread: 4, status: "xai/grok-4.6 · 50k / 500k (10.0%)"}
	brand := " Agents ← "
	fullBadges := brand + "· ⠋ 2 working · 1 job · 1 watch · → 4 unread "

	system := lipgloss.Width(d.status)
	cases := []struct {
		width       int
		wantAbsent  []string
		wantPresent []string
	}{
		{lipgloss.Width(fullBadges) + 1 + system, nil, []string{"⠋ 2 working", "1 job", "1 watch", "→ 4 unread"}},
		{lipgloss.Width(brand+"· ⠋ 2 working · 1 job · → 4 unread ") + 1 + system, []string{"1 watch"}, []string{"⠋ 2 working", "1 job", "→ 4 unread"}},
		{lipgloss.Width(brand+"· ⠋ 2 working · → 4 unread ") + 1 + system, []string{"1 job", "1 watch"}, []string{"⠋ 2 working", "→ 4 unread"}},
		{lipgloss.Width(brand+"· → 4 unread ") + 1 + system, []string{"⠋ 2 working", "1 job", "1 watch"}, []string{"→ 4 unread"}},
		{lipgloss.Width(brand+"· → 4 unread ") + system, []string{"⠋ 2 working", "1 job", "1 watch", "→ 4 unread"}, nil},
	}
	for _, tc := range cases {
		d.width = tc.width
		plain := xansi.Strip(renderFooter(d))
		if !strings.Contains(plain, d.status) {
			t.Fatalf("width %d: status truncated before badges dropped: %q", tc.width, plain)
		}
		for _, absent := range tc.wantAbsent {
			if strings.Contains(plain, absent) {
				t.Fatalf("width %d: badge %q should have been dropped: %q", tc.width, absent, plain)
			}
		}
		for _, present := range tc.wantPresent {
			if !strings.Contains(plain, present) {
				t.Fatalf("width %d: badge %q dropped too early: %q", tc.width, present, plain)
			}
		}
		if lipgloss.Height(renderFooter(d)) != 1 {
			t.Fatalf("width %d: footer not single-row", tc.width)
		}
	}

	// Once every badge is gone the system message itself truncates.
	d.width = lipgloss.Width(brand) + 10
	plain := xansi.Strip(renderFooter(d))
	if !strings.Contains(plain, "…") || strings.Contains(plain, d.status) {
		t.Fatalf("status should truncate last: %q", plain)
	}
}

// completionColorANSI is what the truecolor completion accent (#4eba65,
// Claude Code's success green) downgrades to under the ANSI256 profile the
// tests force; attentionColorANSI is the same for the warning amber #ffc107.
const (
	completionColorANSI = "71"
	attentionColorANSI  = "214"
)

// A copy confirmation flashes in-place and does not toast over the transcript or leak into chrome.
func TestCopyNoticeFlashesInPlaceAndDoesNotToast(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	now := time.Now()
	m := testModel()
	m.width, m.height = 80, 24
	m.status = "Copied 42 characters"
	m.statusChangedAt = now
	m.resize()
	bar := renderTopBar(m.topBarData())
	if strings.Contains(xansi.Strip(bar), "Copied 42 characters") {
		t.Fatalf("copy notice leaked into the navbar: %q", bar)
	}
	view := m.View()
	if strings.Contains(xansi.Strip(view), "Copied 42 characters") {
		t.Fatalf("copy confirmation must not toast over transcript: %q", xansi.Strip(view))
	}
	footer := renderFooter(m.footerData(now))
	if strings.Contains(xansi.Strip(footer), "Copied 42 characters") {
		t.Fatalf("copy notice leaked into the footer: %q", footer)
	}
}

func TestWorkingPillRendersAtEndSoStablePillsDoNotShift(t *testing.T) {
	base := footerData{
		width:          120,
		backgroundJobs: 1,
		watches:        2,
		unread:         1,
	}
	idleLine := xansi.Strip(renderFooter(base))

	working := base
	working.runningAgents = 2
	workingLine := xansi.Strip(renderFooter(working))

	for _, token := range []string{"1 job", "2 watches", "→ 1 unread"} {
		idleCol := strings.Index(idleLine, token)
		workCol := strings.Index(workingLine, token)
		if idleCol < 0 || idleCol != workCol {
			t.Fatalf("pill %q shifted when working appeared: idle=%d work=%d\nidle: %q\nwork: %q", token, idleCol, workCol, idleLine, workingLine)
		}
	}
	if strings.Index(workingLine, "2 working") < strings.Index(workingLine, "→ 1 unread") {
		t.Fatalf("expected working pill at end of pills, got %q", workingLine)
	}
}
