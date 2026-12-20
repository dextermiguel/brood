package main

import (
	"encoding/json"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func curatedTestModel() model {
	m := testModel()
	m.loading = false
	m.modelsLoaded = true
	m.modelAvailability = map[string]modelStatus{
		"codex/gpt-5.6-terra": {
			Provider: "codex", Model: "gpt-5.6-terra", Available: true,
			Pinned: true, FastMode: true,
			EffortLevels: []string{"low", "medium", "high", "xhigh"},
		},
		"xai/grok-4.5": {
			Provider: "xai", Model: "grok-4.5", Available: true,
			Pinned: true, EffortLevels: []string{"low", "medium", "high"},
		},
		"openrouter/moonshotai/kimi-k3": {
			Provider: "openrouter", Model: "moonshotai/kimi-k3", Available: true,
			Pinned: true, EffortLevels: []string{"low", "high", "xhigh"},
		},
		"openrouter/qwen/qwen-max": {
			Provider: "openrouter", Model: "qwen/qwen-max", Available: true,
		},
		"openai/gpt-5.2-mini": {
			Provider: "openai", Model: "gpt-5.2-mini", Available: true,
		},
	}
	return m
}

func choiceNames(choices []modelChoice) []string {
	names := make([]string, 0, len(choices))
	for _, c := range choices {
		names = append(names, modelKey(c.provider, c.name))
	}
	return names
}

func hasChoice(choices []modelChoice, provider, name string) bool {
	for _, c := range choices {
		if c.provider == provider && c.name == name {
			return true
		}
	}
	return false
}

// A pinned Astra catalog entry stays in the default curated view; the user
// does not need the show-all toggle to reach it.
func TestCatalogChoicesShowsPinnedAstraByDefault(t *testing.T) {
	m := curatedTestModel()
	m.modelAvailability["codex/gpt-6-astra"] = modelStatus{
		Provider: "codex", Model: "gpt-6-astra", Available: true,
		Pinned: true, EffortLevels: []string{"low", "medium", "high", "xhigh", "max"},
	}
	choices := m.catalogChoices()
	if !hasChoice(choices, "codex", "gpt-6-astra") {
		t.Fatalf("pinned Astra missing from default view: %v", choiceNames(choices))
	}
	if hasChoice(choices, "openrouter", "qwen/qwen-max") {
		t.Fatalf("unpinned models should stay hidden: %v", choiceNames(choices))
	}
}

// The default picker view lists only the curated (pinned) set; the rest stay
// selectable behind the tab toggle.
func TestCatalogChoicesShowsOnlyPinnedByDefault(t *testing.T) {
	m := curatedTestModel()
	choices := m.catalogChoices()
	if !hasChoice(choices, "codex", "gpt-5.6-terra") || !hasChoice(choices, "openrouter", "moonshotai/kimi-k3") {
		t.Fatalf("pinned models missing: %v", choiceNames(choices))
	}
	if hasChoice(choices, "openrouter", "qwen/qwen-max") || hasChoice(choices, "openai", "gpt-5.2-mini") {
		t.Fatalf("unpinned models should be hidden: %v", choiceNames(choices))
	}
	if m.hiddenModelCount() != 2 {
		t.Fatalf("hiddenModelCount = %d, want 2", m.hiddenModelCount())
	}
}

func TestCatalogChoicesTabRevealsAllModels(t *testing.T) {
	m := curatedTestModel()
	m.showModelList = true
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyTab})
	got := updated.(model)
	if !got.showAllModels {
		t.Fatal("tab should reveal the full catalog")
	}
	choices := got.catalogChoices()
	if !hasChoice(choices, "openrouter", "qwen/qwen-max") || !hasChoice(choices, "openai", "gpt-5.2-mini") {
		t.Fatalf("full catalog missing unpinned models: %v", choiceNames(choices))
	}
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyTab})
	back := updated.(model)
	if back.showAllModels {
		t.Fatal("second tab should restore the curated view")
	}
}

