package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestSettingsDataListsGenericChannels(t *testing.T) {
	m := testModel()
	m.channels = []channelSummary{
		{Name: "telegram", Enabled: true, Configured: true, Status: "running", Config: channelConfig{AllowedUserIDs: []int64{11, 22}}},
		{Name: "future", Configured: false, Status: "stopped"},
	}
	m.settingsSelected = settingsChannelBase + 1

	d := m.settingsData()
	items := settingsItems(d)
	if got := items[settingsChannelBase].detail; got != "running · 2 allowed users" {
		t.Fatalf("telegram detail = %q", got)
	}
	if got := items[settingsChannelBase+1]; got.label != "Future" || got.detail != "not configured" {
		t.Fatalf("future channel row = %+v", got)
	}
	if got := d.lines[d.selected].index; got != settingsChannelBase+1 {
		t.Fatalf("selected channel index = %d", got)
	}
}

func TestTelegramEditorSubmitsAllowedUsersAndAbsoluteTokenFile(t *testing.T) {
	m, writer := recordingModel()
	m.showSettings = true
	m.channels = []channelSummary{{Name: "telegram", Status: "stopped"}}
	m.settingsSelected = settingsChannelBase

	m, cmd := m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd != nil || !m.channelEditing || m.channelName != "telegram" {
		t.Fatalf("channel editor state = editing:%t name:%q cmd:%v", m.channelEditing, m.channelName, cmd != nil)
	}
	m.channelAllowedUserIDs = "123, 456"
	m.channelTokenFile = "/secure/telegram-token"
	m.channelEditSelected = 2
	m, cmd = m.handleSettingsKey(tea.KeyMsg{Type: tea.KeyEnter})
	runCmd(cmd)

	request := writer.requested("channels.configure")
	if request == "" {
		t.Fatal("channels.configure request missing")
	}
	var decoded struct {
		Params struct {
			Channel string `json:"channel"`
			Config  struct {
				AllowedUserIDs []int64 `json:"allowed_user_ids"`
				TokenFile      string  `json:"token_file"`
			} `json:"config"`
		} `json:"params"`
	}
	if err := json.Unmarshal([]byte(request), &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.Params.Channel != "telegram" || !reflect.DeepEqual(decoded.Params.Config.AllowedUserIDs, []int64{123, 456}) || decoded.Params.Config.TokenFile != "/secure/telegram-token" {
		t.Fatalf("configure params = %+v", decoded.Params)
	}
	if strings.Contains(request, "bot123") {
		t.Fatalf("request unexpectedly contains token bytes: %q", request)
	}
	if !m.channelSaving {
		t.Fatal("editor should lock while configuration is pending")
	}
}

func TestTelegramEditorRejectsInvalidAllowedUsersAndRelativeTokenFile(t *testing.T) {
	tests := []struct {
		name      string
		users     string
		tokenFile string
		wantError string
	}{
		{name: "empty", users: " ", wantError: "unique positive user IDs"},
		{name: "non-positive", users: "42, 0", wantError: "unique positive user IDs"},
		{name: "duplicate", users: "42, 42", wantError: "unique positive user IDs"},
		{name: "relative token file", users: "42", tokenFile: "telegram-token", wantError: "absolute path"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			m, _ := recordingModel()
			m.channelEditing = true
			m.channelName = "telegram"
			m.channelAllowedUserIDs = tt.users
			m.channelTokenFile = tt.tokenFile
			m.channelEditSelected = 2
			next, cmd := m.handleChannelEditKey(tea.KeyMsg{Type: tea.KeyEnter})
			if cmd != nil || next.channelSaving || !strings.Contains(next.channelError, tt.wantError) {
				t.Fatalf("saving=%t error=%q cmd=%v", next.channelSaving, next.channelError, cmd != nil)
			}
		})
	}
}

func TestTelegramEditorDisablesConfiguredChannel(t *testing.T) {
	m, writer := recordingModel()
	m.channels = []channelSummary{{Name: "telegram", Enabled: true, Configured: true, Status: "running"}}
	m = m.openChannelEditor(m.channels[0])
	m.channelEditSelected = 3

	m, cmd := m.handleChannelEditKey(tea.KeyMsg{Type: tea.KeyEnter})
	runCmd(cmd)
	request := writer.requested("channels.disable")
	if !m.channelSaving || !strings.Contains(request, `"channel":"telegram"`) {
		t.Fatalf("saving=%t request=%q", m.channelSaving, request)
	}
}

func TestChannelMutationResponseUpdatesSummaryAndRefreshesList(t *testing.T) {
	m, writer := recordingModel()
	m.backend.pending = map[string]requestContext{"configure-1": {method: "channels.configure"}}
	m.channelEditing = true
	m.channelSaving = true
	m.channelName = "telegram"
	result, err := json.Marshal(map[string]any{"channel": channelSummary{
		Name: "telegram", Enabled: true, Configured: true, Status: "running",
		Config: channelConfig{AllowedUserIDs: []int64{123, 456}, TokenSource: "/secure/token"},
	}})
	if err != nil {
		t.Fatal(err)
	}

	next, cmd := m.handleProtocolEnvelope(protocolEnvelopeMsg{message: protocolMessage{Type: "response", ID: "configure-1", Result: result}})
	runCmd(cmd)
	if next.channelEditing || next.channelSaving || next.refreshChannels {
		t.Fatalf("mutation did not settle editor/refresh: editing=%t saving=%t refresh=%t", next.channelEditing, next.channelSaving, next.refreshChannels)
	}
	if len(next.channels) != 1 || !reflect.DeepEqual(next.channels[0].Config.AllowedUserIDs, []int64{123, 456}) {
		t.Fatalf("channel summaries = %#v", next.channels)
	}
	if got := writer.requested("channels.list"); got == "" {
		t.Fatal("successful mutation did not request channels.list")
	}
}

func TestSettingsCommandRefreshesChannels(t *testing.T) {
	m, writer := recordingModel()
	m.loading = false
	m.composer.SetValue("/settings")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	runCmd(cmd)
	if !updated.(model).showSettings {
		t.Fatal("/settings did not open settings")
	}
	if writer.requested("auth.status") == "" || writer.requested("channels.list") == "" {
		t.Fatalf("settings refresh requests missing: %#v", writer.lines)
	}
}
