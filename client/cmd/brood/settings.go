package main

import (
	"path/filepath"
	"strconv"
	"strings"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

const (
	settingsPermissionMode = iota
	settingsAllowOutsideWorkdir
	settingsCompactRatio
	settingsCurator
	settingsShowThinking
	settingsProviderAccounts
	settingsGateway
	settingsGatewayChange
	settingsGatewayUseLocal
	settingsChannelBase
)

var permissionModes = []string{"allow_all", "approve", "manual"}

type channelConfig struct {
	AllowedUserIDs []int64 `json:"allowed_user_ids"`
	TokenSource    string  `json:"token_source"`
}

type channelSummary struct {
	Name       string        `json:"name"`
	Enabled    bool          `json:"enabled"`
	Configured bool          `json:"configured"`
	Status     string        `json:"status"`
	Detail     string        `json:"detail"`
	Config     channelConfig `json:"config"`
}

// settingsLine kinds: the view-model describes structure, not styling.
const (
	settingsLineTitle = iota
	settingsLineHeader
	settingsLineBlank
	settingsLineItem
	settingsLineStatic
	settingsLineHint
)

// settingsLine is one renderable row of the settings overlay. Items carry the
// settings index they represent so selection stays a data concern.
type settingsLine struct {
	kind          int
	index         int // settings* constant, items only
	label, detail string
	text          string // titles, headers, and hints
}

// settingsData is the pure, presentation-free description of the settings
// overlay. model.settingsData derives every label, fallback, and the selected
// row position in one place so renderSettings stays a pure function of it.
type settingsData struct {
	width         int
	selected      int // index into lines of the selected item
	flashSelected bool
	lines         []settingsLine
	footerHint    string
	badge         string
}

func (m model) settingsData() settingsData {
	if m.settingsSelected == settingsCurator && m.remoteGateway() {
		m.settingsSelected = settingsGateway
	}
	title := "Settings"
	if m.backend != nil && m.backend.firstRun {
		title = "Welcome"
	}

	d := settingsData{
		width:         m.listWidth(),
		footerHint:    settingsFooterHint(m.settingsSelected),
		flashSelected: m.copyFlashSurface == copyFlashSettingsRow,
	}
	add := func(line settingsLine) {
		if line.kind == settingsLineItem && line.index == m.settingsSelected {
			d.selected = len(d.lines)
		}
		d.lines = append(d.lines, line)
	}

	add(settingsLine{kind: settingsLineTitle, text: title})
	add(settingsLine{kind: settingsLineBlank})

	add(settingsLine{kind: settingsLineHeader, text: "safety"})
	add(settingsLine{kind: settingsLineItem, index: settingsPermissionMode, label: "Permission mode", detail: permissionModeValue(m.defaultPermissionMode)})

	add(settingsLine{kind: settingsLineBlank})
	if m.activeAgentID != "" {
		add(settingsLine{kind: settingsLineHeader, text: "current agent"})
		add(settingsLine{kind: settingsLineItem, index: settingsAllowOutsideWorkdir, label: "Allow outside working directory", detail: onOff(m.allowOutsideWorkdir)})
		add(settingsLine{kind: settingsLineHint, text: "External paths only; other safety checks and manual approval still apply."})
		add(settingsLine{kind: settingsLineBlank})
	}
	add(settingsLine{kind: settingsLineHeader, text: "memory"})
	add(settingsLine{kind: settingsLineItem, index: settingsCompactRatio, label: "Auto-compact", detail: compactRatioDetail(m.defaultCompactRatio)})
	if !m.remoteGateway() {
		add(settingsLine{kind: settingsLineItem, index: settingsCurator, label: "Automatic curator", detail: "Configure & view status"})
	}

	add(settingsLine{kind: settingsLineBlank})
	add(settingsLine{kind: settingsLineHeader, text: "display"})
	add(settingsLine{kind: settingsLineItem, index: settingsShowThinking, label: "Show thinking", detail: onOff(m.showThinking)})

	add(settingsLine{kind: settingsLineBlank})
	add(settingsLine{kind: settingsLineHeader, text: "connection"})
	add(settingsLine{kind: settingsLineItem, index: settingsGateway, label: "Gateway", detail: m.gatewaySettingsDetail()})
	if m.remoteGateway() {
		changeDetail := "address and token file"
		if m.backend != nil && m.backend.gateway.TokenFile != "" {
			changeDetail = m.backend.gateway.TokenFile
		}
		add(settingsLine{kind: settingsLineItem, index: settingsGatewayChange, label: "Change remote", detail: changeDetail})
		add(settingsLine{kind: settingsLineItem, index: settingsGatewayUseLocal, label: "Use local", detail: "connect local daemon"})
	}
	if m.gatewayError != "" {
		add(settingsLine{kind: settingsLineHint, text: "Gateway error: " + m.gatewayError})
	}

	add(settingsLine{kind: settingsLineBlank})
	add(settingsLine{kind: settingsLineHeader, text: "channels"})
	if len(m.channels) == 0 {
		add(settingsLine{kind: settingsLineHint, text: "Loading channels…"})
	}
	for index, channel := range m.channels {
		add(settingsLine{kind: settingsLineItem, index: settingsChannelBase + index, label: channelLabel(channel.Name), detail: channelDetail(channel)})
	}

	add(settingsLine{kind: settingsLineBlank})
	add(settingsLine{kind: settingsLineHeader, text: "accounts"})
	add(settingsLine{kind: settingsLineItem, index: settingsProviderAccounts, label: "Credentials", detail: "add or change"})
	if m.auth == nil {
		// No report has reached this client yet. The placeholder provider list
		// inside renderAuthStatus reads as "nothing is configured", which is a
		// lie on a machine whose providers resolve from the environment.
		add(settingsLine{kind: settingsLineHint, text: "Checking credentials…"})
	} else {
		for _, status := range m.auth.providers() {
			add(settingsLine{kind: settingsLineStatic, label: providerLabel(status.Provider), detail: strings.TrimSpace(strings.TrimPrefix(statusBadge(status), "✓ "))})
			if !status.Configured && status.OAuth != nil {
				add(settingsLine{kind: settingsLineHint, text: "run `" + status.OAuth.Command + "` for " + status.OAuth.Label})
			}
		}
	}
	return d
}

func permissionModeValue(mode string) string {
	switch mode {
	case "approve":
		return "Approve for me"
	case "manual":
		return "Manual"
	default:
		return "Allow all"
	}
}

func onOff(on bool) string {
	if on {
		return "on"
	}
	return "off"
}

func settingsFooterHint(selected int) string {
	action := "enter change"
	switch selected {
	case settingsPermissionMode, settingsCompactRatio:
		action = "enter cycle"
	case settingsShowThinking, settingsAllowOutsideWorkdir:
		action = "enter toggle"
	case settingsCurator, settingsGateway, settingsGatewayChange:
		action = "enter configure"
	case settingsGatewayUseLocal:
		action = "enter switch"
	case settingsProviderAccounts:
		action = "enter credentials"
	default:
		if selected >= settingsChannelBase {
			action = "enter configure"
		}
	}
	return "↑/↓ select · " + action + " · ctrl+o copy · esc close"
}

func channelLabel(name string) string {
	if name == "" {
		return "Channel"
	}
	return strings.ToUpper(name[:1]) + name[1:]
}

func channelDetail(channel channelSummary) string {
	parts := make([]string, 0, 3)
	switch {
	case !channel.Configured:
		parts = append(parts, "not configured")
	case !channel.Enabled:
		parts = append(parts, "disabled")
	case channel.Status != "":
		parts = append(parts, channel.Status)
	default:
		parts = append(parts, "enabled")
	}
	if channel.Detail != "" {
		parts = append(parts, channel.Detail)
	}
	if count := len(channel.Config.AllowedUserIDs); count > 0 {
		label := "allowed users"
		if count == 1 {
			label = "allowed user"
		}
		parts = append(parts, strconv.Itoa(count)+" "+label)
	}
	return strings.Join(parts, " · ")
}

func settingsLabelWidth(labels []string) int {
	width := 0
	for _, label := range labels {
		if n := lipgloss.Width(label); n > width {
			width = n
		}
	}
	return width
}

// renderSettings maps the view-model to styled rows; it owns no derivation.
func renderSettings(d settingsData) []string {
	width := d.width
	if width < 1 {
		width = 80
	}
	labels := make([]string, 0, len(d.lines))
	for _, line := range d.lines {
		if line.kind == settingsLineItem || line.kind == settingsLineStatic {
			labels = append(labels, line.label)
		}
	}
	labelCol := settingsLabelWidth(labels)
	rows := make([]string, 0, len(d.lines))
	for i, line := range d.lines {
		switch line.kind {
		case settingsLineTitle:
			rows = append(rows, bodyStyle.Render(xansi.Truncate(line.text, width, "…")))
		case settingsLineHeader:
			rows = append(rows, offsetStyle.Render(xansi.Truncate("── "+line.text+" ──", width, "…")))
		case settingsLineBlank:
			rows = append(rows, "")
		case settingsLineHint:
			rows = append(rows, offsetStyle.Render(xansi.Truncate(line.text, width, "…")))
		case settingsLineItem, settingsLineStatic:
			selected := line.kind == settingsLineItem && i == d.selected
			rendered := settingsRow(selected, line.label, line.detail, labelCol, width)
			if selected && d.flashSelected {
				rendered = flashReverse(rendered)
			}
			rows = append(rows, rendered)
		}
	}
	return rows
}

func (m model) settingsView() string {
	if m.curatorPanel.open && !m.remoteGateway() {
		return m.curatorView()
	}
	if m.gatewayEditing {
		return m.gatewayEditView()
	}
	if m.channelEditing {
		return m.channelEditView()
	}
	d := m.settingsData()
	return m.overlayFrame(renderSettings(d), d.selected, d.footerHint, "settings", d.badge)
}

// settingsCopyValue is what ctrl+o copies for the selected settings row: the
// leading value of its detail column ("auto", "medium", "Local"), stripped of
// any dimmed explanatory tail.
func (m model) settingsCopyValue() string {
	d := m.settingsData()
	if d.selected < 0 || d.selected >= len(d.lines) {
		return ""
	}
	value, _, _ := strings.Cut(d.lines[d.selected].detail, " · ")
	return strings.TrimSpace(value)
}

func settingsRow(selected bool, label, detail string, labelCol, width int) string {
	marker := "  "
	style := bodyStyle
	if selected {
		marker = "❯ "
		style = userStyle
	}
	if labelCol < lipgloss.Width(label) {
		labelCol = lipgloss.Width(label)
	}
	left := style.Render(marker + padRight(label, labelCol))
	if width < 1 {
		return left + "  " + hintStyle.Render(detail)
	}
	gap := "  "
	remain := width - lipgloss.Width(left) - lipgloss.Width(gap)
	if remain < 1 {
		return xansi.Truncate(left, width, "…")
	}
	return left + gap + hintStyle.Render(xansi.Truncate(detail, remain, "…"))
}

func (m model) handleSettingsKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.curatorPanel.open && !m.remoteGateway() {
		return m.handleCuratorKey(msg)
	}
	if m.remoteGateway() {
		m.curatorPanel = curatorPanel{}
		if m.settingsSelected == settingsCurator {
			m.settingsSelected = settingsGateway
		}
	}
	if m.gatewayEditing {
		return m.handleGatewayEditKey(msg)
	}
	if m.channelEditing {
		return m.handleChannelEditKey(msg)
	}
	rows := m.settingsRows()
	if len(rows) == 0 {
		return m, nil
	}
	selected := 0
	for index, row := range rows {
		if row == m.settingsSelected {
			selected = index
			break
		}
	}
	switch msg.Type {
	case tea.KeyCtrlO:
		value := m.settingsCopyValue()
		if value == "" {
			return m, nil
		}
		m.status = "Copied " + value
		return m, tea.Batch(copyToClipboardCmd(value), m.startCopyFlash(copyFlashSettingsRow))
	case tea.KeyEsc:
		// Esc alone leaves settings. Left is reserved for nested "back"
		// (and global agents navigation outside overlays); binding it here
		// made muscle-memory ← eject the whole page.
		m.showSettings = false
		if m.backend != nil {
			m.backend.firstRun = false
		}
		return m, nil
	case tea.KeyLeft:
		return m, nil
	case tea.KeyUp:
		m.settingsSelected = rows[(selected+len(rows)-1)%len(rows)]
		return m, nil
	case tea.KeyDown:
		m.settingsSelected = rows[(selected+1)%len(rows)]
		return m, nil
	case tea.KeyEnter, tea.KeyRight:
		if m.settingsSelected >= settingsChannelBase {
			index := m.settingsSelected - settingsChannelBase
			if index >= 0 && index < len(m.channels) {
				return m.openChannelEditor(m.channels[index]), nil
			}
			return m, nil
		}
		switch m.settingsSelected {
		case settingsCurator:
			return m.requestCurator(nil)
		case settingsCompactRatio:
			next := nextCompactRatio(m.defaultCompactRatio)
			m.defaultCompactRatio = next
			m.status = "Auto-compact at " + strconv.Itoa(compactPercent(next)) + "%"
			return m, requestCmd(m.backend, "defaults.update", map[string]any{"compact_ratio": next})
		case settingsAllowOutsideWorkdir:
			if m.activeAgentID == "" {
				return m, nil
			}
			return m, requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "allow_outside_workdir": !m.allowOutsideWorkdir})
		case settingsPermissionMode:
			index := 0
			for i, mode := range permissionModes {
				if mode == m.defaultPermissionMode {
					index = i
				}
			}
			nextMode := permissionModes[(index+1)%len(permissionModes)]
			m.defaultPermissionMode = nextMode
			m.status = "Default permission mode " + nextMode
			return m, requestCmd(m.backend, "defaults.update", map[string]any{"permission_mode": nextMode})
		case settingsShowThinking:
			m.showThinking = !m.showThinking
			saveShowThinking(showThinkingPath(), m.showThinking)
			state := "hidden"
			if m.showThinking {
				state = "shown"
			}
			m.status = "Thinking " + state + " · remembered across restarts"
			m.refreshConversation()
			return m, nil
		case settingsGateway, settingsGatewayChange:
			return m.openGatewaySettings(), nil
		case settingsGatewayUseLocal:
			m.gatewaySaving = true
			m.gatewayError = ""
			return m, m.switchToLocalGatewayCmd()
		case settingsProviderAccounts:
			m.showSettings = false
			next, cmd := m.openLogin()
			next.loginFromSettings = true
			return next, cmd
		}
	}
	return m, nil
}

