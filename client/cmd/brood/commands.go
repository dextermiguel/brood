package main

import (
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

type commandSuggestion struct {
	name, description string
}

var commandSuggestions = []commandSuggestion{
	{"/new", "Create a new agent"},
	{"/worktree", "New conversation on a git worktree"},
	{"/archive", "Archive this conversation"},
	{"/clear", "Snapshot this conversation and start fresh"},
	{"/delete", "Delete the active subagent"},
	{"/model", "Show or change model"},
	{"/find", "Find an agent"},
	{"/resume", "Find an agent"},
	{"/effort", "Show or set model effort"},
	{"/persistent", "Toggle Codex Persistent Mode"},
	{"/fast", "Toggle Fast Mode"},
	{"/orchestrator", "Toggle Orchestrator Mode"},
	{"/limit", "Show or set this model's context limit"},
	{"/auto-compact", "Show or set automatic compaction percentage"},
	{"/settings", "Agent safety and provider settings"},
	{"/permission", "Show or set tool permission mode"},
	{"/status", "Show the active agent, model, and context"},
	{"/goal", "Set/show standing goal"},
	{"/tasks", "Kanban board of user asks"},
	{"/jobs", "Inspect and cancel background jobs and scheduled watches"},
	{"/stop", "Stop the active run"},
	{"/answer", "Answer the pending question or secret form"},
	{"/copy", "Copy the last response · code · url"},
	{"/compact", "Compact conversation context with an optional focus"},
	{"/daemon", "Status, update, restart, or stop the local daemon"},
	{"/update", "Update Brood Agent and restart all local terminals"},
	{"/version", "Show terminal and server versions"},
	{"/restart-terminal", "Restart the terminal on the newest build (dev: recompiles source)"},

	{"/login", "Add or change a provider credential"},
	{"/help", "Show commands and provider status"},
	{"/exit", "Exit Brood Agent"},
}

// commonCommandNames is the short list shown at a bare `/`. Typing any extra
// character searches the full catalog.
var commonCommandNames = []string{"/new", "/worktree", "/find", "/model", "/stop", "/copy", "/settings"}

func (m model) showingCommandMenu() bool { return strings.HasPrefix(m.composer.Value(), "/") }

// argumentSuggestions lists the valid arguments for a command, so typing
// "/effort " shows the options instead of leaving them to the error message.
// Each suggestion's name is the full composer text it completes to.
func (m model) argumentSuggestions(command string) []commandSuggestion {
	current := func(value string, is bool) string {
		if is {
			return value + " · current"
		}
		return value
	}
	switch command {
	case "/worktree":
		suggestions := []commandSuggestion{{"/worktree ", "Create a new worktree conversation"}}
		for _, tree := range m.worktrees {
			if tree.Primary || tree.Branch == "" {
				continue
			}
			desc := "Open a conversation on " + tree.Branch
			if tree.PR != nil && tree.PR.Number > 0 {
				desc = fmt.Sprintf("Open a conversation on %s · #%d", tree.Branch, tree.PR.Number)
			}
			suggestions = append(suggestions, commandSuggestion{"/worktree " + tree.Branch, desc})
		}
		return suggestions
	case "/effort":
		suggestions := []commandSuggestion{
			{"/effort low", current("fastest, minimal reasoning", m.effort == "low")},
			{"/effort medium", current("balanced reasoning", m.effort == "medium" || m.effort == "")},
			{"/effort high", current("more thorough reasoning", m.effort == "high")},
			{"/effort xhigh", current("maximum reasoning", m.effort == "xhigh")},
			{"/effort max", current("absolute maximum, no token constraints", m.effort == "max")},
		}
		if supported, _ := m.persistentCapability(m.provider, m.model); supported {
			suggestions = append(suggestions, commandSuggestion{
				"/effort persistent",
				current("unbounded Codex persistent reasoning", m.effort == "persistent"),
			})
		}
		return suggestions
	case "/fast":
		return []commandSuggestion{
			{"/fast on", current("faster output, same model", m.fastMode)},
			{"/fast off", current("standard output speed", !m.fastMode)},
		}
	case "/orchestrator":
		return []commandSuggestion{
			{"/orchestrator on", current("delegate work to subagents", m.orchestrator)},
			{"/orchestrator off", current("standard direct execution", !m.orchestrator)},
		}
	case "/archive":
		archived := m.activeAgentArchived()
		return []commandSuggestion{
			{"/archive on", current("hide from the roster", archived)},
			{"/archive off", current("show in the roster again", !archived)},
		}
	case "/limit":
		return []commandSuggestion{
			{"/limit 128k", current("128k tokens", m.contextLimit == 128000)},
			{"/limit 200k", current("200k tokens", m.contextLimit == 200000)},
			{"/limit 256k", current("256k tokens", m.contextLimit == 256000)},
			{"/limit 500k", current("500k tokens", m.contextLimit == 500000)},
			{"/limit 1M", current("1M tokens", m.contextLimit == 1000000)},
			{"/limit default", "catalog window for this model"},
		}
	case "/auto-compact":
		pct := compactPercent(m.defaultCompactRatio)
		return []commandSuggestion{
			{"/auto-compact 70", current("compact at 70%", pct == 70)},
			{"/auto-compact 80", current("compact at 80%", pct == 80)},
			{"/auto-compact 90", current("compact at 90%", pct == 90)},
			{"/auto-compact 95", current("compact at 95%", pct == 95)},
			{"/auto-compact default", "restore 90%"},
		}
	case "/permission":
		mode := m.permissionMode
		if mode == "" {
			mode = "manual"
		}
		return []commandSuggestion{
			{"/permission allow-all", current("approve everything except hard bans", mode == "allow_all")},
			{"/permission approve", current("TypeSafe reviews each REPL evaluation", mode == "approve")},
			{"/permission manual", current("ask before each review-worthy evaluation", mode == "manual")},
		}
	case "/daemon":
		return []commandSuggestion{
			{"/daemon status", "Show the connected daemon"},
			{"/daemon reconnect", "Reconnect this terminal without restarting BEAM"},
			{"/daemon restart", "Restart BEAM and reconnect this terminal"},
			{"/daemon update", "Update the daemon without restarting terminals"},
			{"/daemon stop", "Stop BEAM; /daemon restart remains available"},
		}
	case "/goal":
		return []commandSuggestion{
			{"/goal clear", "Clear the standing goal"},
			{"/goal resume", "Resume work on the standing goal"},
		}
	case "/copy":
		return []commandSuggestion{
			{"/copy", "Copy the last response to the clipboard"},
			{"/copy code", "Copy the last fenced code block"},
			{"/copy url", "Copy the last URL in the transcript"},
		}
	case "/login":
		suggestions := []commandSuggestion{}
		for _, status := range m.auth.providers() {
			suggestions = append(suggestions, commandSuggestion{"/login " + status.Provider, statusBadge(status)})
		}
		return suggestions
	case "/model":
		suggestions := []commandSuggestion{}
		for _, choice := range m.catalogChoices() {
			key := modelKey(choice.provider, choice.name)
			suggestions = append(suggestions, commandSuggestion{"/model " + key, current(choice.hint, choice.provider == m.provider && choice.name == m.model)})
		}
		return suggestions
	}
	return nil
}

// commandArgumentMatches reports whether a typed slash command should surface
// this suggestion. Prefix matching covers "/effort l" → "/effort low". A
// fragment anywhere in the argument covers "/model grok" → "/model xai/grok-4.6",
// which prefix matching hides because the provider sits in front of the id.
func commandArgumentMatches(suggestion, input string) bool {
	if strings.HasPrefix(suggestion, input) {
		return true
	}
	_, sugArg, sugOK := strings.Cut(suggestion, " ")
	_, inArg, inOK := strings.Cut(strings.TrimSpace(input), " ")
	if !sugOK || !inOK || inArg == "" {
		return false
	}
	return strings.Contains(strings.ToLower(sugArg), strings.ToLower(inArg))
}

func (m model) commandSuggestions() []commandSuggestion {
	value := m.composer.Value()
	input := strings.TrimSpace(value)
	parts := strings.Fields(input)
	prefix := input
	if len(parts) > 0 {
		prefix = parts[0]
	}

	// Once the command name is complete, switch from command completion to
	// argument completion so its options are visible without requiring a space.
	if len(parts) > 0 && (input == parts[0] || len(parts) > 1 || strings.HasSuffix(value, " ")) {
		if arguments := m.argumentSuggestions(parts[0]); len(arguments) > 0 {
			matches := make([]commandSuggestion, 0, len(arguments))
			for _, suggestion := range arguments {
				if commandArgumentMatches(suggestion.name, input) {
					matches = append(matches, suggestion)
				}
			}
			// Free text after the command (e.g. "/goal ship it") matches no
			// listed argument; fall through so the command row stays visible.
			if len(matches) > 0 {
				return matches
			}
		}
	}

	matches := make([]commandSuggestion, 0, len(commandSuggestions))
	for _, suggestion := range commandSuggestions {
		if strings.HasPrefix(suggestion.name, prefix) {
			matches = append(matches, suggestion)
		}
	}
	if prefix == "/" {
		return commonCommandSuggestions(matches)
	}
	return matches
}

func commonCommandSuggestions(matches []commandSuggestion) []commandSuggestion {
	byName := make(map[string]commandSuggestion, len(matches))
	for _, suggestion := range matches {
		byName[suggestion.name] = suggestion
	}
	out := make([]commandSuggestion, 0, len(commonCommandNames))
	for _, name := range commonCommandNames {
		if suggestion, ok := byName[name]; ok {
			out = append(out, suggestion)
		}
	}
	return out
}

// selectedCommandSuggestion returns the highlighted menu row, clamped to the
// current match list so a stale index after filtering cannot panic.
func (m model) selectedCommandSuggestion(matches []commandSuggestion) commandSuggestion {
	if len(matches) == 0 {
		return commandSuggestion{}
	}
	idx := m.commandSelected
	if idx < 0 {
		idx = 0
	}
	if idx >= len(matches) {
		idx = len(matches) - 1
	}
	return matches[idx]
}

// commandMenuSignature identifies the visible match set so typing that
// reshapes suggestions can reset the highlight to the first row.
func (m model) commandMenuSignature() string {
	matches := m.commandSuggestions()
	parts := make([]string, len(matches))
	for i, suggestion := range matches {
		parts[i] = suggestion.name
	}
	return strings.Join(parts, "\n")
}

// moveCommandSelection steps the highlight through the current match list.
func (m *model) moveCommandSelection(delta int) bool {
	matches := m.commandSuggestions()
	if len(matches) == 0 {
		return false
	}
	idx := m.commandSelected
	if idx < 0 {
		idx = 0
	}
	if idx >= len(matches) {
		idx = len(matches) - 1
	}
	idx += delta
	if idx < 0 {
		idx = len(matches) - 1
	}
	if idx >= len(matches) {
		idx = 0
	}
	m.commandSelected = idx
	return true
}

// completeCommand fills the composer with the highlighted suggestion (Tab).
// Completing a bare command that takes arguments appends a space so its
// options appear.
func (m model) completeCommand() (model, bool) {
	// For an exact command with arguments, first complete to the argument
	// boundary rather than unexpectedly selecting its first option.
	value := m.composer.Value()
	input := strings.TrimSpace(value)
	if value == input && len(m.argumentSuggestions(input)) > 0 {
		m.composer.SetValue(input + " ")
		m.commandSelected = 0
		m.syncComposerHeight()
		return m, true
	}

	matches := m.commandSuggestions()
	if len(matches) == 0 {
		return m, false
	}
	completion := m.selectedCommandSuggestion(matches).name
	if !strings.Contains(completion, " ") && len(m.argumentSuggestions(completion)) > 0 {
		completion += " "
	}
	if completion == m.composer.Value() {
		return m, false
	}
	m.composer.SetValue(completion)
	m.commandSelected = 0
	m.syncComposerHeight()
	return m, true
}

// acceptCommandMenu handles Enter while the slash menu is open. Incomplete
// prefixes accept the highlighted row; unknown slash input is refused rather
// than sent to the agent as a chat message.
func (m model) acceptCommandMenu() (model, tea.Cmd, bool) {
	if !m.showingCommandMenu() {
		return m, nil, false
	}
	raw := m.composer.Value()
	input := strings.TrimSpace(raw)
	matches := m.commandSuggestions()
	if len(matches) == 0 {
		if next, cmd, ok := m.runSlashCommand(input); ok {
			return next, cmd, true
		}
		m.status = "Unknown command"
		return m, nil, true
	}

	selected := m.selectedCommandSuggestion(matches).name

	// Already an exact suggestion row — run what is typed.
	if input == selected {
		next, cmd := m.handleSubmit(input)
		return next, cmd, true
	}
	for _, suggestion := range matches {
		if input == suggestion.name {
			next, cmd := m.handleSubmit(input)
			return next, cmd, true
		}
	}

	// The highlight completes the typed prefix ("/mo" → "/model", "/effort x"
	// → "/effort xhigh") or a substring of the argument ("/model grok" →
	// "/model xai/grok-4.6"). Accept it before the dispatcher can treat a
	// partial argument as an invalid free-text value.
	if selected != input && commandArgumentMatches(selected, input) {
		parts := strings.Fields(input)
		bareCommand := len(parts) == 1 && input == parts[0]
		// Bare "/effort" with an argument menu: the default highlight is the
		// first argument, which also strictly prefixes-completes the input.
		// Enter runs the bare command unless the user moved onto an argument
		// (trailing space after the command counts as "in the arg list").
		inArgumentList := strings.HasSuffix(raw, " ") || !bareCommand
		if bareCommand && !inArgumentList && strings.HasPrefix(selected, input+" ") && m.commandSelected == 0 {
			if next, cmd, ok := m.runSlashCommand(input); ok {
				return next, cmd, true
			}
		}
		next, cmd := m.handleSubmit(selected)
		return next, cmd, true
	}

	// Free-text / fully-specified forms the dispatcher recognizes even when the
	// menu only highlights the parent command ("/goal ship it").
	if next, cmd, ok := m.runSlashCommand(input); ok {
		return next, cmd, true
	}

	m.status = "Unknown command"
	return m, nil, true
}

func (m model) commandMenu() string {
	matches := m.commandSuggestions()
	selected := m.selectedCommandSuggestion(matches).name

	rows := make([]string, 0, len(matches))
	for _, suggestion := range matches {
		style := commandStyle
		marker := "  "
		if suggestion.name == selected {
			style = commandMatchStyle
			marker = "❯ "
		}
		rows = append(rows, style.Render(marker+suggestion.name)+"  "+hintStyle.Render(suggestion.description))
	}
	return strings.Join(rows, "\n")
}

func (m model) commandMenuHeight() int {
	if !m.showingCommandMenu() {
		return 0
	}
	return len(m.commandSuggestions())
}

// handleSubmit turns accepted composer text into either a slash command or a
// message to the agent.
func (m model) handleSubmit(text string) (model, tea.Cmd) {
	devLocal := rebuildOnRestart && (m.backend == nil || !m.backend.remote)
	localWhileDisconnected := text == "/exit" || text == "/daemon" || text == "/daemon status" || text == "/daemon reconnect" || text == "/daemon restart" || text == "/daemon stop" || text == "/restart-terminal" || (devLocal && (text == "/daemon update" || text == "/update"))
	if m.backendStopped && !localWhileDisconnected {
		m.resetComposer()
		m.status = "BEAM disconnected · use /daemon restart"
		return m, nil
	}
	if strings.HasPrefix(text, "/") {
		// A leading slash reserves the composer for commands. Unknown or
		// incomplete slash input must not fall through into chat.
		if next, cmd, ok := m.runSlashCommand(text); ok {
			return next, cmd
		}
		m.status = "Unknown command"
		return m, nil
	}
	return m.sendMessage(text)
}

// fastModeUpdateCmd persists the visible toggle either on the open conversation
// or as the seed for the first conversation in a blank terminal.
func (m model) fastModeUpdateCmd() tea.Cmd {
	if m.activeAgentID == "" {
		return requestCmd(m.backend, "defaults.update", map[string]any{"fast_mode": m.fastMode})
	}
	return requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "fast_mode": m.fastMode})
}

