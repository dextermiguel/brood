package main

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/textarea"
	tea "github.com/charmbracelet/bubbletea"
)

type spinnerTickMsg time.Time
type gitBranchResultMsg struct {
	dir    string
	branch string
}
type handoffTickMsg struct {
	token string
	at    time.Time
}

var spinnerFrames = []string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

func parseSGRMouseFragments(s string) ([]tea.MouseMsg, bool) {
	if s == "" {
		return nil, false
	}
	var out []tea.MouseMsg
	rest := s
	for len(rest) > 0 {
		if !strings.HasPrefix(rest, "[<") {
			return nil, false
		}
		rest = rest[2:]
		semi1 := strings.IndexByte(rest, ';')
		if semi1 <= 0 {
			return nil, false
		}
		btn, err := strconv.Atoi(rest[:semi1])
		if err != nil {
			return nil, false
		}
		rest = rest[semi1+1:]
		semi2 := strings.IndexByte(rest, ';')
		if semi2 <= 0 {
			return nil, false
		}
		x, err := strconv.Atoi(rest[:semi2])
		if err != nil {
			return nil, false
		}
		rest = rest[semi2+1:]
		end := strings.IndexAny(rest, "Mm")
		if end <= 0 {
			return nil, false
		}
		y, err := strconv.Atoi(rest[:end])
		if err != nil {
			return nil, false
		}
		action := tea.MouseActionPress
		if rest[end] == 'm' {
			action = tea.MouseActionRelease
		}
		button := tea.MouseButtonNone
		switch btn {
		case 64:
			button = tea.MouseButtonWheelUp
		case 65:
			button = tea.MouseButtonWheelDown
		}
		out = append(out, tea.MouseMsg{
			X:      x - 1,
			Y:      y - 1,
			Action: action,
			Button: button,
		})
		rest = rest[end+1:]
	}
	return out, len(out) > 0
}

func tickSpinner() tea.Cmd {
	return tea.Tick(100*time.Millisecond, func(at time.Time) tea.Msg { return spinnerTickMsg(at) })
}

func pollGitBranch(dir string) tea.Cmd {
	return tea.Tick(2*time.Second, func(time.Time) tea.Msg {
		return gitBranchResultMsg{dir: dir, branch: detectGitBranch(dir)}
	})
}

// The spinner animates while visible progress is in flight: the open run,
// loading transitions, agent-list rows, or fleet activity in the status bar.
func (m model) spinnerRunning() bool {
	// Agent status is only a last-known snapshot after stdout closes. Never let
	// stale "running" rows keep scheduling animation against a dead backend.
	if m.backendStopped {
		return false
	}
	// Loading a newly created or selected terminal has no generation timestamp,
	// but still needs visible progress and must keep input locked.
	if m.creatingAgent || m.retrieving || m.isGenerating() || m.activeCompacting() {
		return true
	}
	// The top bar shows fleet activity when the agent list is closed, so a
	// background run must keep the ticker alive or that status spinner freezes.
	for _, agent := range m.agents {
		if agent.Status == "running" || agent.Status == "compacting" {
			return true
		}
	}
	return false
}

// startSpinner keeps exactly one ticker in flight, so the frame rate stays
// constant no matter how many events ask for animation.
func (m *model) startSpinner() tea.Cmd {
	if m.spinnerTicking || !m.spinnerRunning() {
		return nil
	}
	m.spinnerTicking = true
	return tickSpinner()
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	next, cmd := m.update(msg)
	updated := next.(model)
	if refill := updated.maybeFillHistoryViewport(); refill != nil {
		return updated, tea.Batch(cmd, refill)
	}
	return updated, cmd
}

func (m model) update(msg tea.Msg) (tea.Model, tea.Cmd) {
	next, cmd := m.updateModel(msg)
	if concrete, ok := next.(model); ok {
		concrete.trackStatus(msg, time.Now())
		concrete.reportHerdr()
		// Inline mode spills settled entries into native scrollback once per
		// update, after every handler has finished mutating the transcript.
		if flush := concrete.inlineFlush(); flush != nil {
			cmd = sequenceInlineFlush(flush, cmd)
		}
		return concrete, cmd
	}
	return next, cmd
}

// trackStatus stamps m.status changes so the footer's system slot can treat
// them as fresh transient feedback for statusNoticeTTL. Failure envelopes
// (request errors, assistant.failed) also write m.status, but run errors
// belong only in the transcript's system rows — their status copy is marked
// stale so the slot never duplicates them.
func (m *model) trackStatus(msg tea.Msg, now time.Time) {
	if m.status == m.statusSeen {
		return
	}
	m.statusSeen = m.status
	if envelope, ok := msg.(protocolEnvelopeMsg); ok &&
		(envelope.message.Type == "error" || envelope.message.Event == "assistant.failed") {
		m.statusChangedAt = time.Time{}
		return
	}
	// Lifecycle labels are not notices: Thinking… already lives on the ticker,
	// Connected is the idle sentinel, and Connecting… belongs on the top bar.
	if m.status == "Thinking…" || m.status == "Connected" || m.status == connectingStatusLabel {
		m.statusChangedAt = time.Time{}
		return
	}
	m.statusChangedAt = now
}