// Typing a filter searches the entire catalog, so hidden models remain
// reachable without the toggle.
func TestModelFilterSearchesHiddenModels(t *testing.T) {
	m := curatedTestModel()
	m.modelFilter = "qwen"
	choices := m.pickerChoices()
	if !hasChoice(choices, "openrouter", "qwen/qwen-max") {
		t.Fatalf("filter should reach hidden models: %v", choiceNames(choices))
	}
}

// Servers that predate pinned annotations mark nothing pinned; the picker must
// fall back to the full list instead of rendering empty.
func TestCatalogChoicesFallsBackWhenNothingPinned(t *testing.T) {
	m := curatedTestModel()
	for key, status := range m.modelAvailability {
		status.Pinned = false
		m.modelAvailability[key] = status
	}
	choices := m.catalogChoices()
	if len(choices) != len(m.modelAvailability) {
		t.Fatalf("expected full fallback list, got %v", choiceNames(choices))
	}
}

// Capability annotations surface in the row hint: fast tier and effort range.
func TestCatalogChoicesAnnotatesFastAndEffort(t *testing.T) {
	m := curatedTestModel()
	choices := m.catalogChoices()
	for _, c := range choices {
		if c.provider == "codex" && c.name == "gpt-5.6-terra" {
			if !strings.Contains(c.hint, "fast tier") {
				t.Fatalf("terra hint missing fast tier: %q", c.hint)
			}
			if !strings.Contains(c.hint, "effort low–xhigh") {
				t.Fatalf("terra hint missing effort range: %q", c.hint)
			}
			return
		}
	}
	t.Fatal("terra not in choices")
}

// The hidden-count hint renders in the curated view and flips wording once
// everything is shown.
func TestModelListViewShowsHiddenCountHint(t *testing.T) {
	m := curatedTestModel()
	m.showModelList = true
	view := m.modelListView()
	if !strings.Contains(view, "2 more models hidden") {
		t.Fatalf("curated view missing hidden-count hint")
	}
	m.showAllModels = true
	view = m.modelListView()
	if !strings.Contains(view, "showing all models") {
		t.Fatalf("all-models view missing toggle hint")
	}
}

func curatedRecordingModel() (model, *recordingWriter) {
	m, writer := recordingModel()
	seed := curatedTestModel()
	m.loading = false
	m.modelsLoaded = true
	m.modelAvailability = seed.modelAvailability
	return m, writer
}