func (m *model) applyOrchestratorMode(enabled bool) tea.Cmd {
	m.orchestrator = enabled
	mode := "off"
	if enabled {
		mode = "on"
	}
	m.status = "Orchestrator Mode " + mode
	m.appendSystemReceipt("Orchestrator Mode " + mode)
	if m.activeAgentID == "" {
		if m.creatingAgent {
			v := enabled
			m.pendingOrchestrator = &v
		} else {
			m.pendingOrchestrator = nil
		}
		return nil
	}
	m.pendingOrchestrator = nil
	return requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "orchestrator": enabled})
}

func (m model) togglePersistent() (model, tea.Cmd, bool) {
	if m.effort == "persistent" {
		if m.pendingPersistent != nil {
			m.resetComposer()
			m.status = "Persistent mode update already in progress"
			return m, nil, true
		}
		restore := m.restoreOrdinaryEffort(m.activeAgentID, m.provider, m.model)
		return m.submitPersistentTransition(restore, false)
	}
	return m.submitPersistentTransition("persistent", true)
}

func (m model) submitEffort(value string) (model, tea.Cmd, bool) {
	if value == "persistent" {
		return m.submitPersistentTransition("persistent", true)
	}
	if !isOrdinaryEffort(value) {
		m.resetComposer()
		m.status = "Use /effort low, medium, high, xhigh, max, or persistent"
		return m, nil, true
	}
	m.resetComposer()
	if m.effort == "persistent" {
		// Exiting persistent mode via explicit ordinary /effort also defers to server ack.
		return m.submitPersistentTransition(value, false)
	}
	m.effort = value
	m.status = "Effort set to " + value + " · remembered for " + m.model
	m.appendSystemReceipt("Effort set to " + value + " for " + m.model)
	return m, requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "effort": value}), true
}

