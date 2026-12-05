package main

import (
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

const (
	gatewaySwitchSave  = "gateway-save"
	gatewaySwitchLocal = "gateway-local"
)

var (
	connectGatewayForSettings    = connectGateway
	startLocalBackendForSettings = startLocalBackendForStart
	configureGatewayForSettings  = configureGateway
	disableGatewayForSettings    = disableGateway
)

type gatewaySwitchMsg struct {
	action     string
	backend    *backend
	profile    gatewayProfile
	err        error
	generation int
}

func (m model) remoteGateway() bool { return m.backend != nil && m.backend.remote }

func (m model) settingsRows() []int {
	var rows []int
	for _, line := range m.settingsData().lines {
		if line.kind == settingsLineItem {
			rows = append(rows, line.index)
		}
	}
	return rows
}

func (m model) settingsRowCount() int { return len(m.settingsRows()) }

func (m model) gatewaySettingsDetail() string {
	if m.remoteGateway() {
		return "Remote (" + m.backend.gateway.Address + ")"
	}
	return "Local"
}

func (m model) openGatewaySettings() model {
	m.gatewayEditing = true
	m.gatewayEditSelected = 0
	m.gatewayError = ""
	m.gatewaySaving = false
	if m.remoteGateway() {
		m.gatewayAddress = m.backend.gateway.Address
		m.gatewayTokenFile = m.backend.gateway.TokenFile
	} else {
		m.gatewayAddress = ""
		m.gatewayTokenFile = ""
	}
	return m
}

func (m model) gatewayConnectCmd(profile gatewayProfile) tea.Cmd {
	generation := m.nextConnectionGen()
	return func() tea.Msg {
		candidate, err := connectGatewayForSettings(profile)
		if err != nil {
			return gatewaySwitchMsg{action: gatewaySwitchSave, profile: profile, err: err, generation: generation}
		}
		if err := configureGatewayForSettings(gatewayRequest{address: profile.Address, tokenFile: profile.TokenFile}); err != nil {
			candidate.Close()
			return gatewaySwitchMsg{action: gatewaySwitchSave, profile: profile, err: err, generation: generation}
		}
		return gatewaySwitchMsg{action: gatewaySwitchSave, backend: candidate, profile: profile, generation: generation}
	}
}

func (m model) switchToLocalGatewayCmd() tea.Cmd {
	generation := m.nextConnectionGen()
	return func() tea.Msg {
		candidate, err := startLocalBackendForSettings()
		if err != nil {
			return gatewaySwitchMsg{action: gatewaySwitchLocal, err: err, generation: generation}
		}
		if err := disableGatewayForSettings(); err != nil {
			candidate.Close()
			return gatewaySwitchMsg{action: gatewaySwitchLocal, err: err, generation: generation}
		}
		return gatewaySwitchMsg{action: gatewaySwitchLocal, backend: candidate, generation: generation}
	}
}

func (m model) handleGatewaySwitch(msg gatewaySwitchMsg) (model, tea.Cmd) {
	if msg.generation != 0 && m.connectionGen != 0 && msg.generation != m.connectionGen {
		if msg.backend != nil && msg.backend != m.backend {
			msg.backend.Close()
		}
		return m, nil
	}
	m.gatewaySaving = false
	if msg.err != nil {
		m.gatewayError = msg.err.Error()
		m.status = "Gateway switch failed: " + msg.err.Error()
		return m, nil
	}
	if msg.backend == nil {
		m.gatewayError = "gateway did not return a ready backend"
		return m, nil
	}
	old := m.backend
	m.backend = msg.backend
	if old != nil && old != msg.backend {
		old.Close()
	}
	m.backendStopped = false
	m.reconnectAttempts = 0
	m.updateReady, m.updateRestartPath = m.backend.restartOffer()
	m.updateAvailable = ""
	m.serverVersion = m.backend.serverVersion
	m.gatewayEditing = false
	m.gatewayError = ""
	m.settingsSelected = settingsGateway
	m.loading = true
	m.retrieving = m.activeAgentID != ""
	if m.backend.remote {
		m.status = "Gateway connected · " + m.backend.gateway.Address
	} else {
		m.status = "Local daemon connected"
	}
	commands := []tea.Cmd{
		m.agentsListCmd(),
		requestCmd(m.backend, "models.list", nil),
		requestCmd(m.backend, "channels.list", nil),
		requestCmd(m.backend, "auth.status", nil),
		waitForProtocol(m.backend),
	}
	if m.activeAgentID != "" {
		commands = append(commands, requestCmd(m.backend, "conversation.get", conversationGetParams(m.activeAgentID, 0)))
	}
	return m, tea.Batch(commands...)
}

func (m model) handleGatewayEditKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.gatewaySaving {
		return m, nil
	}
	switch msg.Type {
	case tea.KeyEsc, tea.KeyLeft:
		// Nested editor: ←/esc pop back to settings, never the transcript.
		m.gatewayEditing = false
		m.gatewayError = ""
		return m, nil
	case tea.KeyUp:
		m.gatewayEditSelected = (m.gatewayEditSelected + 2) % 3
		return m, nil
	case tea.KeyDown:
		m.gatewayEditSelected = (m.gatewayEditSelected + 1) % 3
		return m, nil
	case tea.KeyRunes, tea.KeySpace:
		value := string(msg.Runes)
		if msg.Type == tea.KeySpace {
			value = " "
		}
		if m.gatewayEditSelected == 0 {
			m.gatewayAddress += value
		} else if m.gatewayEditSelected == 1 {
			m.gatewayTokenFile += value
		}
		m.gatewayError = ""
		return m, nil
	case tea.KeyBackspace:
		var value *string
		if m.gatewayEditSelected == 0 {
			value = &m.gatewayAddress
		} else if m.gatewayEditSelected == 1 {
			value = &m.gatewayTokenFile
		}
		if value != nil {
			runes := []rune(*value)
			if len(runes) > 0 {
				*value = string(runes[:len(runes)-1])
			}
		}
		return m, nil
	case tea.KeyCtrlU:
		if m.gatewayEditSelected == 0 {
			m.gatewayAddress = ""
		} else if m.gatewayEditSelected == 1 {
			m.gatewayTokenFile = ""
		}
		return m, nil
	case tea.KeyEnter, tea.KeyRight:
		if m.gatewayEditSelected < 2 {
			m.gatewayEditSelected++
			return m, nil
		}
		profile := gatewayProfile{Address: withDefaultGatewayPort(m.gatewayAddress), TokenFile: strings.TrimSpace(m.gatewayTokenFile)}
		if err := validateGatewayProfile(profile); err != nil {
			m.gatewayError = err.Error()
			return m, nil
		}
		m.gatewaySaving = true
		m.gatewayError = ""
		return m, m.gatewayConnectCmd(profile)
	}
	return m, nil
}