func (m model) openChannelEditor(channel channelSummary) model {
	m.channelEditing = true
	m.channelName = channel.Name
	m.channelEditSelected = 0
	m.channelAllowedUserIDs = formatAllowedUserIDs(channel.Config.AllowedUserIDs)
	m.channelTokenFile = ""
	if filepath.IsAbs(channel.Config.TokenSource) {
		m.channelTokenFile = channel.Config.TokenSource
	}
	m.channelError = ""
	m.channelSaving = false
	return m
}

func formatAllowedUserIDs(ids []int64) string {
	values := make([]string, 0, len(ids))
	for _, id := range ids {
		values = append(values, strconv.FormatInt(id, 10))
	}
	return strings.Join(values, ", ")
}

func parseAllowedUserIDs(value string) ([]int64, error) {
	parts := strings.Split(value, ",")
	ids := make([]int64, 0, len(parts))
	seen := make(map[int64]bool, len(parts))
	for _, part := range parts {
		trimmed := strings.TrimSpace(part)
		if trimmed == "" {
			continue
		}
		id, err := strconv.ParseInt(trimmed, 10, 64)
		if err != nil || id <= 0 {
			return nil, strconv.ErrSyntax
		}
		if seen[id] {
			return nil, strconv.ErrRange
		}
		seen[id] = true
		ids = append(ids, id)
	}
	if len(ids) == 0 {
		return nil, strconv.ErrSyntax
	}
	return ids, nil
}