func (m model) submitPersistentTransition(target string, enable bool) (model, tea.Cmd, bool) {
	m.resetComposer()
	if m.pendingPersistent != nil {
		m.status = "Persistent mode update already in progress"
		return m, nil, true
	}
	if enable {
		supported, known := m.persistentCapability(m.provider, m.model)
		if known && !supported {
			msg := fmt.Sprintf("Persistent mode is not supported on %s/%s", m.provider, m.model)
			m.status = msg
			m.appendSystemReceipt(msg)
			return m, nil, true
		}
		// If capability is unknown (catalog unavailable), let the authoritative
		// server validation run and report the exact actionable error.
	}
	prev := ""
	if enable && isOrdinaryEffort(m.effort) {
		prev = m.effort
	}
	reqID := ""
	if m.backend != nil {
		reqID = m.backend.reserveRequestID()
	}
	m.pendingPersistent = &pendingPersistentUpdate{
		requestID:      reqID,
		agentID:        m.activeAgentID,
		provider:       m.provider,
		model:          m.model,
		targetEffort:   target,
		previousEffort: prev,
		restoreKey:     persistentRestoreKey(m.activeAgentID, m.provider, m.model),
		enable:         enable,
	}
	if enable {
		m.status = "Enabling persistent mode for " + m.model + "…"
	} else {
		m.status = "Setting effort to " + target + " for " + m.model + "…"
	}
	return m, requestWithIDCmd(m.backend, reqID, "agents.update", map[string]any{"agent_id": m.activeAgentID, "effort": target}), true
}