func (m model) updateModel(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {

	case spinnerTickMsg:
		next, cmd := m.handleSpinnerTick()
		return next, cmd
	case gitBranchResultMsg:
		currentDir := m.gitBranchSourceDir()
		if msg.dir == currentDir {
			m.applyGitBranch(msg.dir, msg.branch)
		}
		return m, pollGitBranch(currentDir)
	case clipboardPasteResultMsg:
		return m.handleClipboardPasteResult(msg)
	case attachFileResultMsg:
		return m.handleAttachFileResult(msg)
	case daemonStatusMsg:
		m.status = msg.line
		return m, nil
	case handoffTickMsg:
		next, cmd := m.handleHandoffTick(msg)
		return next, cmd
	case copyFlashExpiredMsg:
		next, cmd := m.handleCopyFlashExpired(msg)
		return next, cmd
	case selectionFlashExpiredMsg:
		return m.handleSelectionFlashExpired(msg)
	case queueSyncTickMsg:
		if m.queueSyncPending && msg.seq == m.queueSyncSeq {
			m.queueSyncVisible = true
		}
		return m, nil
	case protocolEnvelopeMsg:
		next, cmd := m.handleProtocolEnvelope(msg)
		return next, cmd
	case daemonLifecycleMsg:
		next, cmd := m.handleDaemonLifecycle(msg)
		return next, cmd
	case gatewaySwitchMsg:
		next, cmd := m.handleGatewaySwitch(msg)
		return next, cmd
	case terminalRebuiltMsg:
		return m.handleTerminalRebuilt(msg)
	case devUpdateBroadcastFailedMsg:
		if m.devUpdating && m.devUpdateTarget != "" && !m.devUpdateDaemonRestarting && m.devUpdateBroadcastID != 0 && msg.id == m.devUpdateBroadcastID {
			warn := "could not notify peer terminals"
			if msg.err != nil {
				warn = fmt.Sprintf("could not notify peer terminals: %v", msg.err)
			}
			m.devUpdateWarning = appendDevUpdateWarning(m.devUpdateWarning, warn)
			m.status = "Restarting daemon… (" + warn + ")"
			m.devUpdateBroadcastID = 0
			m.devUpdateDaemonRestarting = true
			m.updateRestarting = true
			return m, devUpdateRestartDaemonCmd(m.devUpdateTarget, m.devUpdateWarning)
		}
		return m, nil
	case devUpdateBroadcastTimeoutMsg:
		if m.devUpdating && m.devUpdateTarget != "" && !m.devUpdateDaemonRestarting && m.devUpdateBroadcastID != 0 && msg.id == m.devUpdateBroadcastID {
			warn := "timed out notifying peer terminals"
			m.devUpdateWarning = appendDevUpdateWarning(m.devUpdateWarning, warn)
			m.status = "Restarting daemon… (" + warn + ")"
			m.devUpdateBroadcastID = 0
			m.devUpdateDaemonRestarting = true
			m.updateRestarting = true
			return m, devUpdateRestartDaemonCmd(m.devUpdateTarget, m.devUpdateWarning)
		}
		return m, nil
	case devUpdateDaemonRestartedMsg:
		return m.handleDevUpdateDaemonRestarted(msg)
	case tea.KeyMsg:
		// Any keypress dismisses a mouse selection (selection.go).
		m.clearSelection()
		next, cmd, ok := m.handleKey(msg)
		if ok {
			return next, cmd
		}
		m = next
	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
		m.resize()
	case tea.MouseMsg:
		// The wheel owns the transcript (mouse.go). Returning here keeps mouse
		// events out of the composer, which would otherwise see them as input.
		return m.handleMouse(msg)
	}
	var cmd tea.Cmd
	if m.showAgentSearch {
		m.agentSearch, cmd = m.agentSearch.Update(msg)
		return m, cmd
	}
	// Typing that reshapes the slash-menu match list resets the highlight to
	// the top row so a stale selection never targets a different command.
	signature := m.commandMenuSignature()
	mentionSignature := m.mentionMenuSignature()
	m.composer, cmd = m.composer.Update(msg)
	m.syncInlineTokens()
	m.noteComposerEdit()
	if m.commandMenuSignature() != signature {
		m.commandSelected = 0
	}
	if m.mentionMenuSignature() != mentionSignature {
		m.mentionSelected = 0
		if m.mentionDismissed != "" && m.mentionDismissed != m.mentionMenuSignature() {
			m.mentionDismissed = ""
		}
	}
	m.syncComposerHeight()
	m.layoutConversation()
	if fetch := m.maybeRequestProjectFiles(); fetch != nil {
		return m, tea.Batch(cmd, fetch)
	}
	return m, cmd
}

func (m model) handleSpinnerTick() (model, tea.Cmd) {
	m.spinnerTicking = false
	if m.spinnerRunning() {
		m.spinnerFrame = (m.spinnerFrame + 1) % len(spinnerFrames)
		spin := m.startSpinner()
		return m, spin
	}
	return m, nil
}

