package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/mattn/go-isatty"
)

// execRequest is a single non-interactive turn: create (or reuse) an agent,
// submit a prompt, wait until the run settles, print the reply, exit.
type execRequest struct {
	prompt          string
	promptFromStdin bool
	cwd             string
	provider        string
	model           string
	permissionMode  string
	timeout         time.Duration
	asJSON          bool
	agentID         string
	help            bool
}

const (
	defaultExecTimeout    = 60 * time.Minute
	defaultExecPermission = "allow_all"
	execPollInterval      = 400 * time.Millisecond
	execRPCTimeout        = 30 * time.Second
)

const execUsage = `brood exec — run one agent turn without opening the terminal.

Usage:
  brood exec [options] [--] <prompt>
  brood exec [options] -                 Read the prompt from stdin
  echo "fix the tests" | brood exec      Same, when stdin is not a tty

Options:
  --cwd DIR                 Project root for the new agent (also BROOD_CWD)
  --provider NAME           Pin the provider for this agent only
  --model NAME              Pin the model for this agent only
  --permission-mode MODE    allow_all | approve | manual
                            (default: allow_all)
  --full-auto               Same as --permission-mode allow_all
  --timeout DURATION        How long to wait (Go duration, default 60m).
                            0 or 0s means wait indefinitely.
  --json                    Print a machine-readable result on stdout
  --agent-id ID             Reuse an existing agent instead of creating one
  --help                    Show this message

Exit status:
  0  the run settled and the agent did not block on a question or secret
  1  the run failed, timed out, or blocked
  2  usage error

Headless exec cannot answer Brood.ask or Brood.ask_secret. It fails rather
than hang. Permission mode defaults to allow_all; hard bans still deny.
The agent is left in the roster so you can open the terminal and read it.

Examples:
  brood exec --cwd /tmp/task "Write hello.txt containing hello"
  brood exec --provider xai --model grok-4.6 --timeout 15m "fix the tests"
`

func parseExecArgs(args []string) (command, error) {
	req := execRequest{
		permissionMode: defaultExecPermission,
		timeout:        defaultExecTimeout,
	}
	rest := args
	for len(rest) > 0 {
		arg := rest[0]
		if arg == "--" {
			req.prompt = strings.TrimSpace(strings.Join(rest[1:], " "))
			rest = nil
			break
		}
		if arg == "--help" || arg == "-h" {
			req.help = true
			return command{kind: commandExec, exec: req}, nil
		}
		if !strings.HasPrefix(arg, "-") {
			req.prompt = strings.TrimSpace(strings.Join(rest, " "))
			rest = nil
			break
		}
		switch arg {
		case "-":
			req.promptFromStdin = true
			rest = rest[1:]
			if len(rest) > 0 {
				return command{}, fmt.Errorf("unexpected argument %q after '-'", rest[0])
			}
		case "--json":
			req.asJSON = true
			rest = rest[1:]
		case "--full-auto":
			req.permissionMode = defaultExecPermission
			rest = rest[1:]
		case "--cwd", "--provider", "--model", "--permission-mode", "--timeout", "--agent-id":
			if len(rest) < 2 {
				return command{}, fmt.Errorf("%s needs a value", arg)
			}
			value := rest[1]
			rest = rest[2:]
			switch arg {
			case "--cwd":
				abs, err := resolveExecCwd(value)
				if err != nil {
					return command{}, err
				}
				req.cwd = abs
			case "--provider":
				req.provider = value
			case "--model":
				req.model = value
			case "--permission-mode":
				mode := normalizePermissionMode(value)
				if !validExecPermissionMode(mode) {
					return command{}, fmt.Errorf("unknown permission mode %q", value)
				}
				req.permissionMode = mode
			case "--timeout":
				d, err := parseExecTimeout(value)
				if err != nil {
					return command{}, err
				}
				req.timeout = d
			case "--agent-id":
				if strings.TrimSpace(value) == "" {
					return command{}, fmt.Errorf("--agent-id needs a value")
				}
				req.agentID = value
			}
		default:
			return command{}, fmt.Errorf("unknown exec option %q", arg)
		}
	}
	return command{kind: commandExec, exec: req}, nil
}

