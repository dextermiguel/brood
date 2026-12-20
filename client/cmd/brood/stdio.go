package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

type defaultsPayload struct {
	Provider            string  `json:"provider"`
	Model               string  `json:"model"`
	Effort              string  `json:"effort"`
	FastMode            bool    `json:"fast_mode"`
	PermissionMode      string  `json:"permission_mode"`
	ContextLimit        int     `json:"context_limit"`
	CatalogContextLimit int     `json:"catalog_context_limit"`
	CompactRatio        float64 `json:"compact_ratio"`
}

type agentSummary struct {
	Provider                string `json:"provider"`
	Model                   string `json:"model"`
	Effort                  string `json:"effort"`
	ID                      string `json:"id"`
	Name                    string `json:"name"`
	Description             string `json:"description"`
	Template                string `json:"template"`
	DescriptionFromTemplate bool   `json:"description_from_template"`
	PID                     string `json:"pid"`
	Status                  string `json:"status"`
	MessageCount            int    `json:"message_count"`
	QueueCount              int    `json:"queue_count"`
	BackgroundJobCount      int    `json:"background_job_count"`
	Unread                  int    `json:"unread"`
	ChannelOwner            string `json:"channel_owner"`

	Preview             string `json:"preview"`
	Pinned              bool   `json:"pinned"`
	Archived            bool   `json:"archived"`
	LastActiveAt        string `json:"last_active_at"`
	FastMode            bool   `json:"fast_mode"`
	Orchestrator        bool   `json:"orchestrator"`
	ContextLimit        int    `json:"context_limit"`
	AllowOutsideWorkdir bool   `json:"allow_outside_workdir"`
	PermissionMode      string `json:"permission_mode"`
	Goal                string `json:"goal"`
	GoalStatus          string `json:"goal_status"`
	GoalTurns           int    `json:"goal_turns"`
	Subagent            bool   `json:"subagent"`
	ParentID            string `json:"parent_id"`
	// ProjectRoot is the directory this agent belongs to; "" means unscoped
	// (legacy or channel-owned) and therefore visible from every project.
	ProjectRoot string `json:"project_root"`
	// WorkRoot is a linked git worktree this agent is working in. Empty means
	// the agent is on ProjectRoot (or the daemon default). GitBranch is the
	// current branch of WorkRoot when attached, or of the checkout when not.
	WorkRoot  string `json:"work_root"`
	GitBranch string `json:"git_branch"`
}

// contextAccountingPayload is Brood.context/0's own accounting, forwarded
// verbatim by the server: the used/limit figures, the handoff threshold,
// and whether the figure is provider-measured or transcript-estimated. It
// rides the conversation snapshot as conversation.context and rides
// metadata.updated / assistant.completed events as a sibling of metadata.
// Pointer fields distinguish "unknown" (absent) from a real zero, matching
// the web client's null semantics so the TUI renders the identical numbers
// web and Telegram show — never a second client-side recompute.
type contextAccountingPayload struct {
	Used              *int     `json:"used"`
	Limit             *int     `json:"limit"`
	Headroom          *int     `json:"headroom"`
	UsedPct           *float64 `json:"used_pct"`
	CompactsAt        *int     `json:"compacts_at"`
	CompactRatio      *float64 `json:"compact_ratio"`
	HeadroomToCompact *int     `json:"headroom_to_compact"`
	CompactImminent   bool     `json:"compact_imminent"`
	Source            string   `json:"source"`
}

