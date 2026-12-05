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

// Regression: live transcripts carry assistant rows as "Brood" (fromAPI and
// the streaming path), never "assistant"; /copy against a real conversation
// must find them.
func TestCopyFindsBroodRoleAssistantReplies(t *testing.T) {
	m := testModel()
	m.loading = false
	m.messages = []message{
		{role: "You", body: "hi"},
		{role: "Brood", body: "hello there"},
	}
	m.composer.SetValue("/copy")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.status != "Copied 11 characters" {
		t.Fatalf("/copy against a Brood-role transcript: status = %q", got.status)
	}
	if got.copyFlashSurface != copyFlashTranscript {
		t.Fatalf("copy must flash the transcript, surface = %q", got.copyFlashSurface)
	}
}

func TestCtrlYCopiesTheLastAssistantReply(t *testing.T) {
	m := testModel()
	m.loading = false
	m.messages = []message{{role: "Brood", body: "reply body"}}

	next, cmd, consumed := m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlY})
	if !consumed || next.status != "Copied 10 characters" {
		t.Fatalf("ctrl+y consumed=%v status=%q", consumed, next.status)
	}
	if next.copyFlashSurface != copyFlashTranscript || cmd == nil {
		t.Fatalf("ctrl+y must start a transcript flash (surface=%q cmd=%v)", next.copyFlashSurface, cmd)
	}
}

func TestCopyCodeCopiesTheLastFencedBlock(t *testing.T) {
	m := testModel()
	m.loading = false
	m.messages = []message{{role: "Brood", body: "First:\n```go\nfmt.Println(1)\n```\nThen:\n```elixir\nIO.puts(1)\nIO.puts(2)\n```\ndone"}}

	m.composer.SetValue("/copy code")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.status != "Copied code block (2 lines)" {
		t.Fatalf("/copy code status = %q", got.status)
	}

	got.messages = []message{{role: "Brood", body: "no fences here"}}
	got.composer.SetValue("/copy code")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	if status := updated.(model).status; status != "No code block in the last response" {
		t.Fatalf("fence-free /copy code status = %q", status)
	}
}

func TestCopyURLCopiesTheNewestTranscriptURL(t *testing.T) {
	m := testModel()
	m.loading = false
	m.messages = []message{
		{role: "Brood", body: "older https://example.com/old"},
		{role: "You", body: "see https://example.com/a and (https://example.com/b)."},
	}
	m.composer.SetValue("/copy url")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.status != "Copied https://example.com/b" {
		t.Fatalf("/copy url status = %q", got.status)
	}

	got.messages = nil
	got.composer.SetValue("/copy url")
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	if status := updated.(model).status; status != "No URL in the transcript" {
		t.Fatalf("empty /copy url status = %q", status)
	}
}

func TestLastCodeBlockExtraction(t *testing.T) {
	if _, ok := lastCodeBlock("plain prose"); ok {
		t.Fatal("prose has no code block")
	}
	block, ok := lastCodeBlock("```\na\nb\n```")
	if !ok || block != "a\nb" {
		t.Fatalf("single block = %q ok=%v", block, ok)
	}
	block, _ = lastCodeBlock("```go\nfirst\n```\ntext\n```sh\nlast\n```")
	if block != "last" {
		t.Fatalf("expected the final block, got %q", block)
	}
}

// The copy flash inverts the copied element for its whole 300ms life and only
// the tick that belongs to the newest copy may clear it.
func TestCopyFlashLifecycle(t *testing.T) {
	restore := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	defer lipgloss.SetColorProfile(restore)

	m := testModel()
	m.loading = false
	m.width, m.height = 80, 24
	m.messages = []message{{role: "Brood", body: "flash me"}}
	m.resize()

	cmd := m.copyLastAssistant()
	if cmd == nil || m.copyFlashSurface != copyFlashTranscript {
		t.Fatalf("copy must start a flash (surface=%q)", m.copyFlashSurface)
	}
	row := m.renderTranscriptEntry(m.messages[0])
	if !strings.Contains(row, "\x1b[7m") {
		t.Fatalf("flashed row must render reverse-video: %q", row)
	}

	// A second copy renews the flash; the first copy's expiry must not end it.
	staleGen := m.copyFlashGen
	_ = m.copyLastAssistant()
	next, _ := m.handleCopyFlashExpired(copyFlashExpiredMsg{gen: staleGen})
	if next.copyFlashSurface != copyFlashTranscript {
		t.Fatal("a stale expiry tick cleared a newer flash")
	}

	next, _ = next.handleCopyFlashExpired(copyFlashExpiredMsg{gen: next.copyFlashGen})
	if next.copyFlashSurface != copyFlashNone {
		t.Fatalf("flash did not clear on its own expiry, surface = %q", next.copyFlashSurface)
	}
	row = next.renderTranscriptEntry(next.messages[0])
	if strings.Contains(xansi.Strip(row), "\x1b[7m") {
		t.Fatalf("cleared flash still renders reversed: %q", row)
	}
}

