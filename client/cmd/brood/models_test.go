package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestEmptyModelAvailabilityRendersAnEscapablePicker(t *testing.T) {
	m := testModel()
	m.loading = false
	m.modelsLoaded = true
	m.modelAvailability = map[string]modelStatus{}
	m.showModelList = true

	view := xansi.Strip(m.View())
	if !strings.Contains(view, "Model availability is still loading") || !strings.Contains(view, "esc to return") {
		t.Fatalf("empty picker view = %q", view)
	}
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	if updated.(model).showModelList {
		t.Fatal("escape should always leave an empty model picker")
	}
}

func TestModelAvailabilityHidesDisconnectedProvidersAndProvidesNoProviderGuidance(t *testing.T) {
	m := testModel()
	m.applyProtocol(protocolMessage{Type: "response", Result: json.RawMessage(`{"models":[{"provider":"openai","model":"gpt-5.2","available":false,"reason":"set OPENAI_API_KEY"},{"provider":"anthropic","model":"claude-sonnet-4-5","available":false,"reason":"set ANTHROPIC_API_KEY"},{"provider":"xai","model":"grok-4.5","available":false,"reason":"set XAI_API_KEY"},{"provider":"codex","model":"gpt-5.6-terra","available":true,"hint":"Codex"}]}`)})

	if hint := m.unavailableProviderHint(); hint != "" {
		t.Fatalf("partial availability should not surface the no-provider hint, got %q", hint)
	}
	picker := xansi.Strip(m.modelListView())
	if !strings.Contains(picker, "gpt-5.6-terra") || strings.Contains(picker, "gpt-5.2") || strings.Contains(picker, "OpenAI API") || strings.Contains(picker, "unavailable") {
		t.Fatalf("picker should only list connected providers: %q", picker)
	}

	m.applyProtocol(protocolMessage{Type: "response", Result: json.RawMessage(`{"models":[{"provider":"openai","model":"gpt-5.2","available":false,"reason":"set OPENAI_API_KEY"},{"provider":"anthropic","model":"claude-sonnet-4-5","available":false,"reason":"set ANTHROPIC_API_KEY"},{"provider":"xai","model":"grok-4.5","available":false,"reason":"set XAI_API_KEY"}]}`)})
	if hint := m.unavailableProviderHint(); !strings.Contains(hint, "OPENAI_API_KEY") || !strings.Contains(hint, "No provider configured") {
		t.Fatalf("no-provider hint = %q", hint)
	}
	picker = xansi.Strip(m.modelListView())
	if strings.Contains(picker, "gpt-5.2") || strings.Contains(picker, "❯ ") || !strings.Contains(picker, "No provider configured") {
		t.Fatalf("disconnected-only picker should hide providers and show guidance: %q", picker)
	}
}

func TestModelPickerUsesEveryModelReturnedByTheServer(t *testing.T) {
	m := testModel()
	m.applyProtocol(protocolMessage{Type: "response", Result: json.RawMessage(`{"models":[{"provider":"codex","model":"gpt-5.4","hint":"GPT-5.4","available":true},{"provider":"codex","model":"gpt-5.6-sol","hint":"GPT-5.6 Sol","available":true},{"provider":"anthropic","model":"claude-opus-5","hint":"Claude Opus 5","available":true}]}`)})

	choices := m.pickerChoices()
	if len(choices) != 3 || choices[0].name != "gpt-5.4" || choices[1].name != "gpt-5.6-sol" || choices[2].name != "claude-opus-5" {
		t.Fatalf("picker choices = %#v, want the complete server catalog", choices)
	}

	m.showModelList = true
	picker := xansi.Strip(m.modelListView())
	if !strings.Contains(picker, "gpt-5.4") || !strings.Contains(picker, "gpt-5.6-sol") || !strings.Contains(picker, "claude-opus-5") {
		t.Fatalf("live catalog picker = %q", picker)
	}
	if strings.Contains(picker, "gpt-5.6-terra") {
		t.Fatalf("picker must not retain bundled models absent from the server catalog: %q", picker)
	}
}

