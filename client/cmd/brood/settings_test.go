package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestSettingsCyclesAutomaticCompactRatio(t *testing.T) {
	writer := &recordingWriter{}
	m := testModel()
	m.backend.stdin = writer
	m.loading = false
	m.showSettings = true
	m.settingsSelected = settingsCompactRatio
	m.defaultCompactRatio = 0.8

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || compactPercent(got.defaultCompactRatio) != 85 || got.status != "Auto-compact at 85%" {
		t.Fatalf("auto-compact setting = ratio %v status %q cmd=%v", got.defaultCompactRatio, got.status, cmd != nil)
	}
	cmd()
	request := writer.requested("defaults.update")
	if !strings.Contains(request, `"compact_ratio":0.85`) {
		t.Fatalf("defaults.update request = %q", request)
	}
}

func TestSettingsDoesNotOpenAClassifierPicker(t *testing.T) {
	writer := &recordingWriter{}
	m := testModel()
	m.backend.stdin = writer
	m.loading = false
	m.activeAgentID = "agent-1"
	m.composer.SetValue("/settings")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.showSettings {
		t.Fatal("/settings should open settings")
	}
	if got.settingsSelected != settingsPermissionMode {
		t.Fatalf("settings should land on permission mode, got %d", got.settingsSelected)
	}
	for _, item := range settingsItems(got.settingsData()) {
		if item.label == "Classifier" {
			t.Fatal("settings must not list a classifier row")
		}
	}

	updated, cmd := got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.showModelList || got.modelPickerFromSettings {
		t.Fatalf("permission enter must not open a model picker: picker=%t origin=%t", got.showModelList, got.modelPickerFromSettings)
	}
	if cmd == nil {
		t.Fatal("permission enter should cycle and save")
	}
}

func TestSettingsCyclesPermissionMode(t *testing.T) {
	writer := &recordingWriter{}
	m := testModel()
	m.backend.stdin = writer
	m.loading = false
	m.defaultPermissionMode = "allow_all"
	m.permissionMode = "approve"
	m.showSettings = true
	m.settingsSelected = settingsPermissionMode
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if got.permissionMode != "approve" {
		t.Fatalf("active chat mode changed: %q", got.permissionMode)
	}
	if got.defaultPermissionMode != "approve" || cmd == nil || got.status != "Default permission mode approve" {
		t.Fatalf("defaultMode=%q status=%q cmd=%v", got.defaultPermissionMode, got.status, cmd != nil)
	}
	cmd()
	if len(writer.lines) != 1 || !strings.Contains(writer.lines[0], `"method":"defaults.update"`) ||
		!strings.Contains(writer.lines[0], `"permission_mode":"approve"`) {
		t.Fatalf("request = %v", writer.lines)
	}

	writer.lines = nil
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.defaultPermissionMode != "manual" || cmd == nil {
		t.Fatalf("cycle to manual defaultMode=%q cmd=%v", got.defaultPermissionMode, cmd != nil)
	}
	cmd()
	if !strings.Contains(writer.lines[0], `"permission_mode":"manual"`) {
		t.Fatalf("request = %v", writer.lines)
	}

	writer.lines = nil
	updated, cmd = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.defaultPermissionMode != "allow_all" || cmd == nil {
		t.Fatalf("cycle back defaultMode=%q cmd=%v", got.defaultPermissionMode, cmd != nil)
	}
	cmd()
	if !strings.Contains(writer.lines[0], `"permission_mode":"allow_all"`) {
		t.Fatalf("request = %v", writer.lines)
	}
}

func TestSettingsCredentialsRowOpensLoginAndReturns(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.showSettings = true
	m.settingsSelected = settingsProviderAccounts
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if cmd == nil || got.showSettings || !got.showLogin || !got.loginFromSettings {
		t.Fatalf("credentials row: settings=%t login=%t origin=%t cmd=%v", got.showSettings, got.showLogin, got.loginFromSettings, cmd != nil)
	}
	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEsc})
	got = updated.(model)
	if !got.showSettings || got.showLogin || got.loginFromSettings {
		t.Fatalf("login escape should return to settings: settings=%t login=%t origin=%t", got.showSettings, got.showLogin, got.loginFromSettings)
	}
}

func settingsItems(d settingsData) map[int]settingsLine {
	items := map[int]settingsLine{}
	for _, line := range d.lines {
		if line.kind == settingsLineItem {
			items[line.index] = line
		}
	}
	return items
}

func TestDefaultsFastModeOnlyFoldsIntoABlankConversation(t *testing.T) {
	blank := testModel()
	blank.activeAgentID = ""
	blank.fastMode = false
	blank.applyDefaults(defaultsPayload{Provider: "codex", Model: "gpt-5.6-sol", FastMode: true})
	if !blank.fastMode {
		t.Fatal("blank conversation did not adopt the durable Fast Mode default")
	}

	open := testModel()
	open.activeAgentID = "agent-1"
	open.fastMode = false
	open.applyDefaults(defaultsPayload{Provider: "codex", Model: "gpt-5.6-sol", FastMode: true})
	if open.fastMode {
		t.Fatal("defaults response overwrote the open conversation's Fast Mode")
	}
}