func TestCtrlOCopiesTheSelectedAgentRow(t *testing.T) {
	m := testModel()
	m.loading = false
	m.showAgentList = true
	m.agents = []agentSummary{{ID: "agent-xyz", Name: "worker", Status: "idle"}}
	m.selectedAgent = 0

	next, cmd, consumed := m.handleAgentListKey(tea.KeyMsg{Type: tea.KeyCtrlO})
	if !consumed || next.status != "Copied agent id agent-xyz" {
		t.Fatalf("agent row copy consumed=%v status=%q", consumed, next.status)
	}
	if next.copyFlashSurface != copyFlashAgentRow || cmd == nil {
		t.Fatalf("agent row copy must flash the row (surface=%q)", next.copyFlashSurface)
	}
}

func TestCtrlOCopiesTheSelectedModelRow(t *testing.T) {
	m := testModel()
	m.loading = false
	m.showModelList = true
	m.selectedModel = 0

	choices := m.pickerChoices()
	if len(choices) == 0 {
		t.Skip("test model exposes no picker choices")
	}
	next, cmd := m.handleModelListKey(tea.KeyMsg{Type: tea.KeyCtrlO})
	want := "Copied model " + modelKey(choices[0].provider, choices[0].name)
	if next.status != want {
		t.Fatalf("model row copy status = %q, want %q", next.status, want)
	}
	if next.copyFlashSurface != copyFlashModelRow || cmd == nil {
		t.Fatalf("model row copy must flash the row (surface=%q)", next.copyFlashSurface)
	}
}

func TestCtrlOCopiesTheSelectedSettingsValue(t *testing.T) {
	m := testModel()
	m.loading = false
	m.showSettings = true
	m.defaultPermissionMode = "allow_all"
	m.settingsSelected = settingsPermissionMode

	next, cmd := m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyCtrlO})
	if next.status != "Copied Allow all" {
		t.Fatalf("settings value copy status = %q", next.status)
	}
	if next.copyFlashSurface != copyFlashSettingsRow || cmd == nil {
		t.Fatalf("settings copy must flash the row (surface=%q)", next.copyFlashSurface)
	}
}

// Copy confirmations decay from the footer's system slot in copyNoticeTTL;
// every other transient notice keeps the longer statusNoticeTTL.
func TestCopyNoticesUseTheShorterTTLClass(t *testing.T) {
	m := testModel()
	m.loading = false
	now := time.Now()

	m.status = "Copied 42 characters"
	m.statusChangedAt = now.Add(-copyNoticeTTL + time.Second)
	if system, _ := m.systemSlot(now); system != m.status {
		t.Fatalf("fresh copy notice missing from system slot: %q", system)
	}
	m.statusChangedAt = now.Add(-copyNoticeTTL - time.Second)
	if system, _ := m.systemSlot(now); system == m.status {
		t.Fatal("copy notice outlived copyNoticeTTL")
	}

	// Any ordinary command feedback keeps the longer TTL.
	m.status = "Fast Mode on"
	m.statusChangedAt = now.Add(-copyNoticeTTL - time.Second)
	if system, _ := m.systemSlot(now); system != m.status {
		t.Fatalf("non-copy notice must keep the %v TTL: %q", statusNoticeTTL, system)
	}
}

// Typing "/copy" lists its registers in the command menu.
func TestCopyCommandMenuListsRegisters(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/copy")
	names := make([]string, 0)
	for _, suggestion := range m.commandSuggestions() {
		names = append(names, suggestion.name)
	}
	joined := strings.Join(names, " ")
	if !strings.Contains(joined, "/copy code") || !strings.Contains(joined, "/copy url") {
		t.Fatalf("command menu missing copy registers: %v", names)
	}
}