func (m model) handleProtocolEnvelope(msg protocolEnvelopeMsg) (model, tea.Cmd) {
	if msg.message.sourceID != 0 && m.backend != nil && msg.message.sourceID != m.backend.connectionID {
		return m, nil
	}
	wasHandoff := m.handoffToken
	m.applyProtocol(msg.message)
	var handoffCmd tea.Cmd
	if wasHandoff == "" && m.handoffToken != "" {
		handoffCmd = handoffTick(m.handoffToken)
	}
	var restartAsyncCmd tea.Cmd
	if m.autoRestartTerminal {
		m.autoRestartTerminal = false
		var next model
		var cmd tea.Cmd
		if target := m.autoRestartTarget; target != "" {
			m.autoRestartTarget = ""
			next, cmd = m.restartTerminalTo(target)
		} else {
			next, cmd = m.restartTerminal()
		}
		if cmd != nil && hasTerminalRestartTarget() {
			return next, cmd
		}
		m = next
		restartAsyncCmd = cmd
	}
	if m.devUpdateNeedsDaemonRestart {
		m.devUpdateNeedsDaemonRestart = false
		m.devUpdateBroadcastID = 0
		m.devUpdateDaemonRestarting = true
		m.updateRestarting = true
		cmd := devUpdateRestartDaemonCmd(m.devUpdateTarget, m.devUpdateWarning)
		if m.backendStopped {
			return m, cmd
		}
		return m, tea.Batch(cmd, waitForProtocol(m.backend), handoffCmd, restartAsyncCmd)
	}
	// A closed message channel would otherwise re-arm into a hot loop of
	// instant error envelopes; once the backend is gone, stop pumping.
	if m.backendStopped {
		if m.devUpdating && m.devUpdateTarget != "" {
			if !m.devUpdateDaemonRestarting {
				warn := "could not notify peer terminals: daemon disconnected"
				m.devUpdateWarning = appendDevUpdateWarning(m.devUpdateWarning, warn)
				m.status = "Restarting daemon… (" + warn + ")"
				m.devUpdateBroadcastID = 0
				m.devUpdateDaemonRestarting = true
				m.updateRestarting = true
				return m, devUpdateRestartDaemonCmd(m.devUpdateTarget, m.devUpdateWarning)
			}
			return m, nil
		}
		delay := reconnectBackoff(m.reconnectAttempts)
		if m.updateRestarting {
			m.status = updateRestartingStatus
		} else if m.reconnectAttempts > 0 {
			m.status = fmt.Sprintf("BEAM disconnected · reconnecting (attempt %d)…", m.reconnectAttempts)
		} else {
			m.status = "BEAM disconnected · reconnecting…"
		}
		return m, reconnectDaemonCmd(m.backend, delay, true, m.nextConnectionGen())
	}
	m.reconnectAttempts = 0
	if m.redirectAgentID != "" {
		agentID := m.redirectAgentID
		m.redirectAgentID = ""
		m.saveAgentDraft()
		m.saveConversationView()
		m.openPendingAgent(agentID, "Switching agent…")
		m.selectAgent(agentID)
		return m, tea.Batch(requestCmd(m.backend, "conversation.get", conversationGetParams(agentID, 0)), waitForProtocol(m.backend))
	}
	if m.pendingOrchestrator != nil && m.activeAgentID != "" && !m.creatingAgent {
		enabled := *m.pendingOrchestrator
		m.pendingOrchestrator = nil
		m.orchestrator = enabled
		m.orchestratorUpdateInFlight = true
		return m, tea.Batch(requestCmd(m.backend, "agents.update", map[string]any{"agent_id": m.activeAgentID, "orchestrator": enabled}), waitForProtocol(m.backend))
	}
	// A message typed into the blank terminal waits for its agent's ID (and any
	// queued orchestrator mode update so the first turn runs in the chosen mode).
	if m.pendingSendText != "" && m.activeAgentID != "" && !m.creatingAgent && !m.orchestratorUpdateInFlight {
		text := m.pendingSendText
		m.pendingSendText = ""
		return m, tea.Batch(requestCmd(m.backend, "conversation.send", map[string]string{"agent_id": m.activeAgentID, "text": text}), waitForProtocol(m.backend))
	}
	if m.createAfterAgentList {
		m.createAfterAgentList = false
		var createParams any
		if m.orchestrator {
			createParams = map[string]any{"orchestrator": true}
		}
		return m, tea.Batch(requestCmd(m.backend, "agents.create", createParams), waitForProtocol(m.backend))
	}
	if m.refreshAgentsForRequested {
		m.refreshAgentsForRequested = false
		return m, tea.Batch(m.agentsListCmd(), waitForProtocol(m.backend), handoffCmd, restartAsyncCmd)
	}
	if m.loadAfterAgentList && m.activeAgentID != "" {
		m.loadAfterAgentList = false
		m.retrieving = true
		m.loading = true
		m.status = "Retrieving…"
		return m, tea.Batch(requestCmd(m.backend, "conversation.get", conversationGetParams(m.activeAgentID, 0)), waitForProtocol(m.backend), handoffCmd, restartAsyncCmd)
	}
	if m.refreshAgentsAfterDelete {
		m.refreshAgentsAfterDelete = false
		return m, tea.Batch(m.agentsListCmd(), waitForProtocol(m.backend))
	}
	if m.refreshChannels {
		m.refreshChannels = false
		return m, tea.Batch(requestCmd(m.backend, "channels.list", nil), waitForProtocol(m.backend))
	}
	// A stored credential selects that provider's default model, so logging in
	// leaves the agent on something usable instead of the model it could not run.
	if m.pendingProvider != "" && m.pendingModel != "" && m.activeAgentID != "" {
		provider, model := m.pendingProvider, m.pendingModel
		setDefault := m.pendingModelDefault
		m.pendingProvider, m.pendingModel = "", ""
		m.pendingModelDefault = false
		return m, tea.Batch(
			m.modelSwitchCmd(provider, model, setDefault),
			requestCmd(m.backend, "models.list", nil),
			waitForProtocol(m.backend),
		)
	}
	// A run starting or an agent list arriving with a live agent both need
	// the ticker; startSpinner is idempotent, so ask on every envelope.
	spin := m.startSpinner()
	if agentID := m.markReadAgentID; agentID != "" {
		m.markReadAgentID = ""
		return m, tea.Batch(waitForProtocol(m.backend), spin, markReadCmd(m.backend, agentID), handoffCmd, restartAsyncCmd)
	}
	return m, tea.Batch(waitForProtocol(m.backend), spin, handoffCmd, restartAsyncCmd)
}

