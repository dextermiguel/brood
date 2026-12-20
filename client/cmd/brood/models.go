package main

import (
	"fmt"
	"sort"
	"strconv"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

// Built-in provider models for the /model picker. `/model provider/model`
// remains available for an explicit model outside this bundled catalog.
type modelStatus struct {
	Provider     string `json:"provider"`
	Model        string `json:"model"`
	Available    bool   `json:"available"`
	Reason       string `json:"reason"`
	ContextLimit int    `json:"context_limit"`
	Hint         string `json:"hint"`
	// Curated-catalog annotations: pinned models are shown by default, the
	// rest hide behind the picker's tab toggle. Effort levels and fast-tier
	// support were researched ahead of time server-side.
	Pinned        bool     `json:"pinned"`
	EffortLevels  []string `json:"effort_levels"`
	DefaultEffort string   `json:"default_effort"`
	FastMode      bool     `json:"fast_mode"`
}

func modelKey(provider, name string) string { return provider + "/" + name }

type modelChoice struct{ provider, name, hint string }

// This bundled provider catalog mirrors the adapters shipped by this client.
// Selection always carries an explicit provider/model pair; it never guesses a
// provider from a bare model ID. A remote catalog can replace this later.
var modelChoices = []modelChoice{
	{"codex", "gpt-5.6-sol", "flagship balanced · ChatGPT subscription"},
	{"codex", "gpt-5.6-terra", "strongest reasoning · ChatGPT subscription"},
	{"codex", "gpt-5.6-luna", "fast and cheap · ChatGPT subscription"},
	{"codex", "gpt-6-astra", "newest flagship · ChatGPT subscription"},
	{"muse_code", "muse-spark-1.3", "flagship agentic coding · Muse Code"},
	{"muse_code", "muse-spark-1.3-contributor", "flagship agentic coding · Muse Code"},
	{"openai", "gpt-5.2", "OpenAI API · requires OPENAI_API_KEY"},
	{"anthropic", "claude-sonnet-5", "Anthropic API · requires ANTHROPIC_API_KEY"},
	{"google", "gemini-4-hydrogen", "Google AI Studio · requires GEMINI_API_KEY"},
	{"vertex", "gemini-2.5-pro", "Google Vertex AI · requires VERTEX_API_KEY"},
	{"zai", "glm-5.2", "Z.ai API · requires ZAI_API_KEY"},
	{"tinfoil", "kimi-k3-1-pro", "Tinfoil verified enclave · requires TINFOIL_API_KEY"},
	{"xai", "grok-4.6", "xAI API · requires XAI_API_KEY"},
	{"openrouter", "openai/gpt-5.2", "OpenRouter API · requires OPENROUTER_API_KEY"},
	{"teamorouter", "gpt-5.6-sol", "TeamoRouter · requires TEAMOROUTER_API_KEY"},
}

func providerLabel(id string) string {
	switch id {
	case "codex":
		return "OpenAI Codex"
	case "claude_code":
		return "Claude Code"
	case "muse_code":
		return "Muse Code"
	case "antigravity":
		return "Antigravity"
	case "openai":
		return "OpenAI API"
	case "anthropic":
		return "Anthropic"
	case "google":
		return "Google AI Studio"
	case "vertex":
		return "Google Vertex AI"
	case "zai":
		return "Z.ai"
	case "xai":
		return "xAI"
	case "openrouter":
		return "OpenRouter"
	case "teamorouter":
		return "TeamoRouter"
	case "fireworks":
		return "Fireworks"
	case "tinfoil":
		return "Tinfoil"
	case "ollama":
		return "Ollama"
	case "llamacpp":
		return "llama.cpp"
	case "typesafe":
		return "TypeSafe"
	default:
		return id
	}
}

func isLocalProvider(id string) bool {
	return id == "ollama" || id == "llamacpp"
}

// curatedOnly reports whether the picker should hide unpinned models: the
// default view shows the curated set, tab reveals everything, and a live
// filter always searches the full catalog. When the server predates pinned
// annotations (no pinned model at all) the full list stays visible.
func (m model) curatedOnly() bool {
	if m.showAllModels || strings.TrimSpace(m.modelFilter) != "" {
		return false
	}
	for _, status := range m.modelAvailability {
		if status.Pinned {
			return true
		}
	}
	return false
}

// hiddenModelCount is how many available models the curated view is hiding.
func (m model) hiddenModelCount() int {
	hidden := 0
	for _, status := range m.modelAvailability {
		if status.Available && !status.Pinned {
			hidden++
		}
	}
	return hidden
}

func formatEffortSummary(levels []string) string {
	ordinary := make([]string, 0, len(levels))
	hasPersistent := false
	for _, level := range levels {
		if level == "persistent" {
			hasPersistent = true
			continue
		}
		if level != "" {
			ordinary = append(ordinary, level)
		}
	}
	var parts []string
	switch len(ordinary) {
	case 0:
	case 1:
		parts = append(parts, "effort "+ordinary[0])
	default:
		parts = append(parts, "effort "+ordinary[0]+"–"+ordinary[len(ordinary)-1])
	}
	if hasPersistent {
		parts = append(parts, "persistent")
	}
	return strings.Join(parts, " · ")
}

func (m model) persistentCapability(provider, modelName string) (supported bool, known bool) {
	if provider != "codex" {
		return false, true
	}
	status, ok := m.modelAvailability[modelKey(provider, modelName)]
	if !ok || len(status.EffortLevels) == 0 {
		return false, false
	}
	for _, level := range status.EffortLevels {
		if level == "persistent" {
			return true, true
		}
	}
	return false, true
}

func (m model) restoreOrdinaryEffort(agentID, provider, modelName string) string {
	if m.savedOrdinaryEffort != nil {
		if saved := m.savedOrdinaryEffort[persistentRestoreKey(agentID, provider, modelName)]; isOrdinaryEffort(saved) {
			return saved
		}
	}
	if status, ok := m.modelAvailability[modelKey(provider, modelName)]; ok && isOrdinaryEffort(status.DefaultEffort) {
		return status.DefaultEffort
	}
	return "medium"
}

func persistentRestoreKey(agentID, provider, modelName string) string {
	return agentID + "|" + modelKey(provider, modelName)
}

func isOrdinaryEffort(value string) bool {
	switch value {
	case "low", "medium", "high", "xhigh", "max":
		return true
	default:
		return false
	}
}

func (m model) catalogChoices() []modelChoice {

	if !m.modelsLoaded {
		return modelChoices
	}
	if len(m.modelAvailability) == 0 {
		return nil
	}
	// Build the picker from the server catalog so live provider lists appear in full.
	providerOrder := []string{"codex", "claude_code", "muse_code", "openai", "anthropic", "google", "vertex", "zai", "xai", "openrouter", "teamorouter", "fireworks", "tinfoil", "ollama", "llamacpp"}
	curated := m.curatedOnly()
	grouped := map[string][]modelStatus{}
	seenProvider := map[string]bool{}
	for _, status := range m.modelAvailability {
		if !status.Available {
			continue
		}
		if curated && !status.Pinned {
			continue
		}
		grouped[status.Provider] = append(grouped[status.Provider], status)
		seenProvider[status.Provider] = true
	}
	for provider, statuses := range grouped {
		sort.SliceStable(statuses, func(i, j int) bool {
			return statuses[i].Model < statuses[j].Model
		})
		grouped[provider] = statuses
	}
	choices := make([]modelChoice, 0, len(m.modelAvailability))
	appendProvider := func(provider string) {
		for _, status := range grouped[provider] {
			hint := status.Hint
			if hint == "" {
				hint = providerLabel(provider)
			}
			if status.ContextLimit > 0 {
				hint = fmt.Sprintf("%s · %dk ctx", hint, status.ContextLimit/1000)
			}
			if status.FastMode {
				hint += " · fast tier"
			}
			if label := formatEffortSummary(status.EffortLevels); label != "" {
				hint += " · " + label
			}
			choices = append(choices, modelChoice{provider: status.Provider, name: status.Model, hint: hint})
		}
		delete(seenProvider, provider)
	}
	for _, provider := range providerOrder {
		if seenProvider[provider] {
			appendProvider(provider)
		}
	}
	extras := make([]string, 0, len(seenProvider))
	for provider := range seenProvider {
		extras = append(extras, provider)
	}
	sort.Strings(extras)
	for _, provider := range extras {
		appendProvider(provider)
	}
	return choices
}

// resolveModelArgument maps a typed /model argument onto exactly one catalog
// entry. "xai/grok-4.6" matches the pair; a bare unique model id ("grok-4.6")
// matches whichever provider offers it. Ambiguous or unknown fragments return
// false so the caller can open a filtered picker instead of guessing.
func (m model) resolveModelArgument(value string) (provider, model string, ok bool) {
	value = strings.TrimSpace(value)
	if value == "" {
		return "", "", false
	}
	if parts := strings.SplitN(value, "/", 2); len(parts) == 2 && parts[0] != "" && parts[1] != "" {
		// An explicit pair is a switch, even when the live catalog has not
		// arrived yet: the user named both sides, so there is nothing to guess.
		return parts[0], parts[1], true
	}
	var match modelChoice
	found := 0
	for _, choice := range m.catalogChoices() {
		if choice.name == value {
			match = choice
			found++
		}
	}
	if found == 1 {
		return match.provider, match.name, true
	}
	return "", "", false
}

func (m model) pickerChoices() []modelChoice {
	choices := m.catalogChoices()
	filter := strings.ToLower(strings.TrimSpace(m.modelFilter))
	if filter == "" {
		return choices
	}
	filtered := make([]modelChoice, 0, len(choices))
	for _, choice := range choices {
		haystack := strings.ToLower(strings.Join([]string{
			choice.provider,
			providerLabel(choice.provider),
			choice.name,
			choice.hint,
		}, " "))
		if strings.Contains(haystack, filter) {
			filtered = append(filtered, choice)
		}
	}
	return filtered
}

func (m *model) clampModelSelection() {
	maxIdx := len(m.pickerChoices()) - 1
	if maxIdx < 0 {
		m.selectedModel = 0
		return
	}
	if m.selectedModel > maxIdx {
		m.selectedModel = maxIdx
	}
	if m.selectedModel < 0 {
		m.selectedModel = 0
	}
}

func (m model) modelStatus(choice modelChoice) (modelStatus, bool) {
	status, ok := m.modelAvailability[modelKey(choice.provider, choice.name)]
	return status, ok
}

func (m model) catalogLimitFor(provider, name string) int {
	return m.modelContextLimit(modelChoice{provider: provider, name: name})
}

func (m model) modelContextLimit(choice modelChoice) int {
	if status, ok := m.modelStatus(choice); ok && status.ContextLimit > 0 {
		return status.ContextLimit
	}
	// Fallback for subscription models not returned by models.list.
	switch modelKey(choice.provider, choice.name) {
	case "anthropic/claude-sonnet-5":
		return 200_000
	case "openrouter/openai/gpt-5.2":
		return 128_000
	case "zai/glm-5.2", "tinfoil/kimi-k3-1-pro", "tinfoil/glm-5-3", "tinfoil/deepseek-v4-1-flash":
		return 1_000_000
	case "teamorouter/gpt-5.6-sol":
		return 1_050_000
	case "xai/grok-4.6":
		return 500_000
	case "openai/gpt-5.2", "codex/gpt-5.6-terra", "codex/gpt-5.6-luna":
		return 272_000
	default:
		return 0
	}
}

func (m model) unavailableProviderHint() string {
	if !m.modelsLoaded || len(m.modelAvailability) == 0 {
		return ""
	}
	// One reason per disconnected provider; hide those providers from the list.
	seen := map[string]bool{}
	reasons := make([]string, 0)
	available := 0
	for _, status := range m.modelAvailability {
		if status.Available {
			available++
			continue
		}
		if seen[status.Provider] {
			continue
		}
		seen[status.Provider] = true
		reason := status.Reason
		if reason == "" {
			reason = "configure credentials"
		}
		reasons = append(reasons, providerLabel(status.Provider)+": "+reason)
	}
	if available == 0 && len(reasons) > 0 {
		return "No provider configured — " + strings.Join(reasons, " · ")
	}
	return ""
}

// modelListView renders the /model picker inside the shared overlay frame: the
// grouped catalog sits above the bottom-pinned chrome, and the navbar carries
// the current provider/model on the right.
func (m *model) selectCurrentModel() {
	m.selectedModel = 0
	provider, name := m.provider, m.model
	if m.modelPickerFromSettings {
		provider, name = m.defaultProvider, m.defaultModel
	}
	for index, choice := range m.pickerChoices() {
		if choice.provider == provider && choice.name == name {
			m.selectedModel = index
			return
		}
	}
}

func (m model) modelListView() string {

	filterHint := "type to filter"
	if m.modelFilter != "" {
		filterHint = "filter: " + m.modelFilter + "▌"
	}
	hints := "↑/↓ select · enter · tab all · ctrl+p pin · ctrl+o copy · esc · " + filterHint
	current := ""
	if m.modelPickerFromSettings {
		if m.defaultProvider != "" || m.defaultModel != "" {
			current = m.defaultProvider + "/" + m.defaultModel
		} else {
			current = "default model"
		}
	} else if m.provider != "" || m.model != "" {
		current = m.provider + "/" + m.model
	}
	width := m.listWidth()
	choices := m.pickerChoices()
	if len(choices) == 0 {
		hint := ""
		switch {
		case strings.TrimSpace(m.modelFilter) != "" && len(m.catalogChoices()) > 0:
			hint = "No models match " + strconv.Quote(m.modelFilter) + ". Backspace to edit, esc to clear."
		case m.unavailableProviderHint() != "":
			hint = m.unavailableProviderHint()
		default:
			hint = "Model availability is still loading. Press esc to return, then try /model again."
		}
		return m.overlayFrame([]string{toolRunningStyle.Render(hint)}, 0, hints, "model", current)
	}
	rows := make([]string, 0, len(choices)+8)
	selectedRow, lastProvider := 0, ""
	for index, choice := range choices {
		if choice.provider != lastProvider {
			if lastProvider != "" {
				rows = append(rows, "")
			}
			rows = append(rows, userStyle.Render(providerLabel(choice.provider)))
			lastProvider = choice.provider
		}
		marker, style := "  ", hintStyle
		if index == m.selectedModel {
			marker, style = "❯ ", userStyle
			selectedRow = len(rows)
		}
		current := ""
		if m.modelPickerFromSettings {
			if choice.provider == m.defaultProvider && choice.name == m.defaultModel {
				current = " · current"
			}
		} else if choice.provider == m.provider && choice.name == m.model {
			current = " · current"
		}
		detail := choice.hint
		if status, known := m.modelStatus(choice); known && !status.Available {
			detail = "unavailable: " + status.Reason
			style = hintStyle
			marker = "  "
		}
		pinMark := ""
		if m.showAllModels {
			if status, known := m.modelStatus(choice); known && status.Pinned {
				pinMark = " ★"
			}
		}
		label := marker + choice.name + pinMark + current
		row := style.Render(label)
		if detail != "" {
			row += hintStyle.Render(" · " + detail)
		}
		rendered := xansi.Truncate(row, width, "…")
		if index == m.selectedModel && m.copyFlashSurface == copyFlashModelRow {
			rendered = flashReverse(rendered)
		}
		rows = append(rows, rendered)
	}
	if m.curatedOnly() {
		if hidden := m.hiddenModelCount(); hidden > 0 {
			rows = append(rows, "", hintStyle.Render(fmt.Sprintf("%d more models hidden · tab to show all · type to search all", hidden)))
		}
	} else if m.showAllModels {
		rows = append(rows, "", hintStyle.Render("showing all models · tab for the curated set"))
	}
	rows = append(rows, "", hintStyle.Render("/model provider/model for an explicit model"))

	return m.overlayFrame(rows, selectedRow, hints, "model", current)
}

func (m model) modelSwitchCmd(provider, modelName string, setDefault bool) tea.Cmd {
	params := map[string]any{"agent_id": m.activeAgentID, "provider": provider, "model": modelName}
	if setDefault {
		params["set_default"] = true
	}
	return requestCmd(m.backend, "agents.update", params)
}

func (m model) requestModelSwitch(provider, modelName string) (model, tea.Cmd) {
	// A blank terminal has no agent to update yet. Persist the selection now;
	// the first message will create a conversation seeded from this default.
	if m.activeAgentID == "" {
		m.provider, m.model = provider, modelName
		m.defaultProvider, m.defaultModel = provider, modelName
		m.status = "Default model " + provider + "/" + modelName
		return m, requestCmd(m.backend, "defaults.update", map[string]any{"provider": provider, "model": modelName})
	}

	// Switching between Claude Code models keeps the native session; the
	// entry choice only applies when arriving from another provider.
	if provider == "claude_code" && m.provider != "claude_code" && hasClaudeSeedHistory(m.messages) &&
		!(m.claudeSessionCompatible && m.claudeSessionModel == modelName) {
		m.showClaudeSessionChoice = true
		m.claudeChoiceSelected = 0
		m.claudeChoiceProvider = provider
		m.claudeChoiceModel = modelName
		m.showModelList = false
		m.showSettings = false
		m.status = "Choose how Claude Code should enter this conversation"
		return m, nil
	}
	m.status = "Switching to " + modelName + "…"
	return m, m.modelSwitchCmd(provider, modelName, true)
}

func hasClaudeSeedHistory(messages []message) bool {
	for _, entry := range messages {
		switch entry.role {
		case "You", "Peer", "Sent":
			if strings.TrimSpace(entry.body) != "" {
				return true
			}
		}
	}
	return false
}

func (m model) handleClaudeSessionChoiceKey(msg tea.KeyMsg) (model, tea.Cmd) {
	switch msg.Type {
	case tea.KeyUp:
		m.claudeChoiceSelected = max(0, m.claudeChoiceSelected-1)
	case tea.KeyDown:
		m.claudeChoiceSelected = min(2, m.claudeChoiceSelected+1)
	case tea.KeyEsc, tea.KeyLeft:
		m.showClaudeSessionChoice = false
		m.status = "Model switch cancelled"
	case tea.KeyEnter, tea.KeyRight:
		provider, modelName := m.claudeChoiceProvider, m.claudeChoiceModel
		m.showClaudeSessionChoice = false
		switch m.claudeChoiceSelected {
		case 0:
			m.status = "Seeding a new Claude Code session from this conversation…"
			return m, m.modelSwitchCmd(provider, modelName, true)
		case 1:
			m.pendingProvider, m.pendingModel = provider, modelName
			m.pendingModelDefault = true
			m.status = "Starting a fresh conversation with " + modelName + "…"
			return m, requestCmd(m.backend, "conversation.new", nil)
		default:
			m.status = "Model switch cancelled"
		}
	}
	return m, nil
}

func (m model) claudeSessionChoiceView() string {
	choices := []struct{ title, detail string }{
		{"Continue here", "seed a new Claude session with the current Brood Agent history"},
		{"Start fresh", "clear this conversation before switching to Claude Code"},
		{"Cancel", "keep the current provider and conversation"},
	}
	rows := make([]string, 0, len(choices)+2)
	rows = append(rows, bodyStyle.Render("No compatible Claude Code session exists for "+m.claudeChoiceModel+"."), "")
	selectedRow := 0
	for index, choice := range choices {
		marker := "  "
		style := hintStyle
		if index == m.claudeChoiceSelected {
			marker = "❯ "
			style = commandMatchStyle
			selectedRow = len(rows)
		}
		rows = append(rows, style.Render(marker+choice.title)+hintStyle.Render(" · "+choice.detail))
	}
	return m.overlayFrame(rows, selectedRow, "↑/↓ choose · enter confirm · esc cancel", "Claude Code session", m.claudeChoiceModel)
}

// handleModelListKey drives the /model picker overlay; every key is consumed
// while the overlay is open.
func (m model) handleModelListKey(msg tea.KeyMsg) (model, tea.Cmd) {
	switch msg.Type {
	case tea.KeyCtrlP:
		choices := m.pickerChoices()
		if len(choices) == 0 || m.selectedModel < 0 || m.selectedModel >= len(choices) {
			return m, nil
		}
		choice := choices[m.selectedModel]
		key := modelKey(choice.provider, choice.name)
		status, known := m.modelAvailability[key]
		if !known {
			status = modelStatus{Provider: choice.provider, Model: choice.name, Available: true}
		}
		nextPinned := !status.Pinned
		status.Pinned = nextPinned
		if m.modelAvailability == nil {
			m.modelAvailability = map[string]modelStatus{}
		}
		m.modelAvailability[key] = status
		m.clampModelSelection()
		if nextPinned {
			m.status = "Pinned " + choice.name
		} else {
			m.status = "Unpinned " + choice.name
		}
		return m, requestCmd(m.backend, "models.pin", map[string]any{
			"provider": choice.provider,
			"model":    choice.name,
			"pinned":   nextPinned,
		})
	case tea.KeyCtrlO:
		choices := m.pickerChoices()
		if len(choices) == 0 || m.selectedModel >= len(choices) {
			return m, nil
		}
		key := modelKey(choices[m.selectedModel].provider, choices[m.selectedModel].name)
		m.status = "Copied model " + key
		return m, tea.Batch(copyToClipboardCmd(key), m.startCopyFlash(copyFlashModelRow))
	case tea.KeyTab:
		// Toggle between the curated set and the full provider catalogs.
		m.showAllModels = !m.showAllModels
		m.clampModelSelection()
		return m, nil
	case tea.KeyUp:
		m.selectedModel = max(0, m.selectedModel-1)
		return m, nil
	case tea.KeyDown:
		m.selectedModel = min(len(m.pickerChoices())-1, m.selectedModel+1)
		return m, nil
	case tea.KeyLeft, tea.KeyEsc:
		if m.modelFilter != "" {
			m.modelFilter = ""
			m.clampModelSelection()
			return m, nil
		}
		m.showModelList = false
		if m.modelPickerFromSettings {
			m.showSettings = true
		}
		m.modelPickerFromSettings = false
		return m, nil
	case tea.KeyEnter, tea.KeyRight:
		choices := m.pickerChoices()
		if len(choices) == 0 {
			m.showModelList = false
			m.modelFilter = ""
			m.status = m.unavailableProviderHint()
			return m, nil
		}
		choice := choices[m.selectedModel]
		if status, known := m.modelStatus(choice); known && !status.Available {
			m.status = providerLabel(choice.provider) + " unavailable: " + status.Reason
			return m, nil
		}
		if limit := m.modelContextLimit(choice); limit > 0 && m.inputTokens > limit {
			m.status = fmt.Sprintf("context is %d tokens; %s/%s limit is %d", m.inputTokens, choice.provider, choice.name, limit)
			return m, nil
		}
		m.showModelList = false
		m.modelFilter = ""
		if m.modelPickerFromSettings {
			m.showSettings = true
			m.modelPickerFromSettings = false
			m.defaultProvider = choice.provider
			m.defaultModel = choice.name
			m.status = "Default model " + choice.provider + "/" + choice.name
			return m, requestCmd(m.backend, "defaults.update", map[string]any{"provider": choice.provider, "model": choice.name})
		}
		m.modelPickerFromSettings = false
		return m.requestModelSwitch(choice.provider, choice.name)
	case tea.KeyBackspace:
		if m.modelFilter != "" {
			r := []rune(m.modelFilter)
			m.modelFilter = string(r[:len(r)-1])
			m.clampModelSelection()
		}
		return m, nil
	case tea.KeyCtrlU:
		if m.modelFilter != "" {
			m.modelFilter = ""
			m.clampModelSelection()
		}
		return m, nil
	case tea.KeySpace:
		m.modelFilter += " "
		m.clampModelSelection()
		return m, nil
	case tea.KeyRunes:
		// Bare j/k still navigate while the filter is empty; any other
		// rune (or j/k once filtering) extends the query.
		if m.modelFilter == "" && string(msg.Runes) == "k" {
			m.selectedModel = max(0, m.selectedModel-1)
			return m, nil
		}
		if m.modelFilter == "" && string(msg.Runes) == "j" {
			m.selectedModel = min(len(m.pickerChoices())-1, m.selectedModel+1)
			return m, nil
		}
		m.modelFilter += string(msg.Runes)
		m.clampModelSelection()
		return m, nil
	default:
		return m, nil
	}
}
