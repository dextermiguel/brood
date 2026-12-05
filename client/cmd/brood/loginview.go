package main

import (
	"strings"

	tea "github.com/charmbracelet/bubbletea"
)

// The /login overlay has two stages: choose a provider, then paste its key. Esc
// steps back one stage rather than dumping the user into the transcript, so a
// mistyped key costs one keystroke instead of the whole flow.

func (m model) loginChoices() []providerStatus {
	return m.auth.providers()
}

type xaiDeviceLoginFinishedMsg struct{ err error }

// startXaiDeviceLogin temporarily hands the real terminal to Grok Build. Its
// device flow works over SSH too: it prints a verification URL/code and polls
// until approved, then writes the renewable session Brood Agent reuses.
func startXaiDeviceLogin() tea.Cmd {
	return tea.ExecProcess(grokDeviceLogin(), func(err error) tea.Msg {
		return xaiDeviceLoginFinishedMsg{err: err}
	})
}

func (m *model) clampLoginSelection() {
	limit := len(m.loginChoices()) - 1
	m.loginSelected = clamp(m.loginSelected, 0, max(0, limit))
}

// applyLoginTarget honours `/login <provider>` once the fresh report arrives.
// A name that no provider answers to leaves the picker open with the reason,
// which is more useful than silently ignoring the argument.
func (m *model) applyLoginTarget() {
	target := m.loginTarget
	if target == "" || !m.showLogin {
		return
	}
	m.loginTarget = ""
	for index, status := range m.loginChoices() {
		if status.Provider != target {
			continue
		}
		m.loginSelected = index
		if status.Provider == "xai" {
			m.loginError = "Press Enter to start xAI device sign-in."
			return
		}
		if status.Env == "" {
			m.loginError = signInInstruction(status)
			return
		}
		m.loginEntering = true
		m.loginProvider = status.Provider
		m.loginKey = ""
		return
	}
	m.loginError = "No provider named " + target + ". Choose one below."
}

// openLogin resets the overlay and asks for a fresh report: a key may have been
// added by another process since the handshake.
func (m model) openLogin() (model, tea.Cmd) {
	m.showLogin = true
	m.showHelp = false
	m.loginEntering = false
	m.loginSaving = false
	m.loginKey = ""
	m.loginError = ""
	m.loginProvider = ""
	m.loginSelected = 0
	if m.auth == nil {
		m.auth = m.backend.auth
	}
	m.clampLoginSelection()
	return m, requestCmd(m.backend, "auth.status", nil)
}

func (m model) closeLogin() model {
	m.showLogin = false
	m.loginEntering = false
	m.loginSaving = false
	// The key buffer must never outlive the overlay that collected it.
	m.loginKey = ""
	m.loginError = ""
	m.loginProvider = ""
	m.loginTarget = ""
	// A login opened from the settings page returns there, like the model picker.
	if m.loginFromSettings {
		m.loginFromSettings = false
		m.showSettings = true
	}
	return m
}

// handleLoginKey drives the overlay; every key is consumed while it is open.
func (m model) handleLoginKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.loginEntering {
		return m.handleLoginEntryKey(msg)
	}

	switch msg.Type {
	case tea.KeyUp:
		m.loginSelected = max(0, m.loginSelected-1)
		return m, nil
	case tea.KeyDown:
		m.loginSelected = min(len(m.loginChoices())-1, m.loginSelected+1)
		return m, nil
	case tea.KeyEsc, tea.KeyLeft:
		return m.closeLogin(), nil
	case tea.KeyEnter, tea.KeyRight:
		choices := m.loginChoices()
		if len(choices) == 0 {
			return m.closeLogin(), nil
		}
		status := choices[m.loginSelected]
		if status.Provider == "xai" {
			m.loginSaving = true
			m.loginError = ""
			return m, startXaiDeviceLogin()
		}
		if status.Env == "" {
			// Nothing to type: another CLI owns this provider's OAuth flow.
			m.loginError = signInInstruction(status)
			return m, nil
		}
		m.loginEntering = true
		m.loginProvider = status.Provider
		m.loginKey = ""
		m.loginError = ""
		return m, nil
	}
	return m, nil
}

func (m model) handleLoginEntryKey(msg tea.KeyMsg) (model, tea.Cmd) {
	if m.loginSaving {
		return m, nil
	}
	switch msg.Type {
	case tea.KeyEsc:
		m.loginEntering = false
		m.loginKey = ""
		m.loginError = ""
		return m, nil
	case tea.KeyRunes, tea.KeySpace:
		// A pasted key arrives as one KeyRunes batch; appending handles both.
		if msg.Type == tea.KeySpace {
			return m, nil // Keys never contain spaces; ignore stray ones.
		}
		m.loginKey += string(msg.Runes)
		m.loginError = ""
		return m, nil
	case tea.KeyBackspace:
		if runes := []rune(m.loginKey); len(runes) > 0 {
			m.loginKey = string(runes[:len(runes)-1])
		}
		return m, nil
	case tea.KeyCtrlU:
		m.loginKey = ""
		return m, nil
	case tea.KeyEnter:
		key := strings.TrimSpace(m.loginKey)
		if key == "" && !isLocalProvider(m.loginProvider) {
			m.loginError = "Paste a key, or press esc to choose another provider."
			return m, nil
		}
		m.loginSaving = true
		m.loginError = ""
		return m, requestCmd(m.backend, "auth.set", map[string]string{"provider": m.loginProvider, "key": key})
	}
	return m, nil
}