func reconnectBackoff(attempts int) time.Duration {
	if attempts <= 0 {
		return time.Second
	}
	shift := attempts
	if shift > 4 {
		shift = 4
	}
	d := time.Second << shift
	if d > 15*time.Second {
		return 15 * time.Second
	}
	return d
}

func (m *model) nextConnectionGen() int {
	m.connectionGen++
	return m.connectionGen
}

func (m model) handleDaemonLifecycle(msg daemonLifecycleMsg) (model, tea.Cmd) {
	if msg.generation != 0 && m.connectionGen != 0 && msg.generation != m.connectionGen {
		if msg.backend != nil && msg.backend != m.backend {
			msg.backend.Close()
		}
		return m, nil
	}
	// A delayed automatic attempt may complete after a manual restart already won.
	// Never replace the newer healthy connection with that stale result.
	if msg.action == "reconnect" && msg.automatic && !m.backendStopped {
		if msg.backend != nil {
			msg.backend.Close()
		}
		return m, nil
	}
	if msg.err != nil {
		m.loading = false
		m.retrieving = false
		if msg.action == "reconnect" && m.backendStopped {
			m.reconnectAttempts++
			delay := reconnectBackoff(m.reconnectAttempts)
			if m.updateRestarting {
				m.status = fmt.Sprintf("Daemon restarting for update… (attempt %d)", m.reconnectAttempts)
			} else {
				m.status = fmt.Sprintf("BEAM disconnected · reconnecting (attempt %d)…", m.reconnectAttempts)
			}
			return m, reconnectDaemonCmd(m.backend, delay, true, m.nextConnectionGen())
		}
		m.status = fmt.Sprintf("Daemon %s failed: %v", msg.action, msg.err)
		return m, nil
	}
	if msg.action == "stop" {
		m.backendStopped = true
		m.loading = false
		m.retrieving = false
		m.status = "Daemon stopped · use /daemon restart to reconnect"
		return m, nil
	}

	if m.backend != nil && m.backend != msg.backend {
		m.backend.Close()
	}
	m.backend = msg.backend
	m.backendStopped = false
	if msg.action == "reconnect" {
		m.reconnectAttempts++
	} else {
		m.reconnectAttempts = 0
	}
	m.updateRestarting = false
	// The daemon exits as part of installing an update, so a successful
	// reconnect is the moment to ask the fresh handshake what it installed
	// (falling back to update-pending.json) and surface the Ctrl+U notice.
	if m.backend != nil && m.backend.serverVersion != "" {
		m.serverVersion = m.backend.serverVersion
	}
	m.updateReady, m.updateRestartPath = m.backend.restartOffer()
	var restartErrStatus string
	var restartAsyncCmd tea.Cmd
	if m.updateReady && m.backend.shouldAutoRestartOnReconnect() {
		next, cmd := m.restartTerminal()
		if cmd != nil && hasTerminalRestartTarget() {
			return next, cmd
		}
		m = next
		if cmd != nil {
			restartAsyncCmd = cmd
		} else {
			restartErrStatus = m.status
		}
	}
	// Ready carries update_available; without this copy a reconnect drops the
	// footer notice even when the daemon already knows a newer release.
	if m.backend != nil && !m.backend.remote {
		m.updateAvailable = m.backend.updateAvailable
	} else {
		m.updateAvailable = ""
	}
	m.loading = true
	m.retrieving = m.activeAgentID != ""
	if restartErrStatus != "" {
		m.status = restartErrStatus
	} else {
		m.status = "Reconnecting…"
	}
	commands := []tea.Cmd{
		m.agentsListCmd(),
		requestCmd(m.backend, "models.list", nil),
		requestCmd(m.backend, "schedules.list", nil),
		requestCmd(m.backend, "processes.list", nil),
		waitForProtocol(m.backend),
	}
	if restartAsyncCmd != nil {
		commands = append(commands, restartAsyncCmd)
	}
	if m.activeAgentID != "" {
		commands = append(commands, requestCmd(m.backend, "conversation.get", conversationGetParams(m.activeAgentID, 0)))
	}
	return m, tea.Batch(commands...)
}