func resolveExecCwd(value string) (string, error) {
	if strings.TrimSpace(value) == "" {
		return "", fmt.Errorf("--cwd needs a directory")
	}
	abs, err := filepath.Abs(value)
	if err != nil {
		return "", fmt.Errorf("--cwd: %w", err)
	}
	info, err := os.Stat(abs)
	if err != nil {
		return "", fmt.Errorf("--cwd %q: %w", value, err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("--cwd %q is not a directory", value)
	}
	return abs, nil
}

func parseExecTimeout(value string) (time.Duration, error) {
	if value == "0" {
		return 0, nil
	}
	d, err := time.ParseDuration(value)
	if err != nil {
		return 0, fmt.Errorf("invalid --timeout %q (use a Go duration like 30m or 2h)", value)
	}
	if d < 0 {
		return 0, fmt.Errorf("--timeout must not be negative")
	}
	return d, nil
}

func normalizePermissionMode(mode string) string {
	return strings.ReplaceAll(strings.TrimSpace(mode), "-", "_")
}

func validExecPermissionMode(mode string) bool {
	switch mode {
	case "allow_all", "approve", "manual":
		return true
	default:
		return false
	}
}

func resolveExecPrompt(req execRequest, stdin io.Reader, stdinIsTTY bool) (string, error) {
	if req.promptFromStdin {
		data, err := io.ReadAll(stdin)
		if err != nil {
			return "", fmt.Errorf("read prompt from stdin: %w", err)
		}
		prompt := strings.TrimSpace(string(data))
		if prompt == "" {
			return "", fmt.Errorf("stdin was empty")
		}
		return prompt, nil
	}
	if strings.TrimSpace(req.prompt) != "" {
		return strings.TrimSpace(req.prompt), nil
	}
	if !stdinIsTTY {
		data, err := io.ReadAll(stdin)
		if err != nil {
			return "", fmt.Errorf("read prompt from stdin: %w", err)
		}
		prompt := strings.TrimSpace(string(data))
		if prompt == "" {
			return "", fmt.Errorf("exec needs a prompt")
		}
		return prompt, nil
	}
	return "", fmt.Errorf("exec needs a prompt")
}

func runExec(b *backend, req execRequest) int {
	prompt, err := resolveExecPrompt(req, os.Stdin, isatty.IsTerminal(os.Stdin.Fd()))
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood:", err)
		return 2
	}
	req.prompt = prompt

	if b.auth != nil && !b.auth.Configured {
		fmt.Fprintln(os.Stderr, "brood: no provider is configured. Run `brood login` first.")
		return 1
	}

	started := time.Now()
	agentID := req.agentID
	if agentID == "" {
		created, err := execCreateAgent(b)
		if err != nil {
			return execFail(req, started, "", err)
		}
		agentID = created
		fmt.Fprintf(os.Stderr, "created agent %s\n", agentID)
	} else {
		fmt.Fprintf(os.Stderr, "using agent %s\n", agentID)
	}

	if err := execConfigureAgent(b, agentID, req); err != nil {
		return execFail(req, started, agentID, err)
	}
	fmt.Fprintf(os.Stderr, "permission mode: %s\n", req.permissionMode)

	snap, err := execSend(b, agentID, req.prompt)
	if err != nil {
		return execFail(req, started, agentID, err)
	}
	fmt.Fprintln(os.Stderr, "running")

	final, jobs, err := execWait(b, agentID, snap, req.timeout)
	elapsed := time.Since(started)
	if err != nil {
		return execFail(req, started, agentID, err)
	}
	if blocked := execBlocked(final); blocked != "" {
		return execFail(req, started, agentID, fmt.Errorf("%s", blocked))
	}

	text := lastAssistantText(final.Messages)
	if req.asJSON {
		return writeExecJSON(os.Stdout, execResult{
			OK:      true,
			AgentID: agentID,
			Status:  final.Status,
			Text:    text,
			Jobs:    jobs,
			Elapsed: elapsed.Milliseconds(),
			Usage:   execUsageFromSnapshot(final),
			Tools:   execToolsFromSnapshot(final),
		})
	}
	if text != "" {
		fmt.Println(text)
	}
	fmt.Fprintf(os.Stderr, "settled in %s (agent %s)\n", elapsed.Round(time.Millisecond), agentID)
	return 0
}

type execResult struct {
	OK      bool            `json:"ok"`
	AgentID string          `json:"agent_id,omitempty"`
	Status  string          `json:"status,omitempty"`
	Text    string          `json:"text,omitempty"`
	Error   string          `json:"error,omitempty"`
	Jobs    int             `json:"jobs,omitempty"`
	Elapsed int64           `json:"elapsed_ms"`
	Usage   *execTokenUsage `json:"usage,omitempty"`
	Tools   *execTools      `json:"tools,omitempty"`
}

// execTokenUsage is billed provider usage for this conversation, summed across
// measured rounds. Distinct from the context-bar input_tokens figure.
type execTokenUsage struct {
	InputTokens  int `json:"input_tokens"`
	CacheTokens  int `json:"cache_tokens"`
	OutputTokens int `json:"output_tokens"`
	Turns        int `json:"turns"`
}

// execTools counts settled tool-role transcript rows.
type execTools struct {
	Calls  int            `json:"calls"`
	ByName map[string]int `json:"by_name,omitempty"`
}