// runSlashCommand executes composer input that starts with a slash. The bool
// reports whether the text was a command; anything else is sent to the agent.
func (m model) runSlashCommand(text string) (model, tea.Cmd, bool) {
	if m.backend != nil && m.backend.remote {
		switch text {
		case "/daemon", "/daemon status":
			m.resetComposer()
			m.status = daemonStatusLine(m.backend, m.backendStopped)
			return m, nil, true
		case "/daemon reconnect":
			m.resetComposer()
			m.status = "Reconnecting to remote gateway…"
			return m, reconnectDaemonCmd(m.backend, 0, false, m.nextConnectionGen()), true
		case "/daemon restart", "/daemon stop":
			m.resetComposer()
			m.status = "Remote gateway lifecycle is managed by its host; this command is unavailable in remote mode"
			return m, nil, true
		case "/update", "/daemon update":
			m.resetComposer()
			m.status = "Remote gateway updates are managed by its host; update the container image instead"
			return m, nil, true
		}
	}
	switch text {
	case "/exit":
		return m, tea.Quit, true
	case "/answer":
		m.resetComposer()
		if m.pendingQuestion != nil {
			m.openQuestionPanel()
			return m, nil, true
		}
		if m.pendingSecret != nil {
			m.openSecretPanel()
			return m, nil, true
		}
		m.status = "No pending question"
		return m, nil, true
	case "/login":
		m.resetComposer()
		next, cmd := m.openLogin()
		return next, cmd, true
	case "/help":
		m.resetComposer()
		m.showHelp = true
		// Refresh credentials so the provider block is current, not the report
		// captured when the terminal started.
		return m, requestCmd(m.backend, "auth.status", nil), true
	case "/settings":
		m.resetComposer()
		m.showSettings = true
		m.settingsSelected = settingsPermissionMode
		return m, tea.Batch(
			requestCmd(m.backend, "auth.status", nil),
			requestCmd(m.backend, "channels.list", nil),
			requestCmd(m.backend, "defaults.get", nil),
		), true
	case "/effort":
		m.resetComposer()
		m.status = fmt.Sprintf("Effort: %s", m.effort)
		return m, nil, true
	case "/persistent":
		return m.togglePersistent()
	case "/limit":
		m.resetComposer()
		m.status = contextLimitStatus(m.contextLimit, m.model)
		return m, nil, true
	case "/auto-compact":
		m.resetComposer()
		m.status = fmt.Sprintf("Auto-compact at %d%%", compactPercent(m.defaultCompactRatio))
		return m, nil, true
	case "/permission":
		m.resetComposer()
		m.status = "Permission mode: " + strings.ReplaceAll(m.permissionMode, "_", "-")
		return m, nil, true
	case "/status":
		m.resetComposer()
		m.status = m.statusSummary()
		return m, nil, true
	case "/daemon", "/daemon status":
		m.resetComposer()
		m.status = "Checking daemon…"
		return m, daemonStatusCmd(m.backend, m.backendStopped), true
	case "/daemon reconnect":
		m.resetComposer()
		m.status = "Reconnecting to daemon…"
		return m, reconnectDaemonCmd(m.backend, 0, false, m.nextConnectionGen()), true
	case "/daemon restart":
		m.resetComposer()
		m.status = "Restarting daemon…"
		return m, restartDaemonCmd(m.nextConnectionGen()), true
	case "/daemon stop":
		m.resetComposer()
		m.status = "Stopping daemon…"
		return m, stopDaemonCmd(m.nextConnectionGen()), true
	case "/daemon update":
		m.resetComposer()
		if rebuildOnRestart {
			m.status = "Restarting daemon…"
			return m, restartDaemonCmd(m.nextConnectionGen()), true
		}
		if m.updating {
			m.status = "Update already in progress"
			return m, nil, true
		}
		m.updating = true
		m.status = "Checking for updates…"
		return m, updateRequestCmd(m.backend, "latest", false), true
	case "/update":
		m.resetComposer()
		if m.updating {
			m.status = "Update already in progress"
			return m, nil, true
		}
		if rebuildOnRestart {
			clientDir, err := findClientDir()
			if err != nil {
				m.status = "Update failed: " + err.Error()
				return m, nil, true
			}
			m.updating = true
			m.devUpdating = true
			m.status = "Rebuilding terminal…"
			return m, rebuildTerminalForDevUpdateCmd(clientDir), true
		}
		m.updating = true
		m.status = "Checking for updates…"
		return m, updateRequestCmd(m.backend, "latest", true), true
	case "/version":
		m.resetComposer()
		m.showVersion = true
		m.versionRefreshing = true
		m.versionError = ""
		return m, requestCmd(m.backend, "server.version", nil), true
	case "/restart-terminal":
		m.resetComposer()
		next, cmd := m.restartTerminal()
		return next, cmd, true
	case "/find":
		m.resetComposer()
		next, cmd := m.openAgentSearch()
		return next, cmd, true
	case "/tasks":
		m.resetComposer()
		m.showBoard = true
		m.boardColumn = 0
		m.boardSelected = 0
		m.boardLoading = true
		return m, requestCmd(m.backend, "board.snapshot", nil), true
	case "/jobs":
		m.resetComposer()
		next, cmd := m.openJobsOverlay()
		return next, cmd, true
	case "/model":
		m.resetComposer()
		m.showModelList = true
		m.modelFilter = ""
		m.selectedModel = 0
		for index, choice := range m.pickerChoices() {
			if (choice.provider == m.provider || m.provider == "") && choice.name == m.model {
				m.selectedModel = index
			}
		}
		m.status = fmt.Sprintf("%s/%s · %s", m.provider, m.model, m.effort)
		return m, nil, true
	case "/stop":
		m.resetComposer()
		if !m.isGenerating() {
			m.status = "No active run to stop"
			return m, nil, true
		}
		m.status = "Stopping…"
		return m, requestCmd(m.backend, "conversation.cancel", map[string]string{"agent_id": m.activeAgentID}), true

	case "/copy":
		m.resetComposer()
		cmd := m.copyLastAssistant()
		return m, cmd, true
	case "/copy code":
		m.resetComposer()
		cmd := m.copyLastCodeBlock()
		return m, cmd, true
	case "/copy url":
		m.resetComposer()
		cmd := m.copyLastURL()
		return m, cmd, true
	case "/compact":
		m.resetComposer()
		return m.startManualCompact("")

	case "/fast":
		m.resetComposer()
		m.fastMode = !m.fastMode
		mode := "off"
		if m.fastMode {
			mode = "on"
		}
		m.status = "Fast Mode " + mode
		return m, m.fastModeUpdateCmd(), true

	case "/orchestrator":
		m.resetComposer()
		cmd := m.applyOrchestratorMode(!m.orchestrator)
		return m, cmd, true

	case "/delete":

		m.resetComposer()
		m.prepareDelete(m.activeAgentID)
		m.status = "Deleting agent…"
		return m, requestCmd(m.backend, "agents.delete", map[string]string{"agent_id": m.activeAgentID}), true
	case "/clear":
		m.resetComposer()
		if m.activeAgentID == "" {
			m.status = "No conversation to clear"
			return m, nil, true
		}
		m.status = "Clearing…"
		return m, requestCmd(m.backend, "conversation.clear", map[string]string{"agent_id": m.activeAgentID}), true
	case "/archive", "/archive on":

		return m.applyArchiveCommand(true)
	case "/archive off":
		return m.applyArchiveCommand(false)
	case "/worktree":
		m.resetComposer()
		next, cmd := m.openWorktreePicker()
		return next, cmd, true
	case "/new":
		m.resetComposer()
		next, cmd, _ := m.openNewAgentTerminal()

		next.layoutConversation()
		return next, cmd, true
	case "/goal":
		m.resetComposer()
		m.appendSystemReceipt(goalStatusLine(m.goal, m.goalStatus, m.goalTurns))
		return m, nil, true
	case "/goal clear":
		m.resetComposer()
		m.appendSystemReceipt("Cleared standing goal")
		return m, requestCmd(m.backend, "conversation.goal", map[string]string{"agent_id": m.activeAgentID, "action": "clear"}), true
	case "/goal resume":
		m.resetComposer()
		m.loading = true
		m.appendSystemReceipt("Resumed work on standing goal")
		m.generationStarted = time.Now()
		m.spinnerFrame = 0
		spin := m.startSpinner()
		return m, tea.Batch(requestCmd(m.backend, "conversation.goal", map[string]string{"agent_id": m.activeAgentID, "action": "resume"}), spin), true
	case "/resume":
		return m.runSlashCommand("/find")
	}
	if strings.HasPrefix(text, "/goal ") {
		goal := strings.TrimSpace(strings.TrimPrefix(text, "/goal "))
		switch strings.ToLower(goal) {
		case "clear":
			m.resetComposer()
			m.appendSystemReceipt("Cleared standing goal")
			return m, requestCmd(m.backend, "conversation.goal", map[string]string{"agent_id": m.activeAgentID, "action": "clear"}), true
		case "resume":
			m.resetComposer()
			m.loading = true
			m.appendSystemReceipt("Resumed work on standing goal")
			m.generationStarted = time.Now()
			m.spinnerFrame = 0
			spin := m.startSpinner()
			return m, tea.Batch(requestCmd(m.backend, "conversation.goal", map[string]string{"agent_id": m.activeAgentID, "action": "resume"}), spin), true
		}
		if goal == "" {
			m.resetComposer()
			m.status = "Use /goal <text>, /goal clear, or /goal resume"
			return m, nil, true
		}
		m.resetComposer()
		m.loading = true
		m.appendSystemReceipt("Set standing goal: " + goal)
		m.generationStarted = time.Now()
		m.spinnerFrame = 0
		spin := m.startSpinner()
		return m, tea.Batch(requestCmd(m.backend, "conversation.goal", map[string]any{"agent_id": m.activeAgentID, "action": "set", "goal": goal}), spin), true
	}

	if strings.HasPrefix(text, "/permission ") {
		value := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(text, "/permission ")))
		mode := strings.ReplaceAll(value, "-", "_")
		switch mode {
		case "allow_all", "approve", "manual":
		default:
			m.resetComposer()
			m.status = "Use /permission allow-all, approve, or manual"
			return m, nil, true
		}
		m.resetComposer()
		m.permissionMode = mode
		m.status = "Permission mode set to " + strings.ReplaceAll(mode, "_", "-")
		m.appendSystemReceipt("Permission mode set to " + strings.ReplaceAll(mode, "_", "-"))
		return m, requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "permission_mode": mode}), true
	}

	if strings.HasPrefix(text, "/archive ") {
		mode := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(text, "/archive ")))
		if mode != "on" && mode != "off" {
			m.resetComposer()
			m.status = "Use /archive on or /archive off"
			return m, nil, true
		}
		return m.applyArchiveCommand(mode == "on")
	}

	if strings.HasPrefix(text, "/fast ") {
		mode := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(text, "/fast ")))
		if mode != "on" && mode != "off" {
			m.resetComposer()
			m.status = "Use /fast on or /fast off"
			return m, nil, true
		}
		m.resetComposer()
		m.fastMode = mode == "on"
		m.status = "Fast Mode " + mode
		m.appendSystemReceipt("Fast Mode " + mode)
		return m, m.fastModeUpdateCmd(), true
	}

	if strings.HasPrefix(text, "/orchestrator ") {
		mode := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(text, "/orchestrator ")))
		if mode != "on" && mode != "off" {
			m.resetComposer()
			m.status = "Use /orchestrator on or /orchestrator off"
			return m, nil, true
		}
		m.resetComposer()
		cmd := m.applyOrchestratorMode(mode == "on")
		return m, cmd, true
	}

	if strings.HasPrefix(text, "/limit ") {
		raw := strings.TrimSpace(strings.TrimPrefix(text, "/limit "))
		limit, clear, err := parseContextLimit(raw)
		if err != nil {
			m.resetComposer()
			m.status = "Use /limit 200k, /limit 1M, or /limit default"
			return m, nil, true
		}
		m.resetComposer()
		var value any
		if clear {
			value = nil
			if catalog := m.catalogLimitFor(m.provider, m.model); catalog > 0 {
				m.contextLimit = catalog
			}
			m.status = "Context limit restored to catalog for " + m.model
			m.appendSystemReceipt("Context limit restored to catalog for " + m.model)
		} else {
			value = limit
			m.contextLimit = limit
			m.status = "Context limit " + formatTokenLimit(limit) + " · remembered for " + m.model
			m.appendSystemReceipt("Context limit set to " + formatTokenLimit(limit) + " for " + m.model)
		}
		m.rememberModelContextLimit(m.provider, m.model, m.contextLimit, clear)
		if m.activeAgentID == "" {
			m.defaultContextLimit = limit
			return m, requestCmd(m.backend, "defaults.update", map[string]any{"context_limit": value}), true
		}
		return m, requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "context_limit": value}), true
	}

	if strings.HasPrefix(text, "/compact ") {
		focus := strings.TrimSpace(strings.TrimPrefix(text, "/compact "))
		m.resetComposer()
		return m.startManualCompact(focus)
	}

	if strings.HasPrefix(text, "/auto-compact ") {
		raw := strings.TrimSpace(strings.TrimPrefix(text, "/auto-compact "))
		ratio, clear, err := parseCompactRatio(raw)
		if err != nil {
			m.resetComposer()
			m.status = "Use /auto-compact 80 or /auto-compact default"
			return m, nil, true
		}
		m.resetComposer()
		var value any
		if clear {
			value = nil
			m.defaultCompactRatio = 0.9
			m.status = "Auto-compact restored to 90%"
			m.appendSystemReceipt("Auto-compact restored to 90%")
		} else {
			value = ratio
			m.defaultCompactRatio = ratio
			m.status = fmt.Sprintf("Auto-compact at %d%%", compactPercent(ratio))
			m.appendSystemReceipt(fmt.Sprintf("Auto-compact set to %d%%", compactPercent(ratio)))
		}
		return m, requestCmd(m.backend, "defaults.update", map[string]any{"compact_ratio": value}), true
	}

	if strings.HasPrefix(text, "/effort ") {
		value := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(text, "/effort ")))
		return m.submitEffort(value)
	}

	if strings.HasPrefix(text, "/login ") {
		provider := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(text, "/login ")))
		m.resetComposer()
		next, cmd := m.openLogin()
		next.loginTarget = provider
		return next, cmd, true
	}

	if strings.HasPrefix(text, "/worktree ") {
		branch := strings.TrimSpace(strings.TrimPrefix(text, "/worktree "))
		m.resetComposer()
		if branch == "" {
			next, cmd := m.openWorktreePicker()
			return next, cmd, true
		}
		next := m.confirmNewWorktree(branch)
		cmd := tea.Cmd(nil)
		if len(next.worktrees) == 0 {
			next.worktreeLoading = true
			cmd = requestCmd(m.backend, "worktree.list", nil)
		}
		return next, cmd, true
	}

	if strings.HasPrefix(text, "/model ") {

		value := strings.TrimSpace(strings.TrimPrefix(text, "/model "))
		if value == "" {
			return m.runSlashCommand("/model")
		}
		if provider, model, ok := m.resolveModelArgument(value); ok {
			m.resetComposer()
			next, cmd := m.requestModelSwitch(provider, model)
			return next, cmd, true
		}
		// A fragment like "grok" is not a catalog key. Open the picker on that
		// filter so every match is visible instead of guessing provider "codex".
		m.resetComposer()
		m.showModelList = true
		m.modelFilter = value
		m.selectedModel = 0
		m.clampModelSelection()
		return m, nil, true
	}
	return m, nil, false
}

