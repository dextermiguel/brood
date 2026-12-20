package main

import (
	"io"
	"strings"
	"time"

	glamour "charm.land/glamour/v2"
	"github.com/charmbracelet/bubbles/textarea"
	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/bubbles/viewport"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
)

type message struct {
	role, body string
	// responseStats is transient live feedback beneath the latest settled
	// assistant response. A new run clears it; snapshots never restore it.
	responseStats string
	// kind carries the server's structural tag for rows whose provider role
	// hides their origin.
	kind                   string
	toolID, toolName, code string
	toolDescription        string
	startedAt              time.Time
	duration               time.Duration
	filesChanged           int
	linesChanged           int
	// diff and attachments are canonical JSON encodings so message stays
	// comparable with == for the render memo.
	diff        string
	attachments string
	safetyState string
	// live marks a row that belongs to the turn currently running: the
	// streaming assistant draft, the open reasoning buffer, or a tool call
	// that has not completed. Streaming updates target the tagged row rather
	// than assuming it is the last one, which stops being true as soon as a
	// reattached turn is rendered in its true arrival order. Empty for
	// settled transcript rows.
	live string
}

const (
	liveDraft     = "draft"
	liveReasoning = "reasoning"
	liveTool      = "tool"
)

// renderedMessage caches the expensive markdown/tool rendering for immutable
// transcript entries. Streaming updates only invalidate the active tail.
type renderedMessage struct {
	message  message
	paired   string
	peerKey  string
	rendered string
}

type dockMode int

const (
	dockClosed dockMode = iota
	dockPillFocused
	dockDrawerOpen
)

type pendingPersistentUpdate struct {
	requestID      string
	agentID        string
	provider       string
	model          string
	targetEffort   string
	previousEffort string
	restoreKey     string
	enable         bool
}