func (m *model) upsertChannel(incoming channelSummary) {
	for index := range m.channels {
		if m.channels[index].Name == incoming.Name {
			m.channels[index] = incoming
			return
		}
	}
	m.channels = append(m.channels, incoming)
}

func (m model) selectedChannel() (channelSummary, bool) {
	for _, channel := range m.channels {
		if channel.Name == m.channelName {
			return channel, true
		}
	}
	return channelSummary{}, false
}

func (m model) channelEditRowCount() int {
	channel, ok := m.selectedChannel()
	if ok && (channel.Configured || channel.Enabled) {
		return 4
	}
	return 3
}

func (m model) handleChannelEditKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.channelSaving {
		return m, nil
	}
	rowCount := m.channelEditRowCount()
	switch msg.Type {
	case tea.KeyEsc, tea.KeyLeft:
		// Nested editor: ←/esc pop back to settings, never the transcript.
		m.channelEditing = false
		m.channelError = ""
		return m, nil
	case tea.KeyUp:
		m.channelEditSelected = (m.channelEditSelected + rowCount - 1) % rowCount
		return m, nil
	case tea.KeyDown:
		m.channelEditSelected = (m.channelEditSelected + 1) % rowCount
		return m, nil
	case tea.KeyRunes, tea.KeySpace:
		value := string(msg.Runes)
		if msg.Type == tea.KeySpace {
			value = " "
		}
		switch m.channelEditSelected {
		case 0:
			m.channelAllowedUserIDs += value
		case 1:
			m.channelTokenFile += value
		}
		m.channelError = ""
		return m, nil
	case tea.KeyBackspace:
		var value *string
		if m.channelEditSelected == 0 {
			value = &m.channelAllowedUserIDs
		} else if m.channelEditSelected == 1 {
			value = &m.channelTokenFile
		}
		if value != nil {
			runes := []rune(*value)
			if len(runes) > 0 {
				*value = string(runes[:len(runes)-1])
			}
		}
		return m, nil
	case tea.KeyCtrlU:
		if m.channelEditSelected == 0 {
			m.channelAllowedUserIDs = ""
		} else if m.channelEditSelected == 1 {
			m.channelTokenFile = ""
		}
		return m, nil
	case tea.KeyEnter, tea.KeyRight:
		if m.channelEditSelected < 2 {
			m.channelEditSelected++
			return m, nil
		}
		if m.channelEditSelected == 3 {
			m.channelSaving = true
			m.channelError = ""
			return m, requestCmd(m.backend, "channels.disable", map[string]string{"channel": m.channelName})
		}
		ids, err := parseAllowedUserIDs(m.channelAllowedUserIDs)
		if err != nil {
			m.channelError = "Enter one or more unique positive user IDs, separated by commas."
			return m, nil
		}
		tokenFile := strings.TrimSpace(m.channelTokenFile)
		if tokenFile != "" && !filepath.IsAbs(tokenFile) {
			m.channelError = "Token file must be an absolute path, or blank for the default."
			return m, nil
		}
		config := map[string]any{"allowed_user_ids": ids}
		if tokenFile != "" {
			config["token_file"] = tokenFile
		}
		m.channelSaving = true
		m.channelError = ""
		return m, requestCmd(m.backend, "channels.configure", map[string]any{"channel": m.channelName, "config": config})
	}
	return m, nil
}