func TestSettingsDataDefaultsAndSelection(t *testing.T) {
	m := testModel()
	// Active chat values must not leak into the install-wide settings page.
	m.provider, m.model = "xai", "grok-4.5"
	m.effort, m.permissionMode = "xhigh", "approve"
	m.defaultProvider, m.defaultModel = "", ""
	m.defaultEffort, m.defaultPermissionMode = "", ""
	m.settingsSelected = settingsPermissionMode
	d := m.settingsData()
	items := settingsItems(d)
	if _, ok := items[settingsPermissionMode]; !ok {
		t.Fatal("permission mode row missing")
	}
	if items[settingsPermissionMode].detail != "Allow all" {
		t.Fatalf("mode detail=%q", items[settingsPermissionMode].detail)
	}
	if d.lines[d.selected].index != settingsPermissionMode || d.lines[d.selected].kind != settingsLineItem {
		t.Fatalf("selected row %d does not point at permission mode item", d.selected)
	}
	for _, line := range d.lines {
		if line.kind != settingsLineItem {
			continue
		}
		switch line.label {
		case "Model", "Effort", "Context limit":
			t.Fatalf("conversation default %q must not appear on settings", line.label)
		}
	}
}

func TestSettingsDataFirstRunTitle(t *testing.T) {
	m := testModel()
	m.backend = &backend{firstRun: true}
	d := m.settingsData()
	if d.lines[0].kind != settingsLineTitle || d.lines[0].text != "Welcome" {
		t.Fatalf("title line=%+v", d.lines[0])
	}
}

func TestSettingsTogglesShowThinkingAndPersists(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	m := testModel()
	m.loading = false
	m.showSettings = true
	m.settingsSelected = settingsShowThinking

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.showThinking || got.status != "Thinking shown · remembered across restarts" {
		t.Fatalf("toggle on: showThinking=%v status=%q", got.showThinking, got.status)
	}
	if !loadShowThinking(showThinkingPath()) {
		t.Fatal("preference not persisted as on")
	}

	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got = updated.(model)
	if got.showThinking || got.status != "Thinking hidden · remembered across restarts" {
		t.Fatalf("toggle off: showThinking=%v status=%q", got.showThinking, got.status)
	}
	if loadShowThinking(showThinkingPath()) {
		t.Fatal("preference not persisted as off")
	}
}

func TestLoadShowThinkingDefaultsOff(t *testing.T) {
	t.Setenv("BROOD_STATE_DIR", t.TempDir())
	if loadShowThinking(showThinkingPath()) {
		t.Fatal("missing file should default to off")
	}
	saveShowThinking(showThinkingPath(), true)
	if !loadShowThinking(showThinkingPath()) {
		t.Fatal("round trip lost the on state")
	}
}

// Left arrow must not dismiss the settings root. Esc remains the only close
// key there; ← is either a no-op on the root or hierarchical back inside a
// nested settings editor (channel/gateway).
func TestSettingsLeftArrowDoesNotClose(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.showSettings = true
	m.settingsSelected = settingsPermissionMode
	if m.backend != nil {
		m.backend.firstRun = true
	}

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyLeft})
	got := updated.(model)
	if !got.showSettings {
		t.Fatal("left arrow must not close settings")
	}
	if got.showAgentList {
		t.Fatal("left arrow must not open the agent list over settings")
	}
	if got.backend != nil && !got.backend.firstRun {
		t.Fatal("left arrow must not clear first-run while settings stay open")
	}
	if got.settingsSelected != settingsPermissionMode {
		t.Fatalf("selection drifted: %d", got.settingsSelected)
	}
}

func TestSettingsEscapeCloses(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.showSettings = true
	if m.backend != nil {
		m.backend.firstRun = true
	}

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	got := updated.(model)
	if got.showSettings {
		t.Fatal("esc should close settings")
	}
	if got.backend != nil && got.backend.firstRun {
		t.Fatal("esc should clear first-run when leaving welcome settings")
	}
}

func TestSettingsChannelEditorLeftReturnsToSettings(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.showSettings = true
	m.channels = []channelSummary{{Name: "telegram", Status: "stopped"}}
	m.settingsSelected = settingsChannelBase

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.channelEditing || !got.showSettings {
		t.Fatalf("expected channel editor under settings: editing=%t settings=%t", got.channelEditing, got.showSettings)
	}

	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyLeft})
	got = updated.(model)
	if got.channelEditing {
		t.Fatal("left should leave the channel editor")
	}
	if !got.showSettings {
		t.Fatal("left from channel editor must return to settings, not the transcript")
	}
	if got.showAgentList {
		t.Fatal("left must not open the agent list from a nested settings editor")
	}
}