type model struct {
	conversation    viewport.Model
	composer        textarea.Model
	agentSearch     textinput.Model
	historyEntries  []string
	historyPosition int
	historyDraft    string
	// userHistory is the composer's dedicated store of messages the user
	// actually typed and sent, oldest first. Agent replies and peer injections
	// are transcript rows, not drafts to recall. syncUserHistory rebuilds it from the transcript so
	// recall survives restarts and agent switches; localUserSends holds this
	// session's submissions so a rebuild that races the server's durable event
	// cannot drop what the user just sent.
	userHistory        []string
	localUserSends     []string
	markdownRenderer   *glamour.TermRenderer
	liveMarkdown       markdownCheckpoint
	messages           []message
	renderedMessages   []renderedMessage
	conversationCache  map[string]conversationPayload
	conversationViews  map[string]conversationView
	conversationDrafts map[string]string
	// historyOmitted is how many durable messages exist before messages[0].
	// historyLoading is true while an older page is in flight, so scroll-to-
	// top cannot stack duplicate conversation.get requests.
	historyOmitted int
	historyLoading bool
	// Pause automatic refill until a page makes progress or a fresh snapshot arrives.
	historyFillBlocked          bool
	pendingDraftAgentID         string
	agents                      []agentSummary
	agentNames                  map[string]string
	activeAgentID               string
	requestedAgentID            string
	requestedAgentCheckedAll    bool
	requestedAgentLookupPending bool
	refreshAgentsForRequested   bool
	displayedAgentID            string
	lastAgentFile               string
	showThinking                bool
	loadAfterAgentList          bool
	// legacyAgentID is the pre-scoping last-agent id offered to a project with
	// no record of its own; it is only opened if the roster proves it belongs
	// here (agents.go adoptLegacyLastAgent).
	legacyAgentID string
	// pendingSendText is the first message typed into a blank terminal: the
	// agent is created lazily and the text is sent as soon as it has an ID.
	pendingSendText      string
	createAfterAgentList bool

	selectedAgent           int
	markReadAgentID         string
	acknowledgedReadAgentID string
	agentRevision           int
	agentLimit              int
	liveAgentCount          int
	showAgentList           bool
	showBoard               bool
	board                   boardSnapshot
	boardColumn             int
	boardSelected           int
	boardLoading            bool
	// mesh is the last mesh.status snapshot, refreshed by mesh.changed.
	mesh               meshStatus
	showAgentSearch    bool
	showArchivedAgents bool
	showSubagents      bool
	// projectRoot is this connection's scope, echoed back by the daemon.
	// workingDir is the launch directory (BROOD_CWD or the process cwd);
	// gitBranch is the last detected branch for gitBranchDir (work_root when
	// the active agent is attached, otherwise workingDir).
	// showAllAgents is the roster's temporary reveal of every project.
	projectRoot              string
	workingDir               string
	gitBranch                string
	gitBranchDir             string
	showAllAgents            bool
	deleteAgentID            string
	refreshAgentsAfterDelete bool
	deleteFallbackAgentID    string
	deleteFallbackPending    bool
	deleteRefreshRequested   bool
	deletedActiveAgent       bool
	selectedModel            int
	// commandSelected is the highlighted row in the slash-command menu.
	// Typing reshapes the match list and resets it to 0; ↑/↓ move it.
	commandSelected int
	// projectFiles is the daemon-sourced @-mention index. mentionSelected is
	// the highlighted row; mentionDismissed hides the menu for the current
	// token after Escape without clearing the draft.
	projectFiles        []projectFile
	mentionSelected     int
	mentionDismissed    string
	projectFilesLoading bool

	showModelList    bool
	showWorktreeList bool
	dockMode         dockMode
	dockPillIndex    int
	jobsList         []backgroundJobItem
	schedules        []scheduleItem
	jobsSelected     int
	jobsLoading      bool
	worktrees        []worktreeInfo
	worktreeSelected int
	worktreeConfirm  *worktreeConfirm
	worktreeLoading  bool

	// showAllModels reveals the full provider catalogs; the default picker
	// view lists only the curated (pinned) set.
	showAllModels           bool
	modelPickerFromSettings bool
	showSettings            bool
	settingsSelected        int
	curatorPanel            curatorPanel
	channels                []channelSummary
	channelEditing          bool
	channelName             string
	channelEditSelected     int
	channelAllowedUserIDs   string
	channelTokenFile        string
	channelError            string
	channelSaving           bool
	refreshChannels         bool
	gatewayEditing          bool
	gatewayEditSelected     int
	gatewayAddress          string
	gatewayTokenFile        string
	gatewayError            string
	gatewaySaving           bool
	modelFilter             string
	backend                 *backend
	terminalOutput          io.Writer
	connectionGen           int
	clipboardGen            int
	provider                string
	model                   string
	contextLimit            int
	inputTokens             int
	// Resolved from the server's context accounting (Brood.context/0),
	// forwarded on the snapshot and metadata/assistant events. These, not a
	// client recompute of inputTokens/contextLimit, drive the context bar so
	// TUI, web, and Telegram render the identical numbers. The *Known flags
	// keep an absent figure rendering as unknown rather than zero, and fall
	// back to the legacy fields for a payload that predates the accounting.
	contextUsed                int
	contextUsedKnown           bool
	contextUsedPct             float64
	contextUsedPctKnown        bool
	contextCompactsAt          int
	contextCompactImminent     bool
	contextSource              string
	effort                     string
	serviceTier                string
	fastMode                   bool
	orchestrator               bool
	pendingOrchestrator        *bool
	orchestratorUpdateInFlight bool
	savedOrdinaryEffort        map[string]string
	pendingPersistent          *pendingPersistentUpdate
	permissionMode             string
	allowOutsideWorkdir        bool
	runMode                    string
	// Install-wide defaults shown by the settings page and used to seed new
	// conversations. They remain separate from active-chat state even though
	// /model deliberately updates both model selections together.
	defaultsLoaded        bool
	defaultProvider       string
	defaultModel          string
	defaultEffort         string
	defaultPermissionMode string
	defaultContextLimit   int
	catalogContextLimit   int
	defaultCompactRatio   float64
	goal                  string
	goalStatus            string
	goalTurns             int
	status                string
	// statusSeen/statusChangedAt let the footer's system slot treat m.status
	// as transient feedback: trackStatus stamps each change at the Update
	// boundary, and the slot only shows a status younger than statusNoticeTTL.
	statusSeen      string
	statusChangedAt time.Time

	width, height  int
	ready, loading bool
	// turnCancelled stays set from Escape until the next run.started so late
	// events from the killed process cannot clone the last assistant row or
	// reopen a tool card. It is not the same as loading: tests and reconnect
	// apply stream events on an idle model, and those must still land.
	turnCancelled        bool
	retrieving           bool // an authoritative conversation snapshot is in flight
	creatingAgent        bool
	redirectAgentID      string
	compacting           bool
	compactingAgentID    string
	compactingStarted    time.Time
	compactBeforeTokens  int
	handoffToken         string
	handoffTargetAgentID string
	handoffDeadline      time.Time
	handoffCommitSent    bool
	generationStarted    time.Time
	incomingChars        int
	spinnerFrame         int
	spinnerTicking       bool
	receiving            bool
	reasoning            bool
	currentThought       string
	toolActivity         string
	permissionActivity   string
	queuedMessages       int
	queuedInbox          []message
	// pendingAttachments are inline [Image #N] tokens staged in the composer;
	// pastedBlocks maps [Pasted text #N ...] tokens back to their full text.
	pendingAttachments []pendingAttachment
	nextImageToken     int
	pastedBlocks       map[string]string
	nextPasteToken     int
	// attachmentError surfaces validation or upload failures directly above the composer
	// instead of routing them to the floating toast overlay.
	attachmentError string
	// steerCount/steerInbox mirror the server's steer queue: messages promoted
	// by Enter on an empty composer to inject at the next settled tool call.
	// Messages queued afterwards stay in queuedInbox until the run ends or the
	// user steers again.
	steerCount int
	steerInbox []message
	// optimisticSteers counts Enter-initiated local promotions from queuedInbox
	// to steerInbox still awaiting server confirmation via inbox.steering.
	optimisticSteers int
	// queueSyncSeq / queueSyncPending / queueSyncVisible drive the subtle
	// "syncing…" indicator when steer/unqueue/unsteer takes longer than 200ms.
	queueSyncSeq     int
	queueSyncPending bool
	queueSyncVisible bool
	todos            []todoItem
	// Credential state for /login, /help, and the settings overlay. auth mirrors
	// the server's report: it is seeded from the ready handshake (the same truth
	// onboarding gated on, so a first-run settings page cannot contradict the
	// welcome) and refreshed on every auth.* response so the overlay never shows
	// a provider as unconfigured after the key that fixed it was stored.
	auth                    *authReport
	showLogin               bool
	showHelp                bool
	showVersion             bool
	showRewind              bool
	rewindChoices           []rewindChoice
	rewindSelected          int
	versionRefreshing       bool
	versionError            string
	serverVersion           string
	loginSelected           int
	loginFromSettings       bool
	loginEntering           bool
	loginProvider           string
	loginTarget             string
	loginKey                string
	loginError              string
	loginSaving             bool
	pendingProvider         string
	pendingModel            string
	pendingModelDefault     bool
	showClaudeSessionChoice bool
	claudeChoiceSelected    int
	claudeChoiceProvider    string
	claudeChoiceModel       string
	claudeSessionCompatible bool
	claudeSessionModel      string

	// pendingQuestion mirrors the server's Brood.ask state for the active
	// conversation; the overlay walks its questions one at a time.
	pendingQuestion   *questionPayload
	questionPanelOpen bool
	questionIndex     int
	questionCursor    int
	questionChecked   map[int]bool

	// pendingSecret is Brood.ask_secret for the active conversation. The
	// typed value lives only in secretValue and is never rendered unmasked
	// or written into the transcript.
	pendingSecret   *secretPayload
	secretPanelOpen bool
	secretValue     string
	secretSaving    bool

	// pendingManualApprovals holds manual-mode and one-evaluation scope approvals.
	// The overlay walks it oldest-first and shows the source that would run.
	pendingManualApprovals []manualApprovalPayload
	manualPanelOpen        bool
	manualSourceOffset     int
	questionAnswers        []string
	modelAvailability      map[string]modelStatus
	modelCatalog           []modelChoice
	modelsLoaded           bool

	// backendStopped latches once the stdio reader records BEAM's exit so
	// nothing keeps spinning against a closed pipe.
	backendStopped    bool
	reconnectAttempts int

	// updating is true while an /update run is in flight on the server.
	// updateRestarting latches after update_staged so the daemon's exit-75
	// restart renders as expected progress instead of a hard error.
	// updateReady means a staged terminal binary on disk is a *different*
	// version than this running process, so Ctrl+U re-execing it actually
	// changes something (see updatePendingReadyFor).
	updating         bool
	updateRestarting bool
	updateReady      bool
	// updateRestartPath is the on-disk binary the daemon reported replacing,
	// once it has been confirmed to be this process's own executable; "" when
	// the offer came from the update-pending marker instead.
	updateRestartPath string
	// autoRestartTerminal triggers an immediate re-exec after a dev
	// terminal_restart event.
	autoRestartTerminal bool
	autoRestartTarget   string
	// devUpdating tracks the multi-step source-build /update flow:
	// rebuild binary -> broadcast terminal_restart -> restart daemon -> re-exec.
	devUpdating                 bool
	devUpdateTarget             string
	devUpdateWarning            string
	devUpdateBroadcastSeq       int
	devUpdateBroadcastID        int
	devUpdateNeedsDaemonRestart bool
	devUpdateDaemonRestarting   bool
	// updateAvailable holds a newer published version advertised by the
	// server's periodic channel check; "" means none known.
	updateAvailable string

	// Inline rendering mode (inline.go): finalized entries are printed into
	// the emulator's own scrollback and only the tail is repainted. inline is
	// fixed at startup; committedThrough is the print-once frontier over conv.
	inline                 bool
	committedThrough       int
	inlineBannerPrinted    bool
	inlinePendingSeparator bool
	// conv is the last derived conversation (entries, roles, sources). The
	// renderer and the inline frontier read the same derivation so they can
	// never disagree about which rows exist.
	conv conversationData

	pinnedToBottom          bool
	todosCollapsed          bool   // ctrl+t hides the plan; the activity bar keeps the tally
	transcript              string // rendered conversation before bottom-anchor padding
	transcriptGen           int    // bumped whenever transcript is rebuilt
	appliedTranscriptGen    int    // last generation pushed into the viewport
	appliedPaddingHeight    int    // viewport height at that push
	appliedPaddingValid     bool
	expandedPeers           map[string]bool // ctrl+p toggles peer envelope bodies
	expandedTools           map[string]bool // per-card script expand
	foldScrollY             map[string]int  // YOffset saved when a card was expanded
	focusedTool             string          // tool key focused for ctrl+e / tab
	transcriptPadding       int
	summaryJumpActive       bool // ctrl+p scrolled to reveal an expanded summary
	summaryJumpReturnPinned bool
	summaryJumpReturnY      int
	summaryJumpTargetY      int

	// Copy-flash state: which surface renders reverse-video right now, and a
	// generation so a stale expiry tick never clears a newer flash (copy.go).
	copyFlashSurface string
	copyFlashGen     int

	// sel is the in-app text selection (selection.go). Alt-screen mouse
	// capture takes click-drag away from the emulator, so the terminal owns
	// selection, highlighting and copy itself.
	sel selectionState
	// selFlashGen guards a released selection's flash expiry against a newer
	// gesture; it survives clearSelection so stale ticks can never match.
	selFlashGen int
	herdr       *herdrReporter
}