func execFail(req execRequest, started time.Time, agentID string, err error) int {
	fmt.Fprintln(os.Stderr, "brood:", err)
	if req.asJSON {
		_ = writeExecJSON(os.Stdout, execResult{
			OK:      false,
			AgentID: agentID,
			Error:   err.Error(),
			Elapsed: time.Since(started).Milliseconds(),
		})
	}
	return 1
}

func writeExecJSON(out io.Writer, result execResult) int {
	encoded, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood: encode result:", err)
		return 1
	}
	fmt.Fprintln(out, string(encoded))
	if result.OK {
		return 0
	}
	return 1
}

type execCreateReply struct {
	Agent        *agentSummary        `json:"agent"`
	Conversation *conversationPayload `json:"conversation"`
	Error        string               `json:"error"`
}

type execConversationReply struct {
	Conversation *conversationPayload `json:"conversation"`
	Error        string               `json:"error"`
}

type execListReply struct {
	Agents []agentSummary `json:"agents"`
	Error  string         `json:"error"`
}

type execDefaultsReply struct {
	Defaults defaultsPayload `json:"defaults"`
	Error    string          `json:"error"`
}

type execAgentReply struct {
	Agent *agentSummary `json:"agent"`
	Error string        `json:"error"`
}

func execCall(b *backend, method string, params any, dest any) error {
	raw, err := b.call(method, params, execRPCTimeout)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(raw, dest); err != nil {
		return fmt.Errorf("decode %s: %w", method, err)
	}
	return nil
}

func execCreateAgent(b *backend) (string, error) {
	var reply execCreateReply
	if err := execCall(b, "agents.create", nil, &reply); err != nil {
		return "", err
	}
	if reply.Error != "" {
		return "", fmt.Errorf("%s", reply.Error)
	}
	if reply.Agent == nil || reply.Agent.ID == "" {
		return "", fmt.Errorf("agents.create returned no agent")
	}
	return reply.Agent.ID, nil
}

func execConfigureAgent(b *backend, agentID string, req execRequest) error {
	changes := map[string]any{
		"agent_id":        agentID,
		"permission_mode": req.permissionMode,
		"name":            execAgentName(agentID),
		"description":     "headless brood exec turn",
	}
	provider := req.provider
	model := req.model
	if model != "" && provider == "" {
		var defaults execDefaultsReply
		if err := execCall(b, "defaults.get", nil, &defaults); err != nil {
			return fmt.Errorf("defaults.get: %w", err)
		}
		if defaults.Error != "" {
			return fmt.Errorf("%s", defaults.Error)
		}
		provider = defaults.Defaults.Provider
		if provider == "" {
			return fmt.Errorf("--model requires --provider when no default provider is set")
		}
	}
	if provider != "" {
		changes["provider"] = provider
	}
	if model != "" {
		changes["model"] = model
	}
	var reply execAgentReply
	if err := execCall(b, "agents.update", changes, &reply); err != nil {
		return err
	}
	if reply.Error != "" {
		return fmt.Errorf("%s", reply.Error)
	}
	return nil
}

func execAgentName(agentID string) string {
	trimmed := strings.ReplaceAll(agentID, "_", "")
	if len(trimmed) > 8 {
		trimmed = trimmed[:8]
	}
	return "exec-" + trimmed
}

func execSend(b *backend, agentID, prompt string) (conversationPayload, error) {
	var reply execConversationReply
	if err := execCall(b, "conversation.send", map[string]any{"agent_id": agentID, "text": prompt}, &reply); err != nil {
		return conversationPayload{}, err
	}
	if reply.Error != "" {
		return conversationPayload{}, fmt.Errorf("%s", reply.Error)
	}
	if reply.Conversation == nil {
		return conversationPayload{}, fmt.Errorf("conversation.send returned no snapshot")
	}
	return *reply.Conversation, nil
}

func execCancel(b *backend, agentID string) error {
	var reply execConversationReply
	if err := execCall(b, "conversation.cancel", map[string]any{"agent_id": agentID}, &reply); err != nil {
		return err
	}
	if reply.Error != "" {
		return fmt.Errorf("%s", reply.Error)
	}
	return nil
}

func execSnapshot(b *backend, agentID string) (conversationPayload, error) {
	var reply execConversationReply
	if err := execCall(b, "conversation.get", map[string]any{"agent_id": agentID}, &reply); err != nil {
		return conversationPayload{}, err
	}
	if reply.Error != "" {
		return conversationPayload{}, fmt.Errorf("%s", reply.Error)
	}
	if reply.Conversation == nil {
		return conversationPayload{}, fmt.Errorf("conversation.get returned no snapshot")
	}
	return *reply.Conversation, nil
}