// handleKey routes a keypress; the bool reports whether the key was consumed,
// so unhandled keys fall through to the composer in Update.
func (m model) handleKey(msg tea.KeyMsg) (model, tea.Cmd, bool) {
	if msg.Type == tea.KeyRunes {
		if mouseMsgs, ok := parseSGRMouseFragments(string(msg.Runes)); ok {
			var cmds []tea.Cmd
			for _, mouseMsg := range mouseMsgs {
				if mouseMsg.Button == tea.MouseButtonWheelUp || mouseMsg.Button == tea.MouseButtonWheelDown {
					var cmd tea.Cmd
					m, cmd = m.handleMouse(mouseMsg)
					if cmd != nil {
						cmds = append(cmds, cmd)
					}
				}
			}
			return m, tea.Batch(cmds...), true
		}
	}
	if msg.String() == "ctrl+c" {
		// A draft (including an open slash menu) is cancelled in place.
		// Only an empty composer quits, so a single Ctrl+C never dumps
		// the terminal while the user is still typing.
		if m.composer.Value() != "" {
			m.clearComposerDraft()
			return m, textarea.Blink, true
		}
		return m, tea.Quit, true
	}
	if msg.String() == "esc" && m.handoffToken != "" {
		token := m.handoffToken
		m.clearHandoff("Handoff cancelled")
		return m, requestCmd(m.backend, "conversation.handoff.cancel", map[string]string{"agent_id": m.activeAgentID, "token": token}), true
	}
	if m.showWorktreeList {
		next, cmd := m.handleWorktreeKey(msg)
		return next, cmd, true
	}

	if m.showClaudeSessionChoice {
		next, cmd := m.handleClaudeSessionChoiceKey(msg)
		return next, cmd, true
	}
	if !m.showAgentList && m.manualPanelActive() {
		next, cmd := m.handleManualApprovalKey(msg)
		return next, cmd, true
	}
	if !m.showAgentList && m.questionPanelActive() {
		next, cmd := m.handleQuestionKey(msg)
		return next, cmd, true
	}
	if !m.showAgentList && m.secretPanelActive() {
		next, cmd := m.handleSecretKey(msg)
		return next, cmd, true
	}
	if m.showAgentSearch {
		if msg.String() == "ctrl+k" {
			return m.closeAgentSearch(), nil, true
		}
		next, cmd := m.handleAgentSearchKey(msg)
		return next, cmd, true
	}
	// Like slash commands, the shortcut is unavailable over another modal.
	if msg.String() == "ctrl+k" && (m.showLogin || m.showSettings || m.showHelp || m.showVersion || m.showModelList || m.showAgentList || m.showBoard || m.showWorktreeList) {
		return m, nil, true
	}
	if m.showLogin {
		next, cmd := m.handleLoginKey(msg)
		return next, cmd, true
	}
	if m.showSettings {
		next, cmd := m.handleSettingsKey(msg)
		return next, cmd, true
	}
	if m.showHelp {
		// Any key closes help; it is a reference card, not a mode.
		m.showHelp = false
		return m, nil, true
	}
	if m.showVersion {
		// The version card is a stable readout, dismissed like help.
		m.showVersion = false
		return m, nil, true
	}
	if m.showModelList {
		next, cmd := m.handleModelListKey(msg)
		return next, cmd, true
	}
	if m.showAgentList {
		if next, cmd, ok := m.handleAgentListKey(msg); ok {
			return next, cmd, true
		}
	}
	if m.showBoard {
		next, cmd := m.handleBoardKey(msg)
		return next, cmd, true
	}
	if m.dockMode == dockDrawerOpen {
		next, cmd := m.handleJobsKey(msg)
		return next, cmd, true
	}
	if m.dockMode == dockPillFocused {
		pills := m.dockPills()
		if len(pills) <= 1 {
			m.dockMode = dockClosed
			m.composer.Focus()
			return m, nil, false
		}
		m.dockPillIndex = clamp(m.dockPillIndex, 1, len(pills)-1)
		switch msg.String() {
		case "left", "h", "shift+tab":
			if m.dockPillIndex <= 1 {
				m.dockMode = dockClosed
				m.composer.Focus()
				m.showAgentList = true
				m.highlightOpenAgent()
				spin := m.startSpinner()
				return m, tea.Batch(m.agentsListCmd(), spin), true
			}
			m.dockPillIndex--
			return m, nil, true
		case "right", "l", "tab":
			if m.dockPillIndex < len(pills)-1 {
				m.dockPillIndex++
			}
			return m, nil, true
		case "enter", " ":
			switch pills[m.dockPillIndex].kind {
			case pillAgents, pillWorking:
				m.dockMode = dockClosed
				m.composer.Focus()
				m.showAgentList = true
				m.highlightOpenAgent()
				spin := m.startSpinner()
				return m, tea.Batch(m.agentsListCmd(), spin), true
			case pillJobs, pillWatches:
				next, cmd := m.openJobsOverlay()
				return next, cmd, true
			case pillUnread:
				m.dockMode = dockClosed
				m.composer.Focus()
				if !m.retrieving && !m.creatingAgent {
					if index, ok := m.nextUnreadAgent(); ok {
						next, cmd := m.openUnreadAgent(index)
						return next, cmd, true
					}
				}
				m.showAgentList = true
				m.highlightOpenAgent()
				spin := m.startSpinner()
				return m, tea.Batch(m.agentsListCmd(), spin), true
			}
			return m, nil, true
		case "down":
			return m, nil, true
		case "up", "esc":
			next, cmd := m.closeJobsDrawer()
			return next, cmd, true
		case "ctrl+b":
			next, cmd := m.openJobsOverlay()
			return next, cmd, true
		default:
			m.dockMode = dockClosed
			m.composer.Focus()
			return m, nil, false
		}
	}
	if msg.String() == "ctrl+b" && !m.showLogin && !m.showSettings && !m.showHelp && !m.showVersion && !m.showModelList && !m.showAgentList && !m.showWorktreeList && !m.showRewind {
		next, cmd := m.openJobsOverlay()
		return next, cmd, true
	}
	if msg.String() == "left" && !m.showAgentList && m.composerAtBeginning() {
		m.showAgentList = true
		m.highlightOpenAgent()
		spin := m.startSpinner()
		return m, tea.Batch(m.agentsListCmd(), spin), true
	}
	// Right-arrow is the fast path through replies waiting elsewhere. Keep it
	// at the composer's end so ordinary cursor movement still wins inside a draft.
	// Drafts are saved per agent; an in-flight switch must settle first.
	if msg.String() == "right" && !m.showAgentList && m.composerAtEnd() && !m.retrieving && !m.creatingAgent {
		if index, ok := m.nextUnreadAgent(); ok {
			next, cmd := m.openUnreadAgent(index)
			return next, cmd, true
		}
	}
	if m.showRewind {
		next, cmd := m.handleRewindKey(msg)
		return next, cmd, true
	}
	if msg.String() == "esc" && m.showingMentionMenu() {
		m.dismissMentionMenu()
		return m, textarea.Blink, true
	}
	if msg.String() == "esc" && m.showingCommandMenu() {
		// Closing the slash menu must not cancel a live run — Escape on
		// "/" is "never mind this command", not "stop the conversation".
		m.clearComposerDraft()
		return m, textarea.Blink, true
	}
	if msg.String() == "esc" && (m.isGenerating() || m.activeCompacting()) {
		m.status = "Stopping…"
		return m, requestCmd(m.backend, "conversation.cancel", map[string]string{"agent_id": m.activeAgentID}), true
	}
	if msg.String() == "esc" && !m.isGenerating() && !m.retrieving && !m.creatingAgent &&
		strings.TrimSpace(m.composer.Value()) == "" {
		if m.openRewindPicker() {
			return m, nil, true
		}
		return m, nil, true
	}
	if msg.String() == "ctrl+t" {
		m.todosCollapsed = !m.todosCollapsed
		m.layoutConversation()
		return m, nil, true
	}
	// Ctrl+P expands or collapses peer message envelopes. It replaces the old
	// click-to-expand: with mouse capture gone (native selection returned to
	// the terminal), a keyboard toggle is the one way to read peer bodies.
	if msg.String() == "ctrl+p" {
		m.togglePeerExpansion()
		return m, nil, true
	}
	// Ctrl+E expands or collapses the focused tool card (or the most recent
	// tool if nothing is focused). Tab cycles focus between cards when the
	// composer is empty so a single script can be inspected.
	if msg.String() == "ctrl+e" {
		m.toggleToolExpansion()
		return m, nil, true
	}
	if msg.String() == "tab" && m.composer.Value() == "" && !m.showingCommandMenu() {
		if m.focusNextTool(1) {
			return m, nil, true
		}
	}
	// Ctrl+Y copies the last assistant reply — the keyboard twin of /copy.
	if msg.String() == "ctrl+y" {
		cmd := m.copyLastAssistant()
		return m, cmd, true
	}
	// Ctrl+U applies a staged update. It dispatches the canonical
	// /restart-terminal command so shortcut and command stay identical, and
	// only intercepts while an update is pending so the composer keeps its
	// usual editing binding otherwise.
	if msg.String() == "ctrl+u" && m.updateReady {
		next, cmd, _ := m.runSlashCommand("/restart-terminal")
		return next, cmd, true
	}
	if msg.String() == "pgup" || msg.String() == "pgdown" {
		// Inline mode has no viewport to page: the emulator's own scrollback
		// owns history, and pgup/pgdn reach it directly.
		if m.inline {
			return m, nil, true
		}
		var cmd tea.Cmd
		m.conversation, cmd = m.conversation.Update(msg)
		m.noteUserScroll()
		return m, tea.Batch(cmd, m.maybeFetchOlderHistory()), true
	}
	// Arrows drive composer history navigation and queued-message recall, never
	// transcript scrolling — scroll with PgUp/PgDn (a wheel some emulators
	// translate to arrow keys in the alt screen steps history instead). While a
	// run is in flight the composer stays live: the server queues
	// mid-run messages until the run settles, unless the user steers them in
	// early with Enter. Only block input when we're loading without an active
	// generation (startup, switching agents).
	if m.loading && !m.isGenerating() {
		return m, nil, true
	}
	// A bracketed-paste batch that resolves entirely to existing image files
	// is a drag & drop of images: stage image chips instead of inserting raw
	// path text. Ordinary prose pastes or file path references fall through
	// to the composer untouched.
	if msg.Type == tea.KeyRunes && msg.Paste {
		if paths := parsePastedPaths(string(msg.Runes)); len(paths) > 0 {
			var cmds []tea.Cmd
			for _, path := range paths {
				if cmd := m.attachFile(path); cmd != nil {
					cmds = append(cmds, cmd)
				}
			}
			m.layoutConversation()
			return m, tea.Batch(cmds...), true
		}
		if m.stagePastedText(string(msg.Runes)) {
			return m, nil, true
		}
	}
	// Explicit Ctrl+V: probe the OS clipboard for image bytes before falling
	// back to text insertion (attachments.go).
	if msg.String() == "ctrl+v" {
		next, cmd := m.handleClipboardPaste()
		return next, cmd, true
	}
	// Backspace at the start of the draft removes the newest chip. An empty
	// composer is cursor 0; a non-empty draft must not be erased just to
	if m.attachmentError != "" && msg.Type == tea.KeyRunes {
		m.attachmentError = ""
		m.layoutConversation()
	}
	// dismiss an attachment or clear an attachment error.
	if msg.String() == "backspace" || msg.String() == "ctrl+h" {
		if m.deleteInlineTokenBeforeCursor() {
			return m, nil, true
		}
		if m.composerCursorIndex() == 0 {
			if m.attachmentError != "" {
				m.attachmentError = ""
				m.layoutConversation()
				return m, nil, true
			}
			if len(m.pendingAttachments) > 0 {
				m.removeNewestAttachment()
				return m, nil, true
			}
		}
	}
	// Dispatch through the canonical command implementation so clearing the
	// composer and opening/focusing the finder stay identical to /find.
	if msg.String() == "ctrl+k" {
		next, cmd, _ := m.runSlashCommand("/find")
		return next, cmd, true
	}
	// While the slash menu is open, ↑/↓ move its highlight; arrows reach
	// history/draft navigation only when there is no match list to walk.
	if key := msg.String(); (key == "up" || key == "down") && m.showingMentionMenu() {
		delta := 1
		if key == "up" {
			delta = -1
		}
		if m.moveMentionSelection(delta) {
			return m, nil, true
		}
	}
	if key := msg.String(); (key == "up" || key == "down") && m.showingCommandMenu() {
		delta := 1
		if key == "up" {
			delta = -1
		}
		if m.moveCommandSelection(delta) {
			return m, nil, true
		}
	}
	// With messages waiting in the queue or steer lane, ↑ on an empty composer
	// pulls the newest one back for editing instead of recalling sent history.
	if msg.String() == "up" && m.composer.Value() == "" {
		if m.queuedMessages > 0 || len(m.queuedInbox) > 0 {
			syncTick := m.startQueueSync()
			return m, tea.Batch(requestCmd(m.backend, "conversation.unqueue", map[string]string{"agent_id": m.activeAgentID}), syncTick), true
		}
		if userSteerCount(m.steerInbox) > 0 {
			syncTick := m.startQueueSync()
			return m, tea.Batch(requestCmd(m.backend, "conversation.unsteer", map[string]string{"agent_id": m.activeAgentID}), syncTick), true
		}
	}
	if (msg.String() == "shift+up" || msg.String() == "shift+alt+up") && m.composer.Value() == "" && userSteerCount(m.steerInbox) > 0 {
		syncTick := m.startQueueSync()
		return m, tea.Batch(requestCmd(m.backend, "conversation.unsteer", map[string]string{"agent_id": m.activeAgentID}), syncTick), true
	}
	if msg.String() == "down" && m.dockMode == dockClosed && m.historyPosition < 0 && !m.showingMentionMenu() && !m.showingCommandMenu() && !m.composerMoves(msg) && m.hasDockActivity() {
		m.dockMode = dockPillFocused
		if pills := m.dockPills(); len(pills) > 1 {
			m.dockPillIndex = 1
		} else {
			m.dockPillIndex = 0
		}
		m.composer.Blur()
		return m, nil, true
	}
	if m.navigateMessageHistory(msg) {
		return m, textarea.Blink, true
	}
	// Tab completes the top command-menu suggestion into the composer.
	if msg.String() == "tab" && m.showingMentionMenu() {
		if next, ok := m.completeMention(); ok {
			return next, textarea.Blink, true
		}
		return m, nil, true
	}
	if msg.String() == "tab" && m.showingCommandMenu() {
		if next, ok := m.completeCommand(); ok {
			return next, textarea.Blink, true
		}
		return m, nil, true
	}
	if isComposerNewlineKey(msg.String()) {
		m.composer.InsertString("\n")
		m.syncComposerHeight()
		m.layoutConversation()
		return m, textarea.Blink, true
	}
	if msg.String() == "enter" {
		if next, cmd, ok := m.acceptMentionMenu(); ok {
			return next, cmd, true
		}
		// The slash menu owns Enter while it is open: it accepts the
		// highlighted row, completes unambiguous prefixes, and refuses
		// unknown commands instead of chatting them to the agent.
		if next, cmd, ok := m.acceptCommandMenu(); ok {
			return next, cmd, true
		}
		text := strings.TrimSpace(m.composer.Value())
		// Steering is an explicit empty-composer action. If a draft is visible,
		// Enter submits that draft normally and never promotes queued work.
		if (m.queuedMessages > 0 || len(m.queuedInbox) > 0) && text == "" {
			// Optimistically promote the FIFO head into steerInbox so the dock
			// flips immediately; inbox.steering reconciles without duplicating.
			m.promoteQueuedHeadOptimistically()
			syncTick := m.startQueueSync()
			return m, tea.Batch(requestCmd(m.backend, "conversation.steer", map[string]string{"agent_id": m.activeAgentID}), syncTick), true
		}
		if text == "" {
			return m, nil, true
		}
		next, cmd := m.handleSubmit(text)
		return next, cmd, true
	}
	return m, nil, false
}