func newModel(backend *backend) model {
	composer := textarea.New()
	focused, blurred := textarea.DefaultStyles()
	// The default cursor-line band paints a solid strip behind the draft.
	// Clear it so the composer sits on the terminal background.
	focused.CursorLine = lipgloss.NewStyle()
	blurred.CursorLine = lipgloss.NewStyle()
	composer.FocusedStyle = focused
	composer.BlurredStyle = blurred
	composer.Placeholder = "Message Brood Agent…"
	composer.Prompt = ""
	composer.SetPromptFunc(2, func(lineIdx int) string {
		if lineIdx == 0 {
			return "❯ "
		}
		return "  "
	})
	composer.ShowLineNumbers = false
	composer.MaxHeight = 0
	composer.SetHeight(1)
	composer.Focus()
	agentSearch := textinput.New()
	agentSearch.Prompt = "❯ "
	agentSearch.Placeholder = "Search agents by name or description…"
	scope := workspaceScope{}
	if backend != nil {
		scope = backend.scope
	}
	lastAgentFile := lastAgentPathFor(scope.Root)
	workingDir := scope.Cwd
	if workingDir == "" {
		workingDir = scope.Root
	}
	branchDir := workingDir
	if branchDir == "" {
		branchDir = scope.Root
	}
	updateReady, updateRestartPath := backend.restartOffer()
	updateAvailable := backend.updateAvailable
	if backend.remote {
		updateAvailable = ""
	}
	return model{conversation: viewport.New(0, 0), composer: composer, agentSearch: agentSearch, historyPosition: -1, backend: backend, activeAgentID: loadLastAgentForRoot(scope.Root), legacyAgentID: legacyLastAgentCandidate(scope.Root), lastAgentFile: lastAgentFile, projectRoot: scope.Root, workingDir: workingDir, gitBranch: detectGitBranch(branchDir), gitBranchDir: branchDir, showThinking: loadShowThinking(showThinkingPath()), showSubagents: true, conversationCache: make(map[string]conversationPayload), conversationViews: make(map[string]conversationView), conversationDrafts: make(map[string]string), auth: backend.auth, showSettings: backend.firstRun, status: "Connecting…", loading: true, pinnedToBottom: true, updateReady: updateReady, updateRestartPath: updateRestartPath, updateAvailable: updateAvailable, serverVersion: backend.serverVersion}
}