func TestCuratedModelPickerShowsDirectAnthropicModels(t *testing.T) {
	m := testModel()
	m.applyProtocol(protocolMessage{Type: "response", Result: json.RawMessage(`{"models":[{"provider":"codex","model":"gpt-5.6-sol","pinned":true,"available":true},{"provider":"anthropic","model":"claude-sonnet-5","hint":"Claude Sonnet 5","pinned":true,"available":true},{"provider":"openrouter","model":"other/model","pinned":false,"available":true}]}`)})

	choices := m.pickerChoices()
	if len(choices) != 2 {
		t.Fatalf("curated picker choices = %#v, want codex plus direct Anthropic", choices)
	}
	if got := choices[1]; got.provider != "anthropic" || got.name != "claude-sonnet-5" {
		t.Fatalf("direct Anthropic choice = %#v", got)
	}

	picker := xansi.Strip(m.modelListView())
	if !strings.Contains(picker, "Anthropic") || !strings.Contains(picker, "claude-sonnet-5") {
		t.Fatalf("direct Anthropic model missing from picker: %q", picker)
	}
}

func TestModelPickerWindowsLargeLiveCatalogAroundSelection(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 17
	m.modelsLoaded = true
	m.modelCatalog = make([]modelChoice, 20)
	m.modelAvailability = make(map[string]modelStatus, 20)
	for index := range m.modelCatalog {
		name := fmt.Sprintf("model-%02d", index)
		m.modelCatalog[index] = modelChoice{provider: "openrouter", name: name, hint: "live"}
		m.modelAvailability[modelKey("openrouter", name)] = modelStatus{Provider: "openrouter", Model: name, Available: true}
	}
	m.selectedModel = 15

	picker := xansi.Strip(m.modelListView())
	if !strings.Contains(picker, "model-15") || !strings.Contains(picker, "model-10") {
		t.Fatalf("windowed picker must retain the selected model and an above indicator: %q", picker)
	}
	if strings.Contains(picker, "model-00") {
		t.Fatalf("windowed picker must not render distant rows: %q", picker)
	}
}

func TestModelPickerSearchesLiveCatalogAndUsesOneLineRows(t *testing.T) {
	m := testModel()
	m.modelsLoaded = true
	m.modelAvailability = map[string]modelStatus{
		modelKey("codex", "gpt-5.6-sol"):             {Provider: "codex", Model: "gpt-5.6-sol", Hint: "Codex", Available: true},
		modelKey("anthropic", "claude-opus-5"):       {Provider: "anthropic", Model: "claude-opus-5", Hint: "Claude", Available: true},
		modelKey("openrouter", "openai/gpt-5.6-sol"): {Provider: "openrouter", Model: "openai/gpt-5.6-sol", Hint: "Router", Available: true},
	}
	m.showModelList = true

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("sol")})
	m = updated.(model)
	if m.modelFilter != "sol" || len(m.pickerChoices()) != 2 {
		t.Fatalf("search filter=%q choices=%#v", m.modelFilter, m.pickerChoices())
	}
	picker := xansi.Strip(m.modelListView())
	if !strings.Contains(picker, "filter: sol") || !strings.Contains(picker, "gpt-5.6-sol") || strings.Contains(picker, "claude-opus-5") {
		t.Fatalf("search picker = %q", picker)
	}
	if strings.Contains(picker, "\n   Codex") || strings.Contains(picker, "\n   Router") {
		t.Fatalf("models must render as one-line rows: %q", picker)
	}
}