func TestSettingsGatewayEditorLeftReturnsToSettings(t *testing.T) {
	m := testModel()
	m.loading = false
	m.activeAgentID = "agent-1"
	m.showSettings = true
	m.settingsSelected = settingsGateway

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	got := updated.(model)
	if !got.gatewayEditing || !got.showSettings {
		t.Fatalf("expected gateway editor under settings: editing=%t settings=%t", got.gatewayEditing, got.showSettings)
	}

	updated, _ = got.Update(tea.KeyMsg{Type: tea.KeyLeft})
	got = updated.(model)
	if got.gatewayEditing {
		t.Fatal("left should leave the gateway editor")
	}
	if !got.showSettings {
		t.Fatal("left from gateway editor must return to settings, not the transcript")
	}
}

func TestSettingsNestedEditorEscapeReturnsToSettings(t *testing.T) {
	m := testModel()
	m.loading = false
	m.showSettings = true
	m.channelEditing = true
	m.channelName = "telegram"
	m.channelError = "stale"

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	got := updated.(model)
	if got.channelEditing || got.channelError != "" || !got.showSettings {
		t.Fatalf("esc channel: editing=%t err=%q settings=%t", got.channelEditing, got.channelError, got.showSettings)
	}

	m = testModel()
	m.loading = false
	m.showSettings = true
	m.gatewayEditing = true
	m.gatewayError = "stale"
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	got = updated.(model)
	if got.gatewayEditing || got.gatewayError != "" || !got.showSettings {
		t.Fatalf("esc gateway: editing=%t err=%q settings=%t", got.gatewayEditing, got.gatewayError, got.showSettings)
	}
}

func settingsPlainText(m model) string {
	return xansi.Strip(strings.Join(renderSettings(m.settingsData()), "\n"))
}

func TestSettingsOmitsConversationDefaults(t *testing.T) {
	m := testModel()
	m.provider, m.model = "unique-provider", "unique-conversation-model"
	m.effort = "xhigh"
	m.contextLimit = 272000
	m.defaultProvider, m.defaultModel = "default-provider", "default-conversation-model"
	text := settingsPlainText(m)
	for _, banned := range []string{
		"unique-provider", "unique-conversation-model",
		"default-provider", "default-conversation-model",
		"Defaults for new conversations",
	} {
		if strings.Contains(text, banned) {
			t.Fatalf("settings leaked conversation info %q:\n%s", banned, text)
		}
	}
	items := settingsItems(m.settingsData())
	for _, label := range []string{"Model", "Effort", "Context limit"} {
		for _, item := range items {
			if item.label == label {
				t.Fatalf("settings still lists conversation default %q", label)
			}
		}
	}
}

func TestSettingsSectionsAndColumnRows(t *testing.T) {
	m := testModel()
	m.defaultsLoaded = true
	m.defaultPermissionMode = "allow_all"
	d := m.settingsData()
	headers := []string{}
	for _, line := range d.lines {
		if line.kind == settingsLineHeader {
			headers = append(headers, line.text)
		}
	}
	want := []string{"safety", "memory", "display", "connection", "channels", "accounts"}
	if strings.Join(headers, ",") != strings.Join(want, ",") {
		t.Fatalf("sections = %v, want %v", headers, want)
	}

	text := settingsPlainText(m)
	if strings.Contains(text, "Permission mode · ") {
		t.Fatalf("item rows still join label and value with a middle dot:\n%s", text)
	}
	perm := ""
	for _, line := range strings.Split(text, "\n") {
		if strings.Contains(line, "Permission mode") {
			perm = line
			break
		}
	}
	modeAt := strings.Index(perm, "Permission mode")
	valueAt := strings.Index(perm, "Allow all")
	if modeAt < 0 || valueAt <= modeAt+len("Permission mode") {
		t.Fatalf("permission row is not a label/value column: %q", perm)
	}
}

func TestSettingsTruncatesLongValuesToWidth(t *testing.T) {
	m := testModel()
	m.width = 36
	m.defaultsLoaded = true
	m.channels = []channelSummary{{
		Name:       "telegram",
		Configured: true,
		Enabled:    true,
		Status:     "running",
		Detail:     "Same as conversation (unavailable for claude_code) — using Luna 5.6 (ChatGPT).",
	}}
	width := m.listWidth()
	for _, row := range renderSettings(m.settingsData()) {
		if xansi.StringWidth(row) > width {
			t.Fatalf("row wider than %d: %q (%d)", width, xansi.Strip(row), xansi.StringWidth(row))
		}
	}
}

func TestSettingsFooterNamesTheSelectedAction(t *testing.T) {
	m := testModel()
	m.settingsSelected = settingsPermissionMode
	if !strings.Contains(m.settingsData().footerHint, "enter cycle") {
		t.Fatalf("permission footer = %q", m.settingsData().footerHint)
	}
	m.settingsSelected = settingsShowThinking
	if !strings.Contains(m.settingsData().footerHint, "enter toggle") {
		t.Fatalf("thinking footer = %q", m.settingsData().footerHint)
	}
}