// applyCredentialChange folds an auth.set or auth.delete result into the model.
// The follow-up model switch is staged rather than issued here, because response
// handling cannot return a command.
func (m *model) applyCredentialChange(method, provider, model string) {
	if method == "auth.delete" {
		m.status = "Removed the stored key"
		return
	}
	label := providerLabel(m.loginProvider)
	noun := "key"
	if isLocalProvider(m.loginProvider) {
		noun = "host"
	}
	*m = m.closeLogin()
	m.status = "Stored the " + label + " " + noun
	if provider != "" && model != "" {
		m.pendingProvider = provider
		m.pendingModel = model
		m.pendingModelDefault = false
		m.status = "Stored the " + label + " " + noun + " — switching to " + model + "…"
	}
}

func signInInstruction(status providerStatus) string {
	if status.OAuth == nil {
		return providerLabel(status.Provider) + " cannot be configured from here."
	}
	return providerLabel(status.Provider) + " signs in with OAuth: run `" +
		status.OAuth.Command + "` in a shell, then reopen /login."
}

func (m model) loginView() string {
	if m.loginEntering {
		return m.loginEntryView()
	}

	choices := m.loginChoices()
	labels := make([]string, 0, len(choices))
	for _, status := range choices {
		labels = append(labels, providerLabel(status.Provider))
	}
	width := columnWidth(labels...)

	rows := make([]string, 0, len(choices)*2+4)
	selectedRow := 0
	for index, status := range choices {
		marker, style := "  ", hintStyle
		if index == m.loginSelected {
			marker, style = "❯ ", userStyle
			selectedRow = len(rows)
		}
		rows = append(rows, style.Render(marker+padRight(labels[index], width))+"  "+
			hintStyle.Render(statusBadge(status)))
		// An unconfigured provider with an OAuth flow has a way in that needs no
		// key, so the overlay names it instead of implying a key is required.
		if !status.Configured && status.OAuth != nil {
			rows = append(rows, hintStyle.Render("    "+padRight("", width)+"  run `"+status.OAuth.Command+"`"))
		}
	}

	rows = append(rows, "")
	if m.loginError != "" {
		rows = append(rows, toolRunningStyle.Render(m.loginError))
	} else if m.auth != nil {
		rows = append(rows, hintStyle.Render("Keys are stored in "+m.auth.StorePath+", readable only by you."))
	}
	return m.overlayFrame(rows, selectedRow, "↑/↓ select · enter continue · esc cancel", "sign in", "")
}

func (m model) loginEntryView() string {
	status, _ := m.auth.provider(m.loginProvider)
	label := providerLabel(m.loginProvider)

	help := "enter save · esc back · ctrl+u clear"
	if m.loginSaving {
		help = "saving…"
	}

	value := strings.Repeat("•", len([]rune(m.loginKey)))
	title := label + " key"
	placeholder := "paste your key"
	if isLocalProvider(m.loginProvider) {
		// A host is not a secret; the user needs to see host.docker.internal.
		value = m.loginKey
		title = providerLabel(m.loginProvider) + " host"
		placeholder = "http://127.0.0.1:11434"
		if m.loginProvider == "llamacpp" {
			placeholder = "http://127.0.0.1:8080"
		}
	}
	if value == "" {
		value = hintStyle.Render(placeholder)
	}

	rows := []string{
		userStyle.Render(title),
		"",
		"  " + value + userStyle.Render("▌"),
		"",
	}
	if m.loginError != "" {
		rows = append(rows, toolRunningStyle.Render(m.loginError))
	}
	if status.Source == "environment" {
		noun := "key"
		if isLocalProvider(m.loginProvider) {
			noun = "host"
		}
		rows = append(rows, hintStyle.Render("Detected "+status.Env+
			" in your environment; a stored "+noun+" takes precedence over it."))
	}
	if isLocalProvider(m.loginProvider) {
		rows = append(rows, hintStyle.Render("Docker daemon + server on the host: http://host.docker.internal:<port>"))
	}
	if status.OAuth != nil {
		rows = append(rows, hintStyle.Render("No key? Run `"+status.OAuth.Command+"` for "+status.OAuth.Label+"."))
	}
	if m.auth != nil {
		rows = append(rows, hintStyle.Render("Stored in "+m.auth.StorePath+", readable only by you."))
	}
	return m.overlayFrame(rows, 0, help, "sign in", status.Console)
}

// helpView lists what the terminal can do and which credential each provider
// would use, so "what now?" and "why that model?" have one answer.
func (m model) helpView() string {
	rows := []string{
		userStyle.Render("Commands"),
		"",
	}
	names := make([]string, 0, len(commandSuggestions))
	for _, suggestion := range commandSuggestions {
		names = append(names, suggestion.name)
	}
	width := columnWidth(names...)
	for _, suggestion := range commandSuggestions {
		rows = append(rows, "  "+commandStyle.Render(padRight(suggestion.name, width))+"  "+
			hintStyle.Render(suggestion.description))
	}

	rows = append(rows, "", userStyle.Render("Providers"))
	for _, line := range strings.Split(strings.TrimRight(renderAuthStatus(m.auth), "\n"), "\n") {
		rows = append(rows, hintStyle.Render(line))
	}
	return m.overlayFrame(rows, 0, "← agents · → unread · ctrl+b jobs · ↑/↓ history · shift+enter newline · tab/enter complete commands · esc stop a run · pgup/pgdn scroll · ctrl+t fold todos · ctrl+p expand peers/summaries · ctrl+e expand tools · ctrl+y copy reply", "help", "esc close")
}