// markReadCmd moves an agent's durable read marker to its latest reply. It is
// fire-and-forget: the response carries no summary so it cannot disturb an
// agent list the user may have opened in the meantime.
func markReadCmd(backend *backend, agentID string) tea.Cmd {
	return requestCmd(backend, "conversation.read", map[string]string{"agent_id": agentID})
}

const queueSyncDelay = 200 * time.Millisecond

type queueSyncTickMsg struct {
	seq int
}

func (m *model) startQueueSync() tea.Cmd {
	m.queueSyncSeq++
	m.queueSyncPending = true
	m.queueSyncVisible = false
	seq := m.queueSyncSeq
	return tea.Tick(queueSyncDelay, func(time.Time) tea.Msg {
		return queueSyncTickMsg{seq: seq}
	})
}

func (m *model) clearQueueSync() {
	m.queueSyncSeq++
	m.queueSyncPending = false
	m.queueSyncVisible = false
}

func (m *model) promoteQueuedHeadOptimistically() {
	if len(m.queuedInbox) == 0 {
		return
	}
	head := m.queuedInbox[0]
	if head.role == "Peer" || head.role == "PeerQueued" {
		head.role = "PeerSteering"
	} else {
		head.role = "Steering"
	}
	m.steerInbox = append(m.steerInbox, head)
	m.queuedInbox = m.queuedInbox[1:]
	m.queuedMessages = len(m.queuedInbox)
	m.steerCount = userSteerCount(m.steerInbox)
	m.optimisticSteers++
	m.refreshFollowingBottom()
}