// appendSystemReceipt appends a local system notice row to the transcript so
// state changes leave a clean, durable receipt in the conversation.
func (m *model) appendSystemReceipt(notice string) {
	if notice == "" {
		return
	}
	m.messages = append(m.messages, message{role: "System", body: notice})
	m.renderedMessages = nil
	m.refreshFollowingBottom()
}

// applyArchiveCommand hides or restores the open conversation. Archive keeps
// the transcript so the user can reopen it; only a later user message or
// /archive off brings it back to the roster. Archiving leaves the conversation
// and opens the roster so the user is not staring at a chat they just hid.
func (m model) applyArchiveCommand(archive bool) (model, tea.Cmd, bool) {
	m.resetComposer()
	if m.activeAgentID == "" {
		m.status = "No conversation to archive"
		return m, nil, true
	}
	for index, agent := range m.agents {
		if agent.ID == m.activeAgentID {
			m.agents[index].Archived = archive
			break
		}
	}
	rpc := requestCmd(m.backend, "agents.archive", map[string]any{"agent_id": m.activeAgentID, "archived": archive})
	if !archive {
		m.status = "Restored from archive"
		return m, rpc, true
	}
	m.status = "Archived"
	m.showAgentList = true
	m.showArchivedAgents = false
	if neighbor := m.deleteFallbackAgent(m.activeAgentID); neighbor != "" {
		m.selectAgent(neighbor)
	}
	m.clampAgentSelection()
	return m, tea.Batch(rpc, m.agentsListCmd(), m.startSpinner()), true
}

