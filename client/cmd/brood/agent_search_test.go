package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestCtrlKOpensFocusedAgentSearchThroughCommandPath(t *testing.T) {
	m := testModel()
	m.loading = false
	m.width, m.height = 80, 24
	m.resize()
	m.composer.SetValue("keep this draft")
	m.agents = []agentSummary{{ID: "one", Name: "planner", Status: "idle"}}

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyCtrlK})
	searching := updated.(model)
	if !searching.showAgentSearch || !searching.agentSearch.Focused() {
		t.Fatalf("ctrl+k should focus agent search: open=%t focused=%t", searching.showAgentSearch, searching.agentSearch.Focused())
	}
	if searching.composer.Value() != "" {
		t.Fatalf("ctrl+k should clear the composer like a submitted slash command, got %q", searching.composer.Value())
	}

	updated, _ = searching.Update(tea.KeyMsg{Type: tea.KeyCtrlK})
	closed := updated.(model)
	if closed.showAgentSearch || !closed.composer.Focused() {
		t.Fatalf("a second ctrl+k should return focus to the composer: open=%t composer=%t", closed.showAgentSearch, closed.composer.Focused())
	}
}

func TestAgentSearchFiltersNameAndDescriptionCaseInsensitively(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "one", Name: "Release Captain", Description: "Coordinates deploys", Status: "idle"},
		{ID: "two", Name: "storage", Description: "Owns the DATABASE migrations", Status: "inactive", Archived: true},
		{ID: "three", Name: "docs", Description: "Writes guides", Status: "idle"},
	}
	m.agentSearch.SetValue("database")
	m.clampAgentSearchSelection()

	matches := m.agentSearchEntries()
	if len(matches) != 1 || matches[0] != 1 {
		t.Fatalf("description search matches = %v, want archived database agent", matches)
	}

	m.agentSearch.SetValue("CAPTAIN")
	m.clampAgentSearchSelection()
	matches = m.agentSearchEntries()
	if len(matches) != 1 || matches[0] != 0 {
		t.Fatalf("case-insensitive name search matches = %v, want release captain", matches)
	}
}

func TestAgentSearchViewUsesSharedPinnedChromeAndTextbox(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.agents = []agentSummary{{ID: "one", Name: "planner", Description: "Plans product work", Status: "idle"}}
	m.showAgentSearch = true
	m.agentSearch.Focus()

	view := xansi.Strip(m.agentSearchView())
	lines := strings.Split(view, "\n")
	if len(lines) != m.contentHeight() {
		t.Fatalf("search view is %d lines, want %d", len(lines), m.contentHeight())
	}
	if !strings.Contains(view, "Search agents by name or description") {
		t.Fatalf("search textbox placeholder missing from view: %q", view)
	}
	if last := lines[len(lines)-1]; !strings.HasPrefix(last, "Agents ←") {
		t.Fatalf("search navbar is not pinned to bottom: %q", last)
	}
}

func TestAgentSearchViewShowsTemplateModelAndSkipsTemplateBoilerplate(t *testing.T) {
	m := testModel()
	m.width, m.height = 140, 24
	m.resize()
	m.agents = []agentSummary{
		{
			ID:                      "w-1",
			Name:                    "cdr-implementer",
			Template:                "implementer",
			Description:             "Implements a scoped change and verifies it with tests.",
			DescriptionFromTemplate: true,
			Preview:                 "Tuning sorcerer cooldowns",
			Model:                   "claude-opus-5-5",
			Effort:                  "high",
			Status:                  "idle",
		},
	}
	m.showAgentSearch = true
	m.agentSearch.Focus()

	view := xansi.Strip(m.agentSearchView())
	for _, want := range []string{"[implementer]", "claude-opus-5-5 · high", "Tuning sorcerer cooldowns"} {
		if !strings.Contains(view, want) {
			t.Fatalf("missing %q in search view:\n%s", want, view)
		}
	}
	if strings.Contains(view, "Implements a scoped change and verifies it with tests.") {
		t.Fatalf("search view repeated template boilerplate:\n%s", view)
	}
}

func TestAgentSearchNavigationOpensFilteredSelection(t *testing.T) {
	m := testModel()
	m.agents = []agentSummary{
		{ID: "one", Name: "alpha", Description: "frontend", Status: "idle"},
		{ID: "two", Name: "beta", Description: "backend", Status: "idle"},
	}
	m.showAgentSearch = true
	m.agentSearch.SetValue("back")
	m.clampAgentSearchSelection()

	opened, cmd := m.handleAgentSearchKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil || opened.activeAgentID != "two" || opened.showAgentSearch {
		t.Fatalf("enter should open filtered agent: active=%q search=%t cmd=%v", opened.activeAgentID, opened.showAgentSearch, cmd != nil)
	}
}

func TestFindCommandOpensTheSameFocusedAgentSearchAsCtrlK(t *testing.T) {
	shortcutBase := testModel()
	shortcutBase.loading = false
	shortcutBase.width, shortcutBase.height = 80, 24
	shortcutBase.resize()
	shortcutBase.agents = []agentSummary{{ID: "one", Name: "planner", Status: "idle"}}
	shortcutUpdate, _ := shortcutBase.Update(tea.KeyMsg{Type: tea.KeyCtrlK})
	shortcut := shortcutUpdate.(model)

	commandBase := testModel()
	commandBase.loading = false
	commandBase.width, commandBase.height = 80, 24
	commandBase.resize()
	commandBase.agents = []agentSummary{{ID: "one", Name: "planner", Status: "idle"}}
	commandBase.composer.SetValue("/find")
	commandUpdate, _ := commandBase.Update(tea.KeyMsg{Type: tea.KeyEnter})
	command := commandUpdate.(model)

	if !command.showAgentSearch || !command.agentSearch.Focused() {
		t.Fatalf("/find should focus agent search: open=%t focused=%t", command.showAgentSearch, command.agentSearch.Focused())
	}
	if command.composer.Value() != "" {
		t.Fatalf("/find should clear the submitted command, got %q", command.composer.Value())
	}
	if command.selectedAgent != shortcut.selectedAgent || command.agentSearch.Value() != shortcut.agentSearch.Value() {
		t.Fatalf("/find and ctrl+k initialized different searches: command selection=%d query=%q, shortcut selection=%d query=%q", command.selectedAgent, command.agentSearch.Value(), shortcut.selectedAgent, shortcut.agentSearch.Value())
	}
}

func TestFindAppearsInCommandMenu(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/fi")
	matches := m.commandSuggestions()
	if len(matches) != 1 || matches[0].name != "/find" {
		t.Fatalf("/fi matches = %#v, want only /find", matches)
	}
}

func TestCtrlKHonorsTheSameLoadingGuardAsSlashCommands(t *testing.T) {
	m := testModel()
	m.loading = true
	m.composer.SetValue("keep this draft")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlK})
	got := updated.(model)
	if cmd != nil || got.showAgentSearch || got.composer.Value() != "keep this draft" {
		t.Fatalf("ctrl+k bypassed command loading guard: open=%t composer=%q cmd=%v", got.showAgentSearch, got.composer.Value(), cmd != nil)
	}
}

func TestCtrlKDoesNotStackFinderOverAnotherCommandModal(t *testing.T) {
	m := testModel()
	m.loading = false
	m.showModelList = true

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlK})
	got := updated.(model)
	if cmd != nil || got.showAgentSearch || !got.showModelList {
		t.Fatalf("ctrl+k stacked finder over model picker: search=%t model=%t cmd=%v", got.showAgentSearch, got.showModelList, cmd != nil)
	}
}