type conversationPayload struct {
	Provider        string       `json:"provider"`
	AgentID         string       `json:"agent_id"`
	Model           string       `json:"model"`
	Messages        []apiMessage `json:"messages"`
	QueuedMessages  []apiMessage `json:"queued_messages"`
	SteerCount      int          `json:"steer_count"`
	SteeredMessages []apiMessage `json:"steered_messages"`
	Status          string       `json:"status"`
	RunMode         string       `json:"run_mode"`
	RunStartedAt    string       `json:"run_started_at"`
	ContextLimit    int          `json:"context_limit"`
	InputTokens     int          `json:"input_tokens"`
	// Context is the server's pre-baked accounting (Brood.context/0). When
	// present it, not context_limit/input_tokens, drives the context bar so
	// the TUI shows the same used%/threshold the server used to decide
	// handoff — identical to web and Telegram.
	Context           *contextAccountingPayload `json:"context"`
	CachedInputTokens int                       `json:"cached_input_tokens"`
	OutputTokens      int                       `json:"output_tokens"`
	UsageInputTokens  int                       `json:"usage_input_tokens"`
	UsageCacheTokens  int                       `json:"usage_cache_tokens"`
	UsageOutputTokens int                       `json:"usage_output_tokens"`
	// TTFTMs/DurationMs measure the last provider wire round in ms. Pointers
	// so an older server (or a round without timing) stays absent rather than
	// claiming a zero.
	TTFTMs                  *int64                  `json:"ttft_ms"`
	DurationMs              *int64                  `json:"duration_ms"`
	UsageTurns              int                     `json:"usage_turns"`
	Effort                  string                  `json:"effort"`
	ServiceTier             string                  `json:"service_tier"`
	FastMode                bool                    `json:"fast_mode"`
	Orchestrator            *bool                   `json:"orchestrator"`
	AllowOutsideWorkdir     *bool                   `json:"allow_outside_workdir"`
	PermissionMode          string                  `json:"permission_mode"`
	ClaudeSessionCompatible bool                    `json:"claude_session_compatible"`
	ClaudeSessionModel      string                  `json:"claude_session_model"`
	Goal                    string                  `json:"goal"`
	GoalStatus              string                  `json:"goal_status"`
	GoalTurns               int                     `json:"goal_turns"`
	Todos                   []todoItem              `json:"todos"`
	PendingQuestion         *questionPayload        `json:"pending_question"`
	PendingSecret           *secretPayload          `json:"pending_secret"`
	PendingManualApprovals  []manualApprovalPayload `json:"pending_manual_approvals"`

	// Draft, Reasoning and LiveTools carry the unsettled turn: assistant text
	// streamed so far, reasoning buffered since the last part boundary, and
	// tool calls that started but have not completed. They let a terminal that
	// re-enters a running conversation render it mid-flight instead of showing
	// a dead-looking transcript. The server clears them when the run settles.
	Draft     string            `json:"draft"`
	Reasoning string            `json:"reasoning"`
	LiveTools []liveToolPayload `json:"live_tools"`
	// Where the draft and reasoning buffers sit among the live tool calls,
	// on the same counter as liveToolPayload.Seq. The unsettled turn is
	// rendered in this order, so prose the model streamed before a call stays
	// above that call's card on reattach.
	DraftSeq     int `json:"draft_seq"`
	ReasoningSeq int `json:"reasoning_seq"`
	// HistoryTotal / HistoryOmitted / HasMore describe a newest-N window.
	// A zero omitted count means this payload is the full transcript (or
	// the oldest page). Older daemons omit the keys; the zero value is
	// "treat this as complete".
	HistoryTotal   int  `json:"history_total"`
	HistoryOmitted int  `json:"history_omitted"`
	HasMore        bool `json:"has_more"`
}

// liveToolPayload is one in-flight tool call from a conversation snapshot.
// Status is "pending" while its code is still streaming and "running" once the
// call is executing. Completed calls never appear here: they are ordinary
// "tool" role messages in the snapshot's transcript.
type liveToolPayload struct {
	CallID      string `json:"call_id"`
	Tool        string `json:"tool"`
	Description string `json:"description"`
	Code        string `json:"code"`
	Output      string `json:"output"`
	Status      string `json:"status"`
	Seq         int    `json:"seq"`
}

type todoItem struct {
	Task     string `json:"task"`
	Done     bool   `json:"done"`
	Priority string `json:"priority"`
	Depth    int    `json:"depth,omitempty"`
}

type responseMetricsPayload struct {
	TTFTMs       *int64 `json:"ttft_ms"`
	DurationMs   *int64 `json:"duration_ms"`
	OutputTokens int    `json:"output_tokens"`
}

type apiAttachment struct {
	Path      string `json:"path"`
	MediaType string `json:"media_type"`
	Sha256    string `json:"sha256"`
	Filename  string `json:"filename,omitempty"`
	Name      string `json:"name,omitempty"`
	Bytes     int    `json:"bytes,omitempty"`
}

type apiMessage struct {
	Role            string                  `json:"role"`
	Text            string                  `json:"text"`
	Kind            string                  `json:"kind"`
	Tool            string                  `json:"tool"`
	CallID          string                  `json:"call_id"`
	Code            string                  `json:"code"`
	Description     string                  `json:"description"`
	Status          string                  `json:"status"`
	Output          string                  `json:"output"`
	FilesChanged    int                     `json:"files_changed"`
	LinesChanged    int                     `json:"lines_changed"`
	Diff            []diffFileEntry         `json:"diff"`
	Attachments     []apiAttachment         `json:"attachments,omitempty"`
	ResponseMetrics *responseMetricsPayload `json:"response_metrics"`
}

type protocolEnvelopeMsg struct{ message protocolMessage }