// sendMessage puts composer text on the wire, queueing it when a run is live.
func (m model) sendMessage(text string) (model, tea.Cmd) {
	// Pending chips ride this send: text snippets inline below the typed
	// message, image metadata travels as the request's attachments list. A
	// still-uploading image would silently drop from the message, so the send
	// waits for its metadata instead.
	if m.attachmentUploadPending() {
		m.status = "Still uploading an attachment — try again in a moment"
		return m, nil
	}
	text, activeAttachments := m.prepareOutboundAttachmentsAndText(text)
	text = appendTextAttachments(text, activeAttachments)
	text = strings.TrimSpace(text)
	attachments := imageAttachmentPayload(activeAttachments)
	encodedAttachments := encodeAttachments(apiAttachmentsFromPending(activeAttachments))
	m.pendingAttachments = nil
	m.nextImageToken = 0
	m.pastedBlocks = nil
	m.nextPasteToken = 0
	if text == "" && len(attachments) == 0 {
		m.resetComposer()
		return m, nil
	}
	sendParams := map[string]any{"agent_id": m.activeAgentID, "text": text}
	if len(attachments) > 0 {
		sendParams["attachments"] = attachments
	}
	// Any user message answers a pending Brood.ask; the server clears its
	// state and broadcasts question.cleared, so mirror that optimistically.
	m.clearPendingQuestion()
	m.recordUserSend(text)
	m.clearMessageHistoryNavigation()
	// The text is on its way to the server, so this conversation has no draft
	// any more. A stored copy (saved when the user switched away before
	// sending) would otherwise be handed back on the next re-entry as a draft
	// they had already sent.
	delete(m.conversationDrafts, m.activeAgentID)
	m.resetComposer()
	if m.activeAgentID == "" {
		// The blank terminal has no agent yet: allocate one now and send this
		// text as soon as the create response names it (update.go). Nothing is
		// created merely by launching, so an unused project stays clean.
		m.messages = append(m.messages, message{role: "You", body: text, attachments: encodedAttachments})
		m.refreshFollowingBottom()
		m.pendingSendText = text
		m.loading = true
		m.status = "Starting a conversation…"
		m.generationStarted = time.Now()
		if m.creatingAgent {
			return m, nil
		}
		m.creatingAgent = true
		var createParams any
		if m.orchestrator {
			createParams = map[string]any{"orchestrator": true}
		}
		return m, tea.Batch(requestCmd(m.backend, "agents.create", createParams), m.startSpinner())
	}
	if m.shouldQueueSend() {
		// Render the queue row before the request crosses the stdio boundary. The
		// inbox.queued event reconciles this optimistic row instead of duplicating it.
		m.queuedInbox = append(m.queuedInbox, message{role: "Queued", body: text, attachments: encodedAttachments})
		m.queuedMessages = len(m.queuedInbox)
		m.refreshFollowingBottom()
		return m, requestCmd(m.backend, "conversation.send", sendParams)
	}
	// Render locally before waiting for the asynchronous stdio event/response.
	// This keeps the terminal responsive even if those messages are reordered
	// behind a provider start or a busy backend.
	m.messages = append(m.messages, message{role: "You", body: text, attachments: encodedAttachments})
	m.refreshFollowingBottom()
	m.loading = true
	m.status = "Thinking…"
	m.generationStarted = time.Now()
	m.incomingChars = 0
	m.spinnerFrame = 0
	m.receiving = false
	m.reasoning = false
	m.currentThought = ""
	m.toolActivity = ""
	m.layoutConversation()
	spin := m.startSpinner()
	return m, tea.Batch(requestCmd(m.backend, "conversation.send", sendParams), spin)
}