func TestModelPickerPreservesTheChoiceProvider(t *testing.T) {
	// Derived from the bundled catalog rather than pinned to a version: the
	// behaviour under test is that the picker reopens on the pair the
	// conversation is already using, whichever xAI model that happens to be.
	var xaiChoice modelChoice
	for _, choice := range modelChoices {
		if choice.provider == "xai" {
			xaiChoice = choice
			break
		}
	}
	if xaiChoice.name == "" {
		t.Fatal("the bundled catalog offers no xAI model")
	}

	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.provider, m.model = xaiChoice.provider, xaiChoice.name
	m.composer.SetValue("/model")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	picker := updated.(model)
	if modelChoices[picker.selectedModel] != xaiChoice {
		t.Fatalf("picker selection = %#v, want %#v", modelChoices[picker.selectedModel], xaiChoice)
	}

	updated, cmd := picker.Update(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil || updated.(model).showModelList {
		t.Fatal("applying the xAI choice should close the picker and issue agents.update")
	}
}

func TestModelCommandOpensPickerPreselectingTheCurrentModel(t *testing.T) {
	m := testModel()
	m.loading = false
	m.model = "gpt-5.6-luna"
	m.composer.SetValue("/model")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.showModelList {
		t.Fatal("/model should open the model picker")
	}
	if modelChoices[got.selectedModel].name != "gpt-5.6-luna" {
		t.Fatalf("selectedModel = %d, want the current model preselected", got.selectedModel)
	}

	updated, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	applied := updated.(model)
	if applied.showModelList || cmd == nil {
		t.Fatal("enter should close the picker and send agents.update")
	}
}

func TestTypedModelCommandMarksTheAcceptedSwitchAsTheGlobalDefault(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.provider, m.model = "codex", "gpt-5.6-sol"
	m.composer.SetValue("/model codex/gpt-5.6-terra")

	got, cmd, handled := m.runSlashCommand(m.composer.Value())
	if !handled || cmd == nil || got.status != "Switching to gpt-5.6-terra…" {
		t.Fatalf("switch = handled:%t status:%q cmd:%v", handled, got.status, cmd != nil)
	}
	cmd()

	request := writer.requested("agents.update")
	if request == "" || !strings.Contains(request, `"agent_id":"agent-1"`) ||
		!strings.Contains(request, `"provider":"codex"`) ||
		!strings.Contains(request, `"model":"gpt-5.6-terra"`) ||
		!strings.Contains(request, `"set_default":true`) {
		t.Fatalf("agents.update request = %q", request)
	}
}

func TestTypedModelCommandWithoutAConversationUpdatesTheDefaultDirectly(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.composer.SetValue("/model codex/gpt-5.6-terra")

	got, cmd, handled := m.runSlashCommand(m.composer.Value())
	if !handled || cmd == nil || got.activeAgentID != "" {
		t.Fatalf("blank switch = handled:%t agent:%q cmd:%v", handled, got.activeAgentID, cmd != nil)
	}
	if got.defaultProvider != "codex" || got.defaultModel != "gpt-5.6-terra" || got.model != "gpt-5.6-terra" {
		t.Fatalf("blank defaults = %s/%s active model=%q", got.defaultProvider, got.defaultModel, got.model)
	}
	cmd()

	if request := writer.requested("defaults.update"); request == "" ||
		!strings.Contains(request, `"provider":"codex"`) ||
		!strings.Contains(request, `"model":"gpt-5.6-terra"`) {
		t.Fatalf("defaults.update request = %q", request)
	}
	if request := writer.requested("agents.update"); request != "" {
		t.Fatalf("blank terminal must not update a missing agent: %q", request)
	}
}

func TestModelPickerSearchAcceptsSpaces(t *testing.T) {
	m := testModel()
	m.modelsLoaded = true
	m.modelAvailability = map[string]modelStatus{
		modelKey("openai", "gpt-5.6"): {Provider: "openai", Model: "gpt-5.6", Hint: "GPT 5.6", Available: true},
	}
	m.showModelList = true

	for _, key := range []tea.KeyMsg{
		{Type: tea.KeyRunes, Runes: []rune("GPT")},
		{Type: tea.KeySpace, Runes: []rune(" ")},
		{Type: tea.KeyRunes, Runes: []rune("5.6")},
	} {
		updated, _ := m.Update(key)
		m = updated.(model)
	}

	if m.modelFilter != "GPT 5.6" || len(m.pickerChoices()) != 1 {
		t.Fatalf("search filter=%q choices=%#v", m.modelFilter, m.pickerChoices())
	}
}

func TestClaudeModelSwitchRequiresChoiceWithoutCompatibleSession(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider, m.model = "codex", "gpt-5.6-sol"
	m.messages = []message{{role: "You", body: "existing turn"}, {role: "Brood", body: "existing reply"}}

	got, cmd := m.requestModelSwitch("claude_code", "claude-sonnet-5")
	if cmd != nil || !got.showClaudeSessionChoice || got.claudeChoiceModel != "claude-sonnet-5" {
		t.Fatalf("missing-session switch = modal:%t model:%q cmd:%v", got.showClaudeSessionChoice, got.claudeChoiceModel, cmd != nil)
	}
	view := xansi.Strip(got.claudeSessionChoiceView())
	if !strings.Contains(view, "Continue here") || !strings.Contains(view, "Start fresh") || !strings.Contains(view, "Cancel") {
		t.Fatalf("choice view = %q", view)
	}

	continued, cmd := got.handleClaudeSessionChoiceKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil || continued.showClaudeSessionChoice || !strings.Contains(continued.status, "Seeding") {
		t.Fatalf("continue choice = modal:%t status:%q cmd:%v", continued.showClaudeSessionChoice, continued.status, cmd != nil)
	}
}

func TestClaudeModelSwitchSkipsChoiceForEmptyConversation(t *testing.T) {
	for _, messages := range [][]message{
		nil,
		{{role: "Reasoning", body: "hidden internal row"}},
		{{role: "ToolSuccess", body: "hidden tool output"}},
		{{role: "You", body: "   "}},
	} {
		m := testModel()
		m.activeAgentID = "agent-1"
		m.provider, m.model = "codex", "gpt-5.6-sol"
		m.messages = messages

		got, cmd := m.requestModelSwitch("claude_code", "claude-sonnet-5")
		if cmd == nil || got.showClaudeSessionChoice {
			t.Fatalf("empty switch with messages %#v = modal:%t cmd:%v", messages, got.showClaudeSessionChoice, cmd != nil)
		}
	}
}

func TestClaudeModelSwitchCanStartFreshConversation(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider, m.model = "codex", "gpt-5.6-sol"
	m.messages = []message{{role: "You", body: "existing turn"}}

	got, _ := m.requestModelSwitch("claude_code", "claude-sonnet-5")
	got.claudeChoiceSelected = 1
	fresh, cmd := got.handleClaudeSessionChoiceKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil || fresh.showClaudeSessionChoice || fresh.pendingProvider != "claude_code" || fresh.pendingModel != "claude-sonnet-5" || !fresh.pendingModelDefault {
		t.Fatalf("fresh choice = modal:%t provider:%q model:%q global:%t cmd:%v", fresh.showClaudeSessionChoice, fresh.pendingProvider, fresh.pendingModel, fresh.pendingModelDefault, cmd != nil)
	}
	if !strings.Contains(fresh.status, "Starting a fresh conversation") {
		t.Fatalf("status = %q", fresh.status)
	}
}

func TestClaudeToClaudeModelSwitchSkipsSessionChoice(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider, m.model = "claude_code", "claude-sonnet-5"
	m.messages = []message{{role: "You", body: "existing turn"}}

	got, cmd := m.requestModelSwitch("claude_code", "claude-opus-5")
	if cmd == nil || got.showClaudeSessionChoice {
		t.Fatalf("claude-to-claude switch = modal:%t cmd:%v", got.showClaudeSessionChoice, cmd != nil)
	}
	if !strings.Contains(got.status, "Switching to claude-opus-5") {
		t.Fatalf("status = %q", got.status)
	}
}

func TestClaudeModelSwitchResumesCompatibleSessionWithoutPrompt(t *testing.T) {

	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider, m.model = "codex", "gpt-5.6-sol"
	m.messages = []message{{role: "You", body: "existing turn"}}
	m.claudeSessionCompatible = true
	m.claudeSessionModel = "claude-sonnet-5"

	got, cmd := m.requestModelSwitch("claude_code", "claude-sonnet-5")
	if cmd == nil || got.showClaudeSessionChoice {
		t.Fatalf("compatible switch = modal:%t cmd:%v", got.showClaudeSessionChoice, cmd != nil)
	}
}

func TestTypedClaudeModelCommandUsesSessionChoiceFlow(t *testing.T) {
	m := testModel()
	m.activeAgentID = "agent-1"
	m.provider, m.model = "codex", "gpt-5.6-sol"
	m.messages = []message{{role: "You", body: "existing turn"}}
	m.composer.SetValue("/model claude_code/claude-opus-5")

	got, cmd, handled := m.runSlashCommand(m.composer.Value())
	if !handled || cmd != nil || !got.showClaudeSessionChoice || got.claudeChoiceModel != "claude-opus-5" {
		t.Fatalf("typed switch = handled:%t modal:%t model:%q cmd:%v", handled, got.showClaudeSessionChoice, got.claudeChoiceModel, cmd != nil)
	}

	got.claudeChoiceSelected = 2
	cancelled, cmd := got.handleClaudeSessionChoiceKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd != nil || cancelled.pendingProvider != "" || cancelled.pendingModel != "" || cancelled.status != "Model switch cancelled" {
		t.Fatalf("cancel choice = provider:%q model:%q status:%q cmd:%v", cancelled.pendingProvider, cancelled.pendingModel, cancelled.status, cmd != nil)
	}
}

// Typing "/model grok" used to match nothing: argument completion required the
// typed text to be a prefix of "/model xai/grok-4.6", so a fragment in the
// middle of the model id hid every Grok row. The menu must surface any catalog
// entry whose argument contains the typed fragment.
func TestModelCommandMenuMatchesASubstringOfTheModelName(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/model grok")

	matches := m.commandSuggestions()
	if len(matches) == 0 {
		t.Fatal("/model grok offered no suggestions")
	}
	found := false
	for _, suggestion := range matches {
		if !strings.HasPrefix(suggestion.name, "/model ") {
			t.Fatalf("non-model suggestion leaked into the list: %#v", suggestion)
		}
		if !strings.Contains(strings.ToLower(suggestion.name), "grok") {
			t.Fatalf("suggestion does not contain the typed fragment: %q", suggestion.name)
		}
		if suggestion.name == "/model xai/grok-4.6" {
			found = true
		}
	}
	if !found {
		t.Fatalf("/model grok suggestions = %#v, want /model xai/grok-4.6 among them", matches)
	}
}

// Enter on a substring match must accept the highlighted row rather than
// treating "grok" as a bare model id (which defaulted to provider "codex").
func TestEnterOnPartialModelArgumentAcceptsTheHighlightedMatch(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/model grok")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	runCmd(cmd)

	if got.showModelList {
		t.Fatal("Enter on a matching /model fragment opened the picker instead of accepting the highlight")
	}
	if got.composer.Value() != "" {
		t.Fatalf("accepted command left the composer as %q", got.composer.Value())
	}
	request := writer.requested("agents.update")
	if request == "" || !strings.Contains(request, `"provider":"xai"`) || !strings.Contains(request, `"model":"grok-4.6"`) {
		t.Fatalf("Enter on /model grok request = %q, want a switch to xai/grok-4.6", request)
	}
}

// A typed fragment that is not an exact catalog key used to call
// requestModelSwitch("codex", "grok"). Open the picker filtered to that
// fragment instead, so the user can see every match.
func TestPartialModelArgumentOpensAFilteredPicker(t *testing.T) {
	m := testModel()
	m.loading = false

	got, cmd, handled := m.runSlashCommand("/model grok")
	if !handled || cmd != nil {
		t.Fatalf("partial /model = handled:%t cmd:%v, want a local picker open", handled, cmd != nil)
	}
	if !got.showModelList || got.modelFilter != "grok" {
		t.Fatalf("picker = show:%t filter:%q, want the grok filter", got.showModelList, got.modelFilter)
	}
	names := make([]string, 0)
	for _, choice := range got.pickerChoices() {
		names = append(names, modelKey(choice.provider, choice.name))
	}
	if len(names) == 0 {
		t.Fatal("filtered picker is empty")
	}
	for _, name := range names {
		if !strings.Contains(strings.ToLower(name), "grok") {
			t.Fatalf("filtered picker leaked %q", name)
		}
	}
}