func (m model) gatewayEditView() string {
	width := m.listWidth()
	labelCol := settingsLabelWidth([]string{"Address", "Token file", "Save & connect"})
	rows := make([]string, 0, 6)
	selectedRow := 0
	add := func(index int, label, detail string) {
		if index == m.gatewayEditSelected {
			selectedRow = len(rows)
		}
		rows = append(rows, settingsRow(index == m.gatewayEditSelected, label, detail, labelCol, width))
	}
	address := m.gatewayAddress
	if address == "" {
		address = "127.0.0.1:7777"
	}
	tokenFile := m.gatewayTokenFile
	if tokenFile == "" {
		tokenFile = "/absolute/path/to/gateway-token"
	}
	add(0, "Address", address)
	add(1, "Token file", tokenFile)
	add(2, "Save & connect", "authenticate before saving and switching")
	rows = append(rows, "")
	if m.gatewayError != "" {
		rows = append(rows, toolRunningStyle.Render(m.gatewayError))
	} else {
		rows = append(rows, hintStyle.Render("The token remains in the selected file and is never stored in Settings."))
	}
	footer := "↑/↓ select · type edit · enter continue · esc/← back"
	if m.gatewaySaving {
		footer = "connecting and authenticating…"
	}
	return m.overlayFrame(rows, selectedRow, footer, "gateway", "")
}