type protocolMessage struct {
	sourceID       uint64
	Type           string            `json:"type"`
	ID             string            `json:"id"`
	Event          string            `json:"event"`
	AgentID        string            `json:"agent_id"`
	Result         json.RawMessage   `json:"result"`
	Message        *apiMessage       `json:"message"`
	Agent          *agentSummary     `json:"agent"`
	Agents         []agentSummary    `json:"agents"`
	AgentNames     map[string]string `json:"agent_names"`
	AgentLimit     int               `json:"agent_limit"`
	LiveAgentCount int               `json:"live_agent_count"`
	Text           string            `json:"text"`
	Error          string            `json:"error"`
	Tool           string            `json:"tool"`
	CallID         string            `json:"call_id"`
	Code           string            `json:"code"`
	Output         string            `json:"output"`
	Status         string            `json:"status"`
	RunMode        string            `json:"run_mode"`
	Outcome        string            `json:"outcome"`
	Description    string            `json:"description"`
	QueueCount     int               `json:"queue_count"`
	SteerCount     int               `json:"steer_count"`
	Index          int               `json:"index"`
	QueuedInbox    []apiMessage      `json:"queued_messages"`
	SteeredInbox   []apiMessage      `json:"steered_messages"`
	Path           string            `json:"path"`
	Name           string            `json:"name"`
	Action         string            `json:"action"`
	Added          int               `json:"added"`
	Removed        int               `json:"removed"`
	FilesChanged   int               `json:"files_changed"`
	LinesChanged   int               `json:"lines_changed"`
	Diff           []diffFileEntry   `json:"diff"`
	Todos          []todoItem        `json:"todos"`
	Schedules      []scheduleItem    `json:"schedules"`
	// Mesh rides the mesh.changed event with the mesh.status result shape.
	Mesh         *meshStatus          `json:"mesh"`
	Conversation *conversationPayload `json:"conversation"`
	Metadata     *conversationPayload `json:"metadata"`
	// Context is the accounting sibling of metadata on metadata.updated and
	// assistant.completed events (the snapshot carries it inside Conversation).
	Context  *contextAccountingPayload `json:"context"`
	Goal     *goalPayload              `json:"goal"`
	Question *questionPayload          `json:"question"`
	Secret   *secretPayload            `json:"secret"`
	Source   string                    `json:"source"`
	Decision string                    `json:"decision"`

	TargetAgentID   string      `json:"target_agent_id"`
	Auth            *authReport `json:"auth"`
	Onboarded       bool        `json:"onboarded"`
	UpdateAvailable string      `json:"update_available"`
	// TerminalInstalled is what the daemon's last self-update actually put on
	// disk. It rides both the ready handshake and the terminal_installed
	// event, so a session learns either by reconnecting or in place.
	TerminalInstalled *terminalInstalled `json:"terminal_installed"`
	Target            string             `json:"target"`
	ProtocolVersion   int                `json:"protocol_version"`
	ServerVersion     string             `json:"server_version"`
	Stage             string             `json:"stage"`
	Detail            string             `json:"detail"`
	Reason            string             `json:"reason"`
	Version           string             `json:"version"`
	TerminalVersion   string             `json:"terminal_version"`
	InstanceToken     string             `json:"instance_token"`
	Token             string             `json:"token"`
	CountdownSeconds  int                `json:"countdown_seconds"`
	Draft             string             `json:"draft"`
	Automatic         bool               `json:"automatic"`
	BeforeTokens      int                `json:"before_tokens"`
}

type goalPayload struct {
	Goal       string `json:"goal"`
	GoalStatus string `json:"goal_status"`
	GoalTurns  int    `json:"goal_turns"`
}

type requestContext struct {
	method   string
	agentID  string
	sequence int
	// attachName correlates a conversation.attach response with the pending
	// composer chip it uploads; responses arrive asynchronously.
	attachName string
	// historyBefore is conversation.get's `before` (how many newest messages
	// to skip). A positive value means this response is an older page to
	// prepend, not a newest-window snapshot.
	historyBefore int
}

type backend struct {
	connectionID uint64
	cmd          *exec.Cmd
	stdin        io.WriteCloser
	socket       *websocket.Conn
	socketCancel context.CancelFunc
	messages     chan protocolMessage
	incoming     chan protocolMessage
	logPath      string
	writeMu      sync.Mutex
	pendingMu    sync.Mutex
	nextID       int
	pending      map[string]requestContext
	requeueMu    sync.Mutex
	requeued     []protocolMessage
	closing      bool
	done         chan struct{}
	closeOnce    sync.Once
	// auth is captured from the ready handshake: the terminal must not open
	// without a usable provider, and that decision happens before any view.
	auth *authReport
	// onboarded is true once the user has completed first-run setup. It is
	// independent of whether a provider is currently configured.
	onboarded bool
	// updateAvailable is the newer channel version advertised in the ready
	// payload, if the daemon's periodic check has seen one.
	updateAvailable string
	// terminalInstalled is the daemon's record of the terminal binary it last
	// installed and the paths it replaced; nil when it reported none, which
	// sends the restart decision back to the update-pending marker.
	terminalInstalled *terminalInstalled
	// serverVersion is advertised in the ready handshake.
	serverVersion string
	// firstRun lets the TUI continue first-launch setup with agent safety.
	firstRun bool
	// remote pins reconnects and lifecycle commands to the authenticated gateway profile.
	remote  bool
	gateway gatewayProfile
	// scope is the directory this terminal was launched in, reported to the
	// daemon at handshake so its roster is this project's.
	scope workspaceScope
}

// readyResult is the outcome of waiting for the backend's ready handshake.
// preReady holds stdout lines seen before ready (or before exit), which often
// include Burrito/Mix noise that never reaches server.log (stderr-only).
type readyResult struct {
	err      error
	preReady string
	scanErr  error
}

// maxPreReadyBytes caps how much pre-ready stdout we keep for diagnostics.
const maxPreReadyBytes = 32 * 1024
const protocolVersion = 2

var nextBackendConnectionID atomic.Uint64