func TestModelListCtrlPPinsUnpinnedModelAndSendsRPC(t *testing.T) {
	m, writer := curatedRecordingModel()
	m.width, m.height = 100, 24
	m.resize()
	m.showModelList = true
	m.showAllModels = true

	choices := m.pickerChoices()
	targetIdx := -1
	for i, c := range choices {
		if c.provider == "openai" && c.name == "gpt-5.2-mini" {
			targetIdx = i
			break
		}
	}
	if targetIdx < 0 {
		t.Fatalf("openai/gpt-5.2-mini not found in all-models list: %v", choiceNames(choices))
	}
	m.selectedModel = targetIdx

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlP})
	got := updated.(model)
	if !got.modelAvailability["openai/gpt-5.2-mini"].Pinned {
		t.Fatal("ctrl+p should optimistically set Pinned=true on openai/gpt-5.2-mini")
	}
	if got.status != "Pinned gpt-5.2-mini" {
		t.Fatalf("status = %q, want %q", got.status, "Pinned gpt-5.2-mini")
	}

	view := got.modelListView()
	if !strings.Contains(view, "gpt-5.2-mini ★") {
		t.Fatalf("all-models view should show ★ next to pinned model:\n%s", view)
	}
	if !strings.Contains(view, "ctrl+p pin") {
		t.Fatalf("model picker footer should advertise ctrl+p pin:\n%s", view)
	}

	// Returning to curated view via Tab keeps the newly pinned model visible.
	tabUpdated, _ := got.Update(tea.KeyMsg{Type: tea.KeyTab})
	curated := tabUpdated.(model)
	if curated.showAllModels {
		t.Fatal("tab should return to curated view")
	}
	if !hasChoice(curated.catalogChoices(), "openai", "gpt-5.2-mini") {
		t.Fatalf("newly pinned model missing from curated view: %v", choiceNames(curated.catalogChoices()))
	}

	runCmd(cmd)
	rawReq := writer.requested("models.pin")
	if rawReq == "" {
		t.Fatal("expected models.pin request")
	}
	var req struct {
		ID     string `json:"id"`
		Method string `json:"method"`
		Params struct {
			Provider string `json:"provider"`
			Model    string `json:"model"`
			Pinned   bool   `json:"pinned"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(rawReq), &req); err != nil {
		t.Fatalf("unmarshal recorded request %q: %v", rawReq, err)
	}
	if req.Method != "models.pin" || req.Params.Provider != "openai" || req.Params.Model != "gpt-5.2-mini" || !req.Params.Pinned {
		t.Fatalf("recorded request = %+v, want models.pin openai/gpt-5.2-mini pinned=true", req)
	}
}

func TestModelListCtrlPUnpinsCuratedModelAndIgnoresUnknownMethodError(t *testing.T) {
	m, writer := curatedRecordingModel()
	m.showModelList = true
	choices := m.pickerChoices()
	if len(choices) == 0 {
		t.Fatal("expected curated choices")
	}
	first := choices[0]
	m.selectedModel = 0

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlP})
	got := updated.(model)
	key := modelKey(first.provider, first.name)
	if got.modelAvailability[key].Pinned {
		t.Fatalf("ctrl+p should optimistically unpin %s", key)
	}
	if got.status != "Unpinned "+first.name {
		t.Fatalf("status = %q, want %q", got.status, "Unpinned "+first.name)
	}
	if hasChoice(got.catalogChoices(), first.provider, first.name) {
		t.Fatalf("unpinned model %s should drop out of curated view", key)
	}

	runCmd(cmd)
	rawReq := writer.requested("models.pin")
	if rawReq == "" {
		t.Fatal("expected models.pin request")
	}
	var req struct {
		ID     string `json:"id"`
		Method string `json:"method"`
		Params struct {
			Provider string `json:"provider"`
			Model    string `json:"model"`
			Pinned   bool   `json:"pinned"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(rawReq), &req); err != nil {
		t.Fatalf("unmarshal recorded request %q: %v", rawReq, err)
	}
	if req.Method != "models.pin" || req.Params.Provider != first.provider || req.Params.Model != first.name || req.Params.Pinned {
		t.Fatalf("recorded request = %+v, want models.pin %s pinned=false", req, key)
	}

	// An older daemon returning "unknown method" for models.pin must not overwrite status.
	got.applyProtocol(protocolMessage{
		Type:   "response",
		ID:     req.ID,
		Result: json.RawMessage(`{"error":"unknown method: models.pin"}`),
	})
	if got.status != "Unpinned "+first.name {
		t.Fatalf("unknown method error overwrote status: %q", got.status)
	}
}

func TestCatalogChoicesFormatsPersistentSeparatelyFromEffortRange(t *testing.T) {
	m := testModel()
	m.modelsLoaded = true
	m.modelAvailability = map[string]modelStatus{
		modelKey("codex", "gpt-6.2-sol"): {
			Provider:     "codex",
			Model:        "gpt-6.2-sol",
			Available:    true,
			Hint:         "GPT-6.2 Sol",
			EffortLevels: []string{"low", "medium", "high", "xhigh", "persistent"},
		},
	}

	var hint string
	for _, choice := range m.catalogChoices() {
		if choice.provider == "codex" && choice.name == "gpt-6.2-sol" {
			hint = choice.hint
		}
	}
	if hint == "" {
		t.Fatalf("expected codex/gpt-6.2-sol choice in catalog")
	}
	if !strings.Contains(hint, "effort low–xhigh · persistent") {
		t.Fatalf("expected separate persistent badge in hint, got %q", hint)
	}
	if strings.Contains(hint, "low–persistent") {
		t.Fatalf("persistent must not be formatted as ordinal max: %q", hint)
	}
}