func execJobCount(b *backend, agentID string) (int, error) {
	var reply execListReply
	if err := execCall(b, "agents.list", nil, &reply); err != nil {
		return 0, err
	}
	if reply.Error != "" {
		return 0, fmt.Errorf("%s", reply.Error)
	}
	for _, agent := range reply.Agents {
		if agent.ID == agentID {
			return agent.BackgroundJobCount, nil
		}
	}
	return 0, nil
}

func execWait(b *backend, agentID string, initial conversationPayload, timeout time.Duration) (conversationPayload, int, error) {
	snap := initial
	jobs := 0
	if done, _ := execOutcome(snap, jobs); done {
		// Still refresh jobs once so a background launch that raced the
		// send reply cannot look like a finished turn.
		if counted, err := execJobCount(b, agentID); err == nil {
			jobs = counted
		}
		if done, _ = execOutcome(snap, jobs); done {
			return snap, jobs, nil
		}
	}

	deadline := time.Time{}
	if timeout > 0 {
		deadline = time.Now().Add(timeout)
	}
	ticker := time.NewTicker(execPollInterval)
	defer ticker.Stop()
	lastStatus := snap.Status
	for {
		if !deadline.IsZero() && time.Now().After(deadline) {
			return snap, jobs, fmt.Errorf("timed out after %s (status %s)", timeout, snap.Status)
		}
		<-ticker.C
		next, err := execSnapshot(b, agentID)
		if err != nil {
			return snap, jobs, err
		}
		snap = next
		if counted, err := execJobCount(b, agentID); err == nil {
			jobs = counted
		}
		if snap.Status != lastStatus {
			fmt.Fprintf(os.Stderr, "status: %s\n", snap.Status)
			lastStatus = snap.Status
		}
		if done, blocked := execOutcome(snap, jobs); done {
			if blocked != "" {
				if len(snap.PendingManualApprovals) > 0 {
					_ = execCancel(b, agentID)
				}
				return snap, jobs, fmt.Errorf("%s", blocked)
			}
			return snap, jobs, nil
		}
	}
}

// execBlocked reports why a settled snapshot cannot be treated as success.
func execBlocked(snap conversationPayload) string {
	if snap.PendingQuestion != nil {
		return "agent asked a question (headless exec cannot answer)"
	}
	if snap.PendingSecret != nil {
		return "agent requested a secret (headless exec cannot provide one)"
	}
	if len(snap.PendingManualApprovals) > 0 {
		return "agent is waiting for manual approval (headless exec cannot approve)"
	}
	return ""
}

// execBusy is true while the agent still has work in flight.
func execBusy(snap conversationPayload, jobs int) bool {
	if snap.Status == "running" {
		return true
	}
	if len(snap.QueuedMessages) > 0 {
		return true
	}
	return jobs > 0
}

func execOutcome(snap conversationPayload, jobs int) (done bool, blocked string) {
	if blocked = execBlocked(snap); blocked != "" {
		return true, blocked
	}
	if execBusy(snap, jobs) {
		return false, ""
	}
	return true, ""
}

func execUsageFromSnapshot(snap conversationPayload) *execTokenUsage {
	usage := execTokenUsage{
		InputTokens:  snap.UsageInputTokens,
		CacheTokens:  snap.UsageCacheTokens,
		OutputTokens: snap.UsageOutputTokens,
		Turns:        snap.UsageTurns,
	}
	if usage.InputTokens == 0 && usage.CacheTokens == 0 && usage.OutputTokens == 0 && usage.Turns == 0 {
		// Older daemons only report the context-bar figure.
		if snap.InputTokens == 0 && snap.CachedInputTokens == 0 && snap.OutputTokens == 0 {
			return nil
		}
		usage.InputTokens = snap.InputTokens
		usage.CacheTokens = snap.CachedInputTokens
		usage.OutputTokens = snap.OutputTokens
		usage.Turns = 1
	}
	return &usage
}

func execToolsFromSnapshot(snap conversationPayload) *execTools {
	byName := map[string]int{}
	calls := 0
	for _, msg := range snap.Messages {
		if msg.Role != "tool" {
			continue
		}
		calls++
		name := strings.TrimSpace(msg.Tool)
		if name == "" {
			name = "unknown"
		}
		byName[name]++
	}
	if calls == 0 {
		return nil
	}
	return &execTools{Calls: calls, ByName: byName}
}

func lastAssistantText(messages []apiMessage) string {
	for i := len(messages) - 1; i >= 0; i-- {
		msg := messages[i]
		if msg.Role != "assistant" {
			continue
		}
		if strings.TrimSpace(msg.Text) == "" {
			continue
		}
		return msg.Text
	}
	return ""
}