func (m model) shouldQueueSend() bool {
	if m.isGenerating() || m.loading {
		return true
	}
	if len(m.queuedInbox) > 0 || len(m.steerInbox) > 0 {
		return true
	}
	if m.activeAgentID != "" {
		for _, agent := range m.agents {
			if agent.ID == m.activeAgentID && agent.Status == "running" {
				return true
			}
		}
	}
	return false
}

func contextLimitStatus(limit int, model string) string {
	if limit <= 0 {
		if model == "" {
			return "Context limit: catalog"
		}
		return "Context limit: catalog for " + model
	}
	if model == "" {
		return "Context limit: " + formatTokenLimit(limit)
	}
	return "Context limit: " + formatTokenLimit(limit) + " · " + model
}

func formatTokenLimit(n int) string {
	if n <= 0 {
		return "catalog"
	}
	if n%1_000_000 == 0 {
		return strconv.Itoa(n/1_000_000) + "M"
	}
	if n%1000 == 0 {
		return strconv.Itoa(n/1000) + "k"
	}
	return strconv.Itoa(n)
}

func compactPercent(ratio float64) int {
	if ratio <= 0 {
		return 90
	}
	return int(math.Round(ratio * 100))
}

func parseContextLimit(raw string) (int, bool, error) {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.ReplaceAll(s, ",", "")
	s = strings.ReplaceAll(s, "_", "")
	s = strings.TrimSpace(strings.TrimSuffix(s, "tokens"))
	s = strings.TrimSpace(s)
	switch s {
	case "default", "clear", "auto", "catalog":
		return 0, true, nil
	}
	if s == "" {
		return 0, false, strconv.ErrSyntax
	}
	multiplier := 1.0
	if strings.HasSuffix(s, "m") {
		multiplier = 1_000_000
		s = strings.TrimSuffix(s, "m")
	} else if strings.HasSuffix(s, "k") {
		multiplier = 1000
		s = strings.TrimSuffix(s, "k")
	}
	value, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return 0, false, err
	}
	limit := int(math.Round(value * multiplier))
	if limit < 8000 || limit > 10_000_000 {
		return 0, false, strconv.ErrRange
	}
	return limit, false, nil
}

func parseCompactRatio(raw string) (float64, bool, error) {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.TrimSuffix(s, "%")
	s = strings.TrimSpace(s)
	switch s {
	case "default", "clear":
		return 0, true, nil
	}
	value, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return 0, false, err
	}
	if value > 1 {
		value = value / 100
	}
	if value < 0.50 || value > 0.99 {
		return 0, false, strconv.ErrRange
	}
	return value, false, nil
}