func startBackend() (*backend, error) {
	profile, selected, err := gatewaySelection()
	if err != nil {
		return nil, err
	}
	if selected {
		return connectGateway(profile)
	}
	return startLocalBackendForStart()
}

var startLocalBackendForStart = startLocalBackend
var startLocalBackendForReconnect = startLocalBackend

func startLocalBackend() (*backend, error) {
	if runtime, err := readDaemonRuntime(); err == nil && runtime.Endpoint != "" {
		if b, err := connectBackend(runtime.Endpoint); err == nil {
			return b, nil
		}
	}

	release, winner, err := acquireDaemonStartLock()
	if err != nil {
		return nil, err
	}
	if release != nil {
		defer release()
	}
	if winner {
		if err := launchDaemon(); err != nil {
			return nil, err
		}
	}

	deadline := time.Now().Add(45 * time.Second)
	var connectErr error
	for time.Now().Before(deadline) {
		if runtime, err := readDaemonRuntime(); err == nil && runtime.Endpoint != "" {
			if b, err := connectBackend(runtime.Endpoint); err == nil {
				return b, nil
			} else {
				connectErr = err
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	return nil, fmt.Errorf("timed out connecting to Brood Agent daemon: %w (see %s)", connectErr, serverLogPath())
}

func connectBackend(endpoint string) (*backend, error) {
	return connectBackendAt(endpoint, gatewayProfile{}, "", false)
}

func connectGateway(profile gatewayProfile) (*backend, error) {
	token, err := readGatewayToken(profile.TokenFile)
	if err != nil {
		return nil, err
	}
	return connectBackendAt(profile.Address, profile, token, true)
}

func connectBackendAt(endpoint string, profile gatewayProfile, token string, remote bool) (*backend, error) {
	dialContext, cancelDial := context.WithTimeout(context.Background(), 2*time.Second)
	connection, _, err := websocket.Dial(dialContext, endpoint, nil)
	cancelDial()
	if err != nil {
		return nil, err
	}
	connection.SetReadLimit(maxProtocolLineBytes)
	if remote {
		authentication, err := json.Marshal(map[string]string{"type": "authenticate", "token": token})
		if err != nil {
			_ = connection.Close(websocket.StatusInternalError, "authentication encoding failed")
			return nil, err
		}
		writeContext, cancelWrite := context.WithTimeout(context.Background(), 2*time.Second)
		err = connection.Write(writeContext, websocket.MessageText, authentication)
		cancelWrite()
		if err != nil {
			_ = connection.Close(websocket.StatusInternalError, "authentication failed")
			return nil, fmt.Errorf("send gateway authentication: %w", err)
		}
	}
	done := make(chan struct{})
	incoming, messages := protocolQueue(done)
	readContext, cancelRead := context.WithCancel(context.Background())
	b := &backend{connectionID: nextBackendConnectionID.Add(1), socket: connection, socketCancel: cancelRead, incoming: incoming, messages: messages, logPath: serverLogPath(), pending: make(map[string]requestContext), remote: remote, gateway: profile, done: done}
	ready := make(chan readyResult, 1)
	go b.readWebSocket(readContext, connection, ready)
	select {
	case result := <-ready:
		if result.err != nil {
			cancelRead()
			_ = connection.Close(websocket.StatusPolicyViolation, "handshake failed")
			return nil, result.err
		}
		// Report this terminal's directory before any other request: the
		// daemon keeps it as per-connection state and every later
		// agents.list on this connection is answered in that scope.
		// A gateway terminal deliberately stays unscoped - its local
		// directories mean nothing on the daemon's machine, so scoping
		// there would hide the whole remote roster.
		if !b.remote {
			scope, err := detectScope()
			if err != nil {
				cancelRead()
				_ = connection.Close(websocket.StatusInternalError, "scope detection failed")
				return nil, err
			}
			b.scope = scope
			if b.scope.Cwd != "" || b.scope.Root != "" {
				_ = b.request("session.scope", map[string]string{"cwd": b.scope.Cwd, "root": b.scope.Root})
			}
		}
		return b, nil
	case <-time.After(5 * time.Second):
		cancelRead()
		_ = connection.Close(websocket.StatusPolicyViolation, "handshake timed out")
		return nil, fmt.Errorf("backend handshake timed out")
	}
}

func launchDaemon() error {
	pending, hasPending := loadUpdatePending()
	executable, err := supervisorExecutable(pending, hasPending, os.Executable)
	if err != nil {
		return err
	}
	executable, err = durableClientExecutable(executable)
	if err != nil {
		return err
	}
	cmd := exec.Command(executable, "__daemon_supervisor")
	logPath := serverLogPath()
	log := openServerLog(logPath)
	cmd.Stdin = nil
	cmd.Stdout = log
	cmd.Stderr = log
	// Pin the resolved state dir so the daemon (and its Mix backend in dev)
	// always agrees with this client about state, socket, and defaults.
	cmd.Env = append(os.Environ(),
		"BROOD_CLIENT_EXECUTABLE="+executable,
		"BROOD_STATE_DIR="+stateDir(),
	)
	configureBackendProcess(cmd)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start Brood Agent daemon supervisor: %w", err)
	}
	return cmd.Process.Release()
}

const daemonRestartExitCode = 75

func runDaemonSupervisor() int {
	return runDaemonSupervisorWith(backendCommand)
}

func runDaemonSupervisorWith(command func() (*exec.Cmd, error)) int {
restart:
	cmd, err := command()
	if err != nil {
		appendServerLog(serverLogPath(), fmt.Sprintf("--- BEAM launch failed %s ---\nerror: %v\n\n", time.Now().Format(time.RFC3339), err))
		return 1
	}
	cmd.Stdin = nil
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Env = append(os.Environ(), "ERL_CRASH_DUMP="+filepath.Join(stateDir(), "erl_crash.dump"))
	if err := cmd.Start(); err != nil {
		appendServerLog(serverLogPath(), fmt.Sprintf("--- BEAM launch failed %s ---\nerror: %v\n\n", time.Now().Format(time.RFC3339), err))
		return 1
	}
	err = cmd.Wait()
	exitCode := -1
	if cmd.ProcessState != nil {
		exitCode = cmd.ProcessState.ExitCode()
	}
	appendServerLog(serverLogPath(), formatRuntimeExitDiagnostic(time.Now(), exitCode, err))
	if exitCode == daemonRestartExitCode {
		goto restart
	}
	if exitCode < 0 {
		return 1
	}
	return exitCode
}

func acquireDaemonStartLock() (release func(), winner bool, err error) {
	if err = os.MkdirAll(stateDir(), 0o700); err != nil {
		return nil, false, err
	}
	path := filepath.Join(stateDir(), "daemon-start.lock")
	if err = os.Mkdir(path, 0o700); err == nil {
		return func() { _ = os.Remove(path) }, true, nil
	}
	if !os.IsExist(err) {
		return nil, false, err
	}
	if info, statErr := os.Stat(path); statErr == nil && time.Since(info.ModTime()) > time.Minute {
		if os.Remove(path) == nil {
			return acquireDaemonStartLock()
		}
	}
	return nil, false, nil
}

// A protocol line can contain one base64-encoded 20 MiB attachment plus its
// JSON wrapper. Keep this in lockstep with Socket.protocol_max_line_bytes/0;
// a smaller Scanner cap looks exactly like a daemon crash to the terminal.
const maxProtocolLineBytes = maxImageAttachmentBytes*4/3 + 64*1024

func (b *backend) read(stdout io.Reader, ready chan<- readyResult) {
	scanner := bufio.NewScanner(stdout)
	scanner.Buffer(make([]byte, 64*1024), maxProtocolLineBytes)
	isReady := false
	var preReady strings.Builder
	for scanner.Scan() {
		line := scanner.Bytes()
		if !isReady {
			appendCapped(&preReady, line, maxPreReadyBytes)
		}
		var message protocolMessage
		if err := json.Unmarshal(line, &message); err != nil {
			continue // Mix/Burrito may write non-JSON lines before the protocol is ready.
		}
		if !isReady && message.Type == "error" {
			ready <- readyResult{err: errors.New("gateway authentication failed")}
			if b.incoming != nil {
				close(b.incoming)
			} else {
				close(b.messages)
			}
			return
		}
		if message.Type == "event" && message.Event == "ready" && !isReady {
			if b.cmd == nil && message.ProtocolVersion != protocolVersion {
				ready <- readyResult{err: fmt.Errorf("incompatible daemon protocol %d (client requires %d)", message.ProtocolVersion, protocolVersion)}
				if b.incoming != nil {
					close(b.incoming)
				} else {
					close(b.messages)
				}
				return
			}
			isReady = true
			b.auth = message.Auth
			b.onboarded = message.Onboarded
			b.updateAvailable = message.UpdateAvailable
			b.terminalInstalled = message.TerminalInstalled
			b.serverVersion = message.ServerVersion
			ready <- readyResult{}
			continue
		}
		if isReady {
			message.sourceID = b.connectionID
			_ = b.deliver(message)
		}
	}
	if !isReady {
		ready <- readyResult{
			err:      errBackendNotReady,
			preReady: preReady.String(),
			scanErr:  scanner.Err(),
		}
	} else if b.cmd != nil {
		exitCode := b.waitForExit()
		logPath := b.logPath
		if logPath == "" {
			logPath = serverLogPath()
		}
		reason := fmt.Sprintf("BEAM exited (exit %s; see %s)", formatExitCode(exitCode), logPath)
		appendServerLog(logPath, formatRuntimeExitDiagnostic(time.Now(), exitCode, scanner.Err()))
		event := "backend.exited"
		if exitCode == daemonRestartExitCode {
			// A direct-child BEAM honoring the restart contract (exit 75) is
			// asking to be relaunched. Only the detached __daemon_supervisor
			// loops on 75; here the terminal owns the process, so surface a
			// distinct event and let the model relaunch through the daemon
			// path — which also upgrades the BEAM to supervised.
			event = "backend.restarting"
			reason = "Daemon restarting…"
		}
		message := protocolMessage{sourceID: b.connectionID, Type: "error", Event: event, Error: reason}
		_ = b.deliver(message)
	} else if !b.isClosing() {
		logPath := b.logPath
		reason := fmt.Sprintf("BEAM connection closed unexpectedly; see %s", logPath)
		appendServerLog(logPath, fmt.Sprintf("--- BEAM connection lost %s ---\nstdout_scan_error: %v\n\n", time.Now().Format(time.RFC3339), scanner.Err()))
		message := protocolMessage{sourceID: b.connectionID, Type: "error", Event: "backend.exited", Error: reason}
		_ = b.deliver(message)
	}
	if b.incoming != nil {
		close(b.incoming)
	} else {
		close(b.messages)
	}
}

func (b *backend) readWebSocket(ctx context.Context, connection *websocket.Conn, ready chan<- readyResult) {
	isReady := false
	var readErr error

	for {
		_, payload, err := connection.Read(ctx)
		if err != nil {
			readErr = err
			break
		}

		var message protocolMessage
		if err := json.Unmarshal(payload, &message); err != nil {
			readErr = fmt.Errorf("decode daemon message: %w", err)
			break
		}

		if message.Type == "event" && message.Event == "ready" && !isReady {
			if message.ProtocolVersion != protocolVersion {
				ready <- readyResult{err: fmt.Errorf("incompatible daemon protocol %d (client requires %d)", message.ProtocolVersion, protocolVersion)}
				close(b.incoming)
				return
			}
			isReady = true
			b.auth = message.Auth
			b.onboarded = message.Onboarded
			b.updateAvailable = message.UpdateAvailable
			b.terminalInstalled = message.TerminalInstalled
			b.serverVersion = message.ServerVersion
			ready <- readyResult{}
			continue
		}

		if isReady {
			message.sourceID = b.connectionID
			if !b.deliver(message) {
				break
			}
		}
	}

	if !isReady {
		if websocket.CloseStatus(readErr) == websocket.StatusPolicyViolation {
			readErr = errors.New("gateway authentication failed")
		}
		ready <- readyResult{err: fmt.Errorf("%w: %v", errBackendNotReady, readErr)}
	} else if !b.isClosing() {
		reason := fmt.Sprintf("BEAM connection closed unexpectedly: %v; see %s", readErr, b.logPath)
		message := protocolMessage{sourceID: b.connectionID, Type: "error", Event: "backend.exited", Error: reason}
		_ = b.deliver(message)
	}
	close(b.incoming)
}

func (b *backend) deliver(message protocolMessage) bool {
	if b.incoming == nil {
		b.messages <- message
		return true
	}
	if b.done == nil {
		b.incoming <- message
		return true
	}
	select {
	case b.incoming <- message:
		return true
	case <-b.done:
		return false
	}
}

func (b *backend) waitForExit() int {
	if b == nil || b.cmd == nil {
		return -1
	}
	if b.cmd.ProcessState == nil {
		_ = b.cmd.Wait()
	}
	if b.cmd.ProcessState == nil {
		return -1
	}
	return b.cmd.ProcessState.ExitCode()
}

func formatRuntimeExitDiagnostic(at time.Time, exitCode int, scanErr error) string {
	var report strings.Builder
	fmt.Fprintf(&report, "--- BEAM runtime exit %s ---\n", at.Format(time.RFC3339))
	fmt.Fprintf(&report, "exit_code: %s\n", formatExitCode(exitCode))
	if scanErr != nil {
		fmt.Fprintf(&report, "stdout_scan_error: %v\n", scanErr)
	}
	report.WriteByte('\n')
	return report.String()
}

// protocolQueue decouples pipe draining from terminal rendering. A fixed-size
// channel eventually backpressures stdout during a dense provider stream;
// once that happens BEAM's sole protocol writer cannot emit heartbeats either.
// This relay always accepts the next decoded envelope and preserves ordering.
func protocolQueue(cancel ...<-chan struct{}) (chan protocolMessage, chan protocolMessage) {
	var done <-chan struct{}
	if len(cancel) > 0 {
		done = cancel[0]
	}
	in := make(chan protocolMessage)
	out := make(chan protocolMessage)
	go func() {
		defer close(out)
		queue := make([]protocolMessage, 0, 256)
		for in != nil || len(queue) > 0 {
			var send chan protocolMessage
			var next protocolMessage
			if len(queue) > 0 {
				send = out
				next = queue[0]
			}
			select {
			case <-done:
				return
			case message, ok := <-in:
				if !ok {
					in = nil
				} else {
					queue = append(queue, message)
				}
			case send <- next:
				queue[0] = protocolMessage{}
				queue = queue[1:]
			}
		}
	}()
	return in, out
}

// errBackendNotReady is a sentinel used only to mark the failure path; the
// user-facing text is built in failStartup with exit code and log path.
var errBackendNotReady = fmt.Errorf("Elixir backend exited before becoming ready")

// failStartup reaps the child, writes a diagnostic block to server.log (exit
// code, command, any pre-ready stdout), and returns a clear error. The backend
// often dies with exit 0 and empty stderr, so server.log would otherwise stay
// blank while the client told the user to "see" it.
func (b *backend) failStartup(reason, preReady string, scanErr error, logPath string) error {
	exitCode := b.reap()
	block := formatStartupDiagnostic(startupDiagnostic{
		When:     time.Now(),
		Reason:   reason,
		Args:     b.cmd.Args,
		Dir:      b.cmd.Dir,
		ExitCode: exitCode,
		ScanErr:  scanErr,
		PreReady: preReady,
		LogPath:  logPath,
	})
	appendServerLog(logPath, block)

	msg := fmt.Sprintf("Elixir backend %s (exit %s; see %s)", reason, formatExitCode(exitCode), logPath)
	if scanErr != nil {
		return fmt.Errorf("%s: %v", msg, scanErr)
	}
	return fmt.Errorf("%s", msg)
}

type startupDiagnostic struct {
	When     time.Time
	Reason   string
	Args     []string
	Dir      string
	ExitCode int // -1 if unknown / still running when reaped failed
	ScanErr  error
	PreReady string
	LogPath  string
}

func formatStartupDiagnostic(d startupDiagnostic) string {
	var b strings.Builder
	fmt.Fprintf(&b, "--- backend startup failure %s ---\n", d.When.Format(time.RFC3339))
	fmt.Fprintf(&b, "reason: %s\n", d.Reason)
	if len(d.Args) > 0 {
		fmt.Fprintf(&b, "command: %s\n", strings.Join(d.Args, " "))
	}
	if d.Dir != "" {
		fmt.Fprintf(&b, "dir: %s\n", d.Dir)
	}
	fmt.Fprintf(&b, "exit_code: %s\n", formatExitCode(d.ExitCode))
	if d.ScanErr != nil {
		fmt.Fprintf(&b, "stdout_scan_error: %v\n", d.ScanErr)
	}
	if strings.TrimSpace(d.PreReady) == "" {
		fmt.Fprintf(&b, "stdout_before_ready: (empty)\n")
	} else {
		fmt.Fprintf(&b, "stdout_before_ready:\n%s", d.PreReady)
		if !strings.HasSuffix(d.PreReady, "\n") {
			b.WriteByte('\n')
		}
	}
	b.WriteByte('\n')
	return b.String()
}

func formatExitCode(code int) string {
	if code < 0 {
		return "unknown"
	}
	return fmt.Sprintf("%d", code)
}

// reap closes stdin, interrupts if needed, and waits for the process. Returns
// the exit code, or -1 if it could not be determined. Safe to call more than
// once: subsequent calls return the already-recorded exit status.
func (b *backend) reap() int {
	if b == nil || b.cmd == nil {
		return -1
	}
	if b.cmd.ProcessState != nil {
		return b.cmd.ProcessState.ExitCode()
	}
	if b.stdin != nil {
		_ = b.stdin.Close()
		b.stdin = nil
	}
	if b.cmd.Process != nil {
		_ = b.cmd.Process.Signal(os.Interrupt)
	}
	// cmd.Wait records ProcessState even when the exit status is non-zero.
	_ = b.cmd.Wait()
	if b.cmd.ProcessState != nil {
		return b.cmd.ProcessState.ExitCode()
	}
	return -1
}

// appendCapped appends a stdout line (plus newline) until max bytes.
func appendCapped(buf *strings.Builder, line []byte, max int) {
	if buf.Len() >= max {
		return
	}
	remain := max - buf.Len()
	if len(line)+1 > remain {
		if remain > 1 {
			buf.Write(line[:remain-1])
			buf.WriteByte('\n')
		}
		return
	}
	buf.Write(line)
	buf.WriteByte('\n')
}

func (b *backend) reserveRequestID() string {
	if b == nil {
		return ""
	}
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	b.nextID++
	return fmt.Sprintf("%d", b.nextID)
}

func (b *backend) request(method string, params any) error {
	return b.requestWithID("", method, params)
}

func (b *backend) requestWithID(id, method string, params any) error {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	if b.closing || (b.socket == nil && b.stdin == nil) {
		return fmt.Errorf("backend connection is closed")
	}
	sequence := b.nextID
	if id == "" {
		b.nextID++
		id = fmt.Sprintf("%d", b.nextID)
		sequence = b.nextID
	} else if parsed, err := fmt.Sscanf(id, "%d", &sequence); err != nil || parsed != 1 {
		sequence = b.nextID
	}
	request := map[string]any{"type": "request", "id": id, "method": method}
	context := requestContext{method: method, sequence: sequence}
	switch values := params.(type) {
	case map[string]string:
		context.agentID = values["agent_id"]
	case map[string]any:
		context.agentID, _ = values["agent_id"].(string)
		if method == "conversation.attach" {
			context.attachName, _ = values["name"].(string)
		}
		if method == "conversation.get" {
			switch before := values["before"].(type) {
			case int:
				context.historyBefore = before
			case float64:
				context.historyBefore = int(before)
			}
		}
	}
	if params != nil {
		request["params"] = params
	}
	encoded, err := json.Marshal(request)
	if err != nil {
		return err
	}
	b.pendingMu.Lock()
	if b.pending == nil {
		b.pending = make(map[string]requestContext)
	}
	b.pending[id] = context
	b.pendingMu.Unlock()

	err = b.writeEncoded(encoded)
	if err != nil {
		b.pendingMu.Lock()
		delete(b.pending, id)
		b.pendingMu.Unlock()
	}
	return err
}

func (b *backend) writeEncoded(encoded []byte) error {
	if b.socket != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		return b.socket.Write(ctx, websocket.MessageText, encoded)
	}
	if b.stdin != nil {
		_, err := b.stdin.Write(append(encoded, '\n'))
		return err
	}
	return fmt.Errorf("backend connection is closed")
}

// takeRequest associates an asynchronous protocol response with the request
// that caused it. The server intentionally processes requests concurrently.
func (b *backend) takeRequest(id string) (requestContext, bool) {
	b.pendingMu.Lock()
	defer b.pendingMu.Unlock()
	context, ok := b.pending[id]
	delete(b.pending, id)
	return context, ok
}

func (b *backend) Close() {
	if b == nil {
		return
	}
	b.writeMu.Lock()
	if b.closing {
		b.writeMu.Unlock()
		return
	}
	b.closing = true
	cancel := b.socketCancel
	socket := b.socket
	b.socketCancel = nil
	b.socket = nil
	if b.cmd == nil && b.stdin != nil {
		_ = b.stdin.Close()
		b.stdin = nil
	}
	b.writeMu.Unlock()
	if cancel != nil {
		cancel()
	}
	if socket != nil {
		_ = socket.Close(websocket.StatusNormalClosure, "")
	}
	b.closeOnce.Do(func() {
		if b.done != nil {
			close(b.done)
		}
	})
	if b.cmd != nil {
		_ = b.reap()
	}
}

func (b *backend) isClosing() bool {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	return b.closing
}

// serverLogPath is the file that receives backend stderr and startup
// diagnostics. Overridable via BROOD_STATE_DIR.
func serverLogPath() string {
	return filepath.Join(stateDir(), "server.log")
}

// openServerLog opens the file that receives the backend's stderr, falling
// back to discarding it rather than ever writing to the terminal.
func openServerLog(path string) io.Writer {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return io.Discard
	}
	log, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return io.Discard
	}
	return log
}