func (m model) channelEditView() string {
	channel, _ := m.selectedChannel()
	width := m.listWidth()
	labelCol := settingsLabelWidth([]string{"Allowed user IDs", "Token file", "Save configuration", "Disable channel"})
	rows := make([]string, 0, 8)
	selectedRow := 0
	add := func(index int, label, detail string) {
		if index == m.channelEditSelected {
			selectedRow = len(rows)
		}
		rows = append(rows, settingsRow(index == m.channelEditSelected, label, detail, labelCol, width))
	}
	allowed := m.channelAllowedUserIDs
	if allowed == "" {
		allowed = "comma-separated Telegram user IDs"
	}
	tokenFile := m.channelTokenFile
	if tokenFile == "" {
		tokenFile = "default credentials/telegram-token"
	}
	add(0, "Allowed user IDs", allowed)
	add(1, "Token file", tokenFile)
	add(2, "Save configuration", "validate and enable "+channelLabel(m.channelName))
	if channel.Configured || channel.Enabled {
		add(3, "Disable channel", "stop receiving and sending messages")
	}
	rows = append(rows, "")
	if m.channelError != "" {
		rows = append(rows, toolRunningStyle.Render(m.channelError))
	} else if channel.Config.TokenSource != "" {
		rows = append(rows, offsetStyle.Render("Current token source: "+channel.Config.TokenSource))
	} else {
		rows = append(rows, offsetStyle.Render("The bot token stays in the selected file or environment; Brood Agent never returns it."))
	}
	footer := "↑/↓ select · type edit · enter continue · esc/← back"
	if m.channelSaving {
		footer = "saving…"
	}
	return m.overlayFrame(rows, selectedRow, footer, strings.ToLower(channelLabel(m.channelName))+" channel", channel.Status)
}

func compactRatioDetail(ratio float64) string {
	return strconv.Itoa(compactPercent(ratio)) + "%"
}

func nextCompactRatio(current float64) float64 {
	presets := []float64{0.70, 0.80, 0.85, 0.90, 0.95}
	index := 0
	pct := compactPercent(current)
	for i, preset := range presets {
		if compactPercent(preset) == pct {
			index = i
			break
		}
	}
	return presets[(index+1)%len(presets)]
}