func (m *model) rollbackOptimisticSteer() {
	if m.optimisticSteers <= 0 {
		return
	}
	m.optimisticSteers--
	if len(m.steerInbox) == 0 {
		return
	}
	last := m.steerInbox[len(m.steerInbox)-1]
	m.steerInbox = m.steerInbox[:len(m.steerInbox)-1]
	last.role = queuedRole(last.role)
	m.queuedInbox = append([]message{last}, m.queuedInbox...)
	m.queuedMessages = len(m.queuedInbox)
	m.steerCount = userSteerCount(m.steerInbox)
	m.refreshFollowingBottom()
}

func requestCmd(backend *backend, method string, params any) tea.Cmd {
	return requestWithIDCmd(backend, "", method, params)
}

func requestWithIDCmd(backend *backend, id, method string, params any) tea.Cmd {
	return func() tea.Msg {
		if err := backend.requestWithID(id, method, params); err != nil {
			return protocolEnvelopeMsg{protocolMessage{sourceID: backend.connectionID, Type: "error", ID: id, Error: err.Error()}}
		}
		return nil
	}
}

func waitForProtocol(backend *backend) tea.Cmd {
	return func() tea.Msg {
		message, ok := backend.popRequeued()
		if !ok {
			message, ok = <-backend.messages
		}
		if !ok {
			return protocolEnvelopeMsg{protocolMessage{sourceID: backend.connectionID, Type: "error", Error: "Elixir backend stopped"}}
		}
		return protocolEnvelopeMsg{message}
	}
}