// appendServerLog writes a diagnostic block to the server log. Separate from
// the child's stderr handle so failure notes still land even when the process
// produced no stderr.
func appendServerLog(path, text string) {
	if path == "" || text == "" {
		return
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	_, _ = f.WriteString(text)
	_ = f.Close()
}

// defaultServerDir can be stamped at build time via
// -ldflags "-X main.defaultServerDir=/path/to/brood/server" so a development
// binary installed onto PATH can launch the Mix backend from any project dir.
var defaultServerDir string

func findServerDir() (string, error) {
	if configured := os.Getenv("BROOD_SERVER_DIR"); configured != "" {
		return configured, nil
	}
	var candidates []string
	if workingDir, err := os.Getwd(); err == nil {
		candidates = append(candidates,
			filepath.Join(workingDir, "server"),
			filepath.Join(workingDir, "..", "server"),
		)
	}
	if defaultServerDir != "" {
		candidates = append(candidates, defaultServerDir)
	}
	if exe, err := os.Executable(); err == nil {
		if resolved, err := filepath.EvalSymlinks(exe); err == nil {
			exeDir := filepath.Dir(resolved)
			candidates = append(candidates,
				filepath.Join(exeDir, "server"),
				filepath.Join(exeDir, "..", "server"),
			)
		}
	}
	for _, candidate := range candidates {
		if info, err := os.Stat(filepath.Join(candidate, "mix.exs")); err == nil && !info.IsDir() {
			return candidate, nil
		}
	}
	return "", fmt.Errorf("could not find server/; set BROOD_SERVER_DIR")
}

// The last-agent record lives in the server's state root so one
// BROOD_STATE_DIR moves both agent data and the terminal preference together.
// It is keyed per project root: see lastAgentPathFor in scope.go.
func loadLastAgent(path string) string {
	contents, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(contents))
}
func saveLastAgent(path, agentID string) {
	if path == "" || agentID == "" {
		return
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return
	}
	_ = os.WriteFile(path, []byte(agentID+"\n"), 0o600)
}

// showThinkingPath persists the terminal's "show thinking" preference in the
// shared state root so it survives restarts and moves with BROOD_STATE_DIR.
func showThinkingPath() string {
	dir := stateDir()
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, "show-thinking")
}

// loadShowThinking defaults to hidden: thinking rows only render after the
// user opts in from Settings.
func loadShowThinking(path string) bool {
	contents, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	return strings.TrimSpace(string(contents)) == "on"
}

func saveShowThinking(path string, enabled bool) {
	if path == "" {
		return
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return
	}
	value := "off"
	if enabled {
		value = "on"
	}
	_ = os.WriteFile(path, []byte(value+"\n"), 0o600)
}

func isProtocolError(message protocolMessage) bool {
	return message.Type == "response" && strings.Contains(string(message.Result), `"error"`)
}