func (m model) Init() tea.Cmd {
	// Fetch the inventory first so a fresh client never needs a magic default ID.
	startup := tea.Batch(textarea.Blink, m.agentsListCmd(), requestCmd(m.backend, "models.list", nil), requestCmd(m.backend, "channels.list", nil), requestCmd(m.backend, "defaults.get", nil), requestCmd(m.backend, "project.files", nil), requestCmd(m.backend, "schedules.list", nil), requestCmd(m.backend, "processes.list", nil), requestCmd(m.backend, "mesh.status", nil), waitForProtocol(m.backend), pollGitBranch(m.gitBranchSourceDir()))
	if m.terminalOutput == nil {
		return startup
	}
	// Bubble Tea has entered its screen before Init runs. Enable modifyOtherKeys
	// level 1 so Shift+Enter is distinguishable from plain Enter.
	return tea.Sequence(enableModifiedKeyboardCmd(m.terminalOutput), startup)
}

// applyDefaults folds install-wide defaults from defaults.get / defaults.update
// into the settings page fields. The open conversation's provider/model
// stay on their own fields and are not overwritten here.
func (m *model) applyDefaults(defaults defaultsPayload) {
	m.defaultsLoaded = true
	m.defaultProvider = defaults.Provider
	m.defaultModel = defaults.Model
	m.defaultEffort = defaults.Effort
	m.defaultPermissionMode = defaults.PermissionMode
	// With no open conversation, /fast edits the future conversation seed. Fold
	// that authoritative default into the visible toggle; an open conversation
	// keeps its own per-agent value until its own metadata says otherwise.
	if m.activeAgentID == "" {
		m.fastMode = defaults.FastMode
	}
	m.defaultContextLimit = defaults.ContextLimit
	m.catalogContextLimit = defaults.CatalogContextLimit
	if defaults.CompactRatio > 0 {
		m.defaultCompactRatio = defaults.CompactRatio
	} else {
		m.defaultCompactRatio = 0.9
	}
}

func clamp(value, low, high int) int {
	return max(low, min(value, high))
}

// lastAssistantBody returns the most recent assistant message text, or "".
// Live transcripts carry assistant rows as "Brood" (fromAPI and the streaming
// path); "assistant" is kept for raw payloads that were never normalized.
func (m model) lastAssistantBody() string {
	entry, ok := m.lastAssistantMessage()
	if !ok {
		return ""
	}
	return entry.body
}

// lastAssistantMessage returns the newest non-empty assistant row, so copy
// registers and the copy flash agree about which element they act on.
func (m model) lastAssistantMessage() (message, bool) {
	for index := len(m.messages) - 1; index >= 0; index-- {
		entry := m.messages[index]
		if (entry.role == "Brood" || entry.role == "assistant") && strings.TrimSpace(entry.body) != "" {
			return entry, true
		}
	}
	return message{}, false
}
