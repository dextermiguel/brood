package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

// updatePending mirrors update-pending.json, written by the server just
// before it restarts for a staged update. Its presence means a newer terminal
// binary is already on disk and the user may re-exec it at leisure (Ctrl+U).
type updatePending struct {
	TerminalVersion string `json:"terminal_version"`
	TerminalPath    string `json:"terminal_path"`
	StagedAt        string `json:"staged_at"`
}

func updatePendingPath() string {
	return filepath.Join(stateDir(), "update-pending.json")
}

// loadUpdatePending reads update-pending.json; a missing or corrupt file
// reads as "no update pending" (fail closed).
func loadUpdatePending() (updatePending, bool) {
	var pending updatePending
	contents, err := os.ReadFile(updatePendingPath())
	if err != nil {
		return pending, false
	}
	if err := json.Unmarshal(contents, &pending); err != nil {
		return pending, false
	}
	return pending, true
}

// normalizedVersion strips the decoration two spellings of the same build can
// differ by — surrounding whitespace, a leading "v", case — so "v0.3.0" and
// "0.3.0" are recognized as the same terminal.
func normalizedVersion(reported string) string {
	return strings.ToLower(strings.TrimPrefix(strings.TrimSpace(reported), "v"))
}

// updatePendingReadyFor reports whether re-execing would actually change the
// running terminal: the marker must exist AND name a version other than the
// one this process was built as. Marker existence alone is not enough — a
// shell-side `brood update` can leave a marker naming the very version this
// session already runs, and telling the user to restart into their own
// version is noise. When the marker names no version at all we cannot prove
// the restart is pointless, so we keep the old behavior and offer it rather
// than silently swallowing a real update.
func updatePendingReadyFor(running string) bool {
	pending, ok := loadUpdatePending()
	if !ok {
		return false
	}
	staged := normalizedVersion(pending.TerminalVersion)
	if staged == "" {
		return true
	}
	return staged != normalizedVersion(running)
}

// updatePendingReady answers for this process, whose version is stamped into
// the binary at build time (see version.go, the same string `--version`
// prints). Cheap by construction: one small file read and a string compare,
// no subprocess and no network, because this runs on model construction and
// on every reconnect.
func updatePendingReady() bool {
	return updatePendingReadyFor(version)
}

// terminalInstalled is the daemon's record of its last successful self-update:
// the terminal version it installed and every absolute path whose bytes it
// replaced. The paths are what make the offer honest — a daemon that replaced
// some other copy of the terminal has not changed the binary this process
// would re-exec, and offering a restart there loops forever.
type terminalInstalled struct {
	TerminalVersion string   `json:"terminal_version"`
	TerminalPaths   []string `json:"terminal_paths"`
	AutoRestart     bool     `json:"auto_restart,omitempty"`
	InstalledAt     string   `json:"installed_at,omitempty"`
}

// resolvedExecutablePath is installedTerminalPath's resolution half without
// the packaged/remote gating: the running binary's path with symlinks
// resolved, so it can be compared against paths the daemon names. On Linux a
// binary replaced by rename still resolves through /proc/self/exe to its own
// path, which now holds the new inode — exactly the file to compare.
func resolvedExecutablePath(self func() (string, error)) string {
	path, err := self()
	if err != nil || path == "" {
		return ""
	}
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		path = resolved
	}
	absolute, err := filepath.Abs(path)
	if err != nil || !isExecutableFile(absolute) {
		return ""
	}
	return absolute
}

// terminalInstalledOffer answers the only question worth asking: would
// restarting land on different bytes? It does when the daemon installed a
// version other than the one this process was built as AND one of the paths
// it replaced is this process's own executable. Path identity is by
// device+inode (os.SameFile), never by spelling: /usr/local/bin/brood and a
// symlink to it are the same binary, and two different installs can share a
// basename. The second return value is that path — the stable on-disk name to
// re-exec, which os.Executable may no longer give after the rename.
func terminalInstalledOffer(record *terminalInstalled, running string, self func() (string, error)) (bool, string) {
	if record == nil {
		return false, ""
	}
	if normalizedVersion(record.TerminalVersion) == normalizedVersion(running) {
		return false, ""
	}
	own := resolvedExecutablePath(self)
	if own == "" {
		return false, ""
	}
	for _, path := range record.TerminalPaths {
		if path == "" || !filepath.IsAbs(path) {
			continue
		}
		if sameTerminalFile(path, own) {
			return true, path
		}
	}
	return false, ""
}

// restartOffer reports whether to arm the Ctrl+U restart notice, and which
// binary to re-exec ("" meaning "work it out at restart time"). A daemon that
// reported an install record is authoritative — including when it says the
// replacement missed this process. Only when it reports nothing (an older
// daemon, or one that never installed anything) does the update-pending
// marker answer instead. Remote gateway backends are never offered: their
// images roll server-side and no local binary is involved.
func (b *backend) restartOffer() (bool, string) {
	if b == nil || b.remote {
		return false, ""
	}
	if b.terminalInstalled != nil {
		return terminalInstalledOffer(b.terminalInstalled, version, currentExecutable)
	}
	return updatePendingReady(), ""
}

// shouldAutoRestartOnReconnect reports whether a reconnected local daemon has
// restarted onto the newly installed version advertised in terminalInstalled.
// When both versions are known and differ, the old daemon is still draining
// or restarting, so auto-restart waits instead of re-execing prematurely.
func (b *backend) shouldAutoRestartOnReconnect() bool {
	if b == nil || b.remote || b.terminalInstalled == nil || !b.terminalInstalled.AutoRestart {
		return false
	}
	installedVer := normalizedVersion(b.terminalInstalled.TerminalVersion)
	daemonVer := normalizedVersion(b.serverVersion)
	if installedVer != "" && daemonVer != "" && daemonVer != installedVer {
		return false
	}
	return true
}

// installedTerminalPath names the binary this terminal is running from — the
// file the user's `brood` resolves to — with symlinks resolved so the daemon
// replaces the real executable rather than a link to it. Empty when the
// answer would be wrong to act on: source builds never self-update, and a
// remote gateway daemon must not touch a path that exists on this machine
// only.
func installedTerminalPath(self func() (string, error), packaged, remote bool) string {
	if !packaged || remote {
		return ""
	}
	return resolvedExecutablePath(self)
}

// updateRequestPayload builds the /update wire message. terminal_path is what
// keeps the PATH binary from going stale: the daemon otherwise only knows the
// executable that launched it, which a long-lived daemon may have captured
// from an earlier session at a location the user no longer runs.
func updateRequestPayload(channel string, self func() (string, error), packaged, remote, restartTerminals bool) map[string]any {
	request := map[string]any{
		"type":              "update",
		"channel":           channel,
		"restart_terminals": restartTerminals,
	}
	if path := installedTerminalPath(self, packaged, remote); path != "" {
		request["terminal_path"] = path
	}
	return request
}

// sendUpdate writes the raw update request. Unlike request(), the update
// message is a top-level protocol type ({"type":"update"}) rather than a
// request/response method, so there is no pending-id bookkeeping.
func (b *backend) sendUpdate(channel string, restartTerminals bool) error {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	payload := updateRequestPayload(channel, currentExecutable, packagedBuild, b.remote, restartTerminals)
	encoded, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	return b.writeEncoded(encoded)
}

func updateRequestCmd(backend *backend, channel string, restartTerminals bool) tea.Cmd {
	return func() tea.Msg {
		if err := backend.sendUpdate(channel, restartTerminals); err != nil {
			return protocolEnvelopeMsg{protocolMessage{sourceID: backend.connectionID, Type: "error", Error: err.Error()}}
		}
		return nil
	}
}

// updateStageLabel turns protocol stage tokens into status-bar phrasing.
func updateStageLabel(stage string) string {
	switch stage {
	case "check":
		return "checking for updates"
	case "download":
		return "downloading terminal"
	case "verify":
		return "verifying checksums"
	case "stage":
		return "staging binaries"
	case "drain":
		return "draining active runs"
	case "restart":
		return "restarting daemon"
	}
	return stage
}

func (m *model) onUpdateProgress(envelope protocolMessage) {
	m.updating = true
	status := "Updating · " + updateStageLabel(envelope.Stage)
	if envelope.Detail != "" {
		status += " · " + envelope.Detail
	}
	m.status = status
}

func (m *model) onUpdateFailed(envelope protocolMessage) {
	m.updating = false
	reason := envelope.Reason
	if reason == "" {
		reason = "unknown error"
	}
	m.status = "Update failed: " + reason
}

func (m *model) onUpdateCurrent(envelope protocolMessage) {
	m.updating = false
	m.updateAvailable = ""
	if envelope.Version != "" {
		m.status = "Already up to date (" + envelope.Version + ")"
	} else {
		m.status = "Already up to date"
	}
}

// onUpdateStaged is the last event before the server drains and exits with
// the supervised restart code. Latch updateRestarting so the imminent
// backend.exited error renders as an expected restart, not a hard failure.
func (m *model) onUpdateStaged(envelope protocolMessage) {
	m.updating = false
	m.updateAvailable = ""
	m.updateRestarting = true
	m.status = fmt.Sprintf("Update staged (server %s, terminal %s) — daemon restarting…", envelope.ServerVersion, envelope.TerminalVersion)
}

// onTerminalInstalled handles the daemon's announcement that it replaced
// terminal binaries on disk. An open session would otherwise only learn this
// by reconnecting, so the record is adopted onto the backend (where a later
// reconnect-time recompute reads it too) and the restart offer recomputed
// against this process's own executable. Packaged updates broadcast this
// event before the daemon drains and restarts, so auto-restart waits for the
// reconnect ready handshake once the new daemon is up.
func (m *model) onTerminalInstalled(envelope protocolMessage) {
	if envelope.TerminalInstalled == nil || m.backend == nil || m.backend.remote {
		return
	}
	m.backend.terminalInstalled = envelope.TerminalInstalled
	m.updateReady, m.updateRestartPath = m.backend.restartOffer()
}

// onTerminalRestart handles a dev-mode ephemeral broadcast telling peer local
// terminals to re-exec a freshly rebuilt binary without each running go build.
func (m *model) onTerminalRestart(envelope protocolMessage) {
	if m.backend == nil || m.backend.remote || !rebuildOnRestart || m.devUpdating {
		return
	}
	target, ok := validTerminalRestartTarget(envelope.Target, currentExecutable)
	if !ok {
		return
	}
	m.autoRestartTerminal = true
	m.autoRestartTarget = target
}

func canonicalDir(dir string) string {
	if dir == "" {
		return ""
	}
	cleaned := normalizeCheckoutDir(dir)
	if resolved, err := filepath.EvalSymlinks(cleaned); err == nil {
		return filepath.Clean(resolved)
	}
	return cleaned
}

// validTerminalRestartTarget ensures an ephemeral terminal_restart broadcast
// can only re-exec a verified non-symlink executable at exact
// stateDir()/terminal-dev or matching this terminal's own executable file.
func validTerminalRestartTarget(target string, self func() (string, error)) (string, bool) {
	if target == "" || !filepath.IsAbs(target) {
		return "", false
	}
	info, err := os.Lstat(target)
	if err != nil || !info.Mode().IsRegular() || info.Mode()&0o111 == 0 {
		return "", false
	}
	resolved, err := filepath.EvalSymlinks(target)
	if err != nil {
		return "", false
	}
	resolved = filepath.Clean(resolved)
	if !filepath.IsAbs(resolved) || !isExecutableFile(resolved) {
		return "", false
	}
	if state := canonicalDir(stateDir()); state != "" && resolved == filepath.Join(state, "terminal-dev") {
		return resolved, true
	}
	if own := resolvedExecutablePath(self); own != "" && sameTerminalFile(resolved, own) {
		return resolved, true
	}
	return "", false
}

const updateRestartingStatus = "Daemon restarting for update…"
const updateReadyNotice = "Restart to load the latest version"

// terminalRestartTarget carries the validated re-exec path from the TUI
// command out to main(), which execs only after bubbletea has restored the
// terminal (leaving altscreen/raw mode) so the new process starts clean.
var (
	terminalRestartMu     sync.Mutex
	terminalRestartTarget string
	terminalRestartAgent  string
)

func setTerminalRestartTarget(path string) {
	terminalRestartMu.Lock()
	defer terminalRestartMu.Unlock()
	terminalRestartTarget = path
}

func hasTerminalRestartTarget() bool {
	terminalRestartMu.Lock()
	defer terminalRestartMu.Unlock()
	return terminalRestartTarget != ""
}

func takeTerminalRestartTarget() string {
	terminalRestartMu.Lock()
	defer terminalRestartMu.Unlock()
	target := terminalRestartTarget
	terminalRestartTarget = ""
	return target
}

func setTerminalRestartAgent(agentID string) {
	terminalRestartMu.Lock()
	defer terminalRestartMu.Unlock()
	terminalRestartAgent = strings.TrimSpace(agentID)
}

func takeTerminalRestartAgent() string {
	terminalRestartMu.Lock()
	defer terminalRestartMu.Unlock()
	agentID := terminalRestartAgent
	terminalRestartAgent = ""
	return agentID
}

// terminalRestartArgs constructs argv for execTerminal: preserves existing
// flags (such as --inline and --local), strips any prior --agent / --agent=
// flag, and appends --agent <agentID> when a focused agent is active so every
// restarting terminal returns to its own focused conversation.
func terminalRestartArgs(target string, origArgs []string, agentID string) []string {
	args := make([]string, 0, len(origArgs)+3)
	args = append(args, target)
	for i := 0; i < len(origArgs); i++ {
		switch {
		case origArgs[i] == "--agent":
			if i+1 < len(origArgs) {
				i++
			}
		case strings.HasPrefix(origArgs[i], "--agent="):
			continue
		default:
			args = append(args, origArgs[i])
		}
	}
	if agentID = strings.TrimSpace(agentID); agentID != "" {
		args = append(args, "--agent", agentID)
	}
	return args
}

// currentExecutable and execLookPath are injectable so tests can simulate
// missing or deleted-inode fallbacks.
var (
	currentExecutable = os.Executable
	execLookPath      = exec.LookPath
)

// isExecutableFile reports whether path names an existing regular file with
// an execute bit set.
func isExecutableFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil {
		return false
	}
	return info.Mode().IsRegular() && info.Mode().Perm()&0o111 != 0
}

// supervisorExecutable picks a stable on-disk path for spawning the daemon
// supervisor. After a staged update atomically replaces the terminal binary,
// os.Executable() (via /proc/self/exe on Linux) can resolve to the deleted
// old inode; the pending marker's terminal_path names the freshly replaced
// on-disk binary, so prefer it whenever it is a valid absolute executable.
// Only a packaged release may hand its daemon supervisor to a staged binary;
// a source checkout keeps launching the Mix backend from its own executable.
const preferStagedSupervisor = packagedBuild

func supervisorExecutable(pending updatePending, hasPending bool, self func() (string, error)) (string, error) {
	return supervisorExecutableWithPreference(pending, hasPending, self, preferStagedSupervisor)
}

func supervisorExecutableWithPreference(pending updatePending, hasPending bool, self func() (string, error), preferStaged bool) (string, error) {
	if preferStaged && hasPending && filepath.IsAbs(pending.TerminalPath) && isExecutableFile(pending.TerminalPath) {
		return pending.TerminalPath, nil
	}
	return self()
}

// rebuildOnRestart selects the source-build restart flavor: recompile the
// terminal from the checkout so /restart-terminal always delivers the newest
// code. Packaged builds re-exec on-disk binaries only. A var so tests can
// exercise either path deterministically.
var rebuildOnRestart = !packagedBuild

var mixVersionPattern = regexp.MustCompile(`(?m)^\s*version:\s*"([^"\s]+)"`)

func normalizeCheckoutDir(dir string) string {
	cleaned := filepath.Clean(dir)
	if abs, err := filepath.Abs(cleaned); err == nil {
		return abs
	}
	return cleaned
}

func sanitizedGitEnv() []string {
	var env []string
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		switch key {
		case "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_CEILING_DIRECTORIES":
			continue
		default:
			env = append(env, entry)
		}
	}
	return env
}

// resolveDevBuildVersion returns the version string to stamp into a rebuilt
// dev terminal binary, preferring the checkout's current `git describe` tag
// (matching `Makefile`'s BROOD_VERSION) over the running binary's own stale
// version. Falls back to server/mix.exs, then to the running binary's version.
func resolveDevBuildVersion(clientDir string) string {
	clientDir = normalizeCheckoutDir(clientDir)
	repoRoot := filepath.Dir(clientDir)
	if v := gitCheckoutDevVersion(repoRoot); v != "" {
		return v
	}
	if v := mixCheckoutDevVersion(filepath.Join(repoRoot, "server", "mix.exs")); v != "" {
		return v
	}
	if version != "" && version != "dev" {
		return version
	}
	return ""
}

func gitCheckoutDevVersion(repoRoot string) string {
	if _, err := os.Stat(filepath.Join(repoRoot, ".git")); err != nil {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", "-C", repoRoot, "describe", "--tags", "--always")
	cmd.Env = sanitizedGitEnv()
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	desc := strings.TrimSpace(string(out))
	if desc == "" || strings.ContainsAny(desc, " \t\r\n\"'") {
		return ""
	}
	if !strings.HasSuffix(desc, "-dev") {
		desc += "-dev"
	}
	return desc
}

func mixCheckoutDevVersion(mixPath string) string {
	contents, err := os.ReadFile(mixPath)
	if err != nil {
		return ""
	}
	match := mixVersionPattern.FindSubmatch(contents)
	if len(match) < 2 {
		return ""
	}
	v := strings.TrimSpace(string(match[1]))
	if v == "" || strings.ContainsAny(v, " \t\r\n\"'") {
		return ""
	}
	if !strings.HasPrefix(v, "v") {
		v = "v" + v
	}
	if !strings.HasSuffix(v, "-dev") {
		v += "-dev"
	}
	return v
}

// buildTerminalArgs constructs the `go build` arguments for dev terminal
// rebuilds, stamping defaultServerDir and the checkout's current dev version
// so a rebuilt binary locates its Mix backend and reports the right version.
func buildTerminalArgs(clientDir, target string) []string {
	clientDir = normalizeCheckoutDir(clientDir)
	args := []string{"build"}
	var ldflags []string
	if buildVersion := resolveDevBuildVersion(clientDir); buildVersion != "" {
		ldflags = append(ldflags, "-X", "main.version="+buildVersion)
	}
	serverDir := filepath.Join(filepath.Dir(clientDir), "server")
	if info, err := os.Stat(filepath.Join(serverDir, "mix.exs")); err == nil && !info.IsDir() {
		ldflags = append(ldflags, "-X", "main.defaultServerDir="+serverDir)
	} else if defaultServerDir != "" {
		ldflags = append(ldflags, "-X", "main.defaultServerDir="+defaultServerDir)
	}
	if len(ldflags) > 0 {
		args = append(args, "-ldflags", strings.Join(ldflags, " "))
	}
	args = append(args, "-o", target, "./cmd/brood")
	return args
}

// buildTerminal compiles the dev terminal from clientDir into target.
// Injectable so tests avoid a real `go build`.
var buildTerminal = func(clientDir, target string) error {
	cmd := exec.Command("go", buildTerminalArgs(clientDir, target)...)
	cmd.Dir = clientDir
	if out, err := cmd.CombinedOutput(); err != nil {
		summary := strings.TrimSpace(string(out))
		if summary == "" {
			summary = err.Error()
		}
		if idx := strings.IndexByte(summary, '\n'); idx > 0 {
			summary = summary[:idx] + " …"
		}
		return fmt.Errorf("go build: %s", summary)
	}
	return nil
}

// findClientDir locates the Go client module for dev rebuilds, mirroring
// findServerDir: an explicit env override, checkout-relative guesses,
// stamped defaultServerDir, and the running executable's directory.
func findClientDir() (string, error) {
	if configured := os.Getenv("BROOD_CLIENT_DIR"); configured != "" {
		return normalizeCheckoutDir(configured), nil
	}
	var candidates []string
	if workingDir, err := os.Getwd(); err == nil && workingDir != "" {
		candidates = append(candidates,
			workingDir,
			filepath.Join(workingDir, "client"),
			filepath.Join(workingDir, "..", "client"),
		)
	}
	if defaultServerDir != "" {
		candidates = append(candidates, filepath.Join(filepath.Dir(defaultServerDir), "client"))
	}
	if exe, err := currentExecutable(); err == nil && exe != "" {
		exe = strings.TrimSuffix(exe, " (deleted)")
		if resolved, err := filepath.EvalSymlinks(exe); err == nil {
			exe = resolved
		}
		exeDir := filepath.Dir(exe)
		candidates = append(candidates, exeDir, filepath.Join(exeDir, "client"))
	}
	for _, candidate := range candidates {
		if info, err := os.Stat(filepath.Join(candidate, "cmd", "brood", "main.go")); err == nil && !info.IsDir() {
			return normalizeCheckoutDir(candidate), nil
		}
	}
	return "", fmt.Errorf("could not find client/cmd/brood; set BROOD_CLIENT_DIR")
}

// terminalRebuiltMsg reports the async dev rebuild started by /restart-terminal.
type terminalRebuiltMsg struct {
	target    string
	warning   string
	err       error
	devUpdate bool
}

var (
	devUpdateBroadcastTimeout = 5 * time.Second
	removeUpdatePending       = os.Remove
)

type devUpdateBroadcastFailedMsg struct {
	id     int
	target string
	err    error
}

type devUpdateBroadcastTimeoutMsg struct {
	id int
}

type devUpdateDaemonRestartedMsg struct {
	target  string
	warning string
	err     error
}

func appendDevUpdateWarning(existing, extra string) string {
	extra = strings.TrimSpace(extra)
	if extra == "" {
		return existing
	}
	if existing == "" {
		return extra
	}
	return existing + "; " + extra
}

const staleStagingMaxAge = 5 * time.Minute

var (
	restartWarningMu sync.Mutex
	restartWarning   string
)

func setTerminalRestartWarning(warning string) {
	restartWarningMu.Lock()
	restartWarning = warning
	restartWarningMu.Unlock()
}

func takeTerminalRestartWarning() string {
	restartWarningMu.Lock()
	warning := restartWarning
	restartWarning = ""
	restartWarningMu.Unlock()
	return warning
}

// pruneStaleStagingEntries removes leftover temporary staging files or
// directories older than maxAge (for example from an interrupted Ctrl+U
// rebuild) while leaving active concurrent rebuilds untouched.
func pruneStaleStagingEntries(dir, prefix string, maxAge time.Duration, now time.Time) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	cutoff := now.Add(-maxAge)
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), prefix) {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			continue
		}
		if info.ModTime().Before(cutoff) {
			_ = os.RemoveAll(filepath.Join(dir, entry.Name()))
		}
	}
}

// atomicCopyExecutable writes a copy of src to dst via a same-directory temp
// file and rename, so concurrent executions of dst never see a truncated file
// or fail with ETXTBSY.
func atomicCopyExecutable(src, dst string, mode os.FileMode) error {
	dir := filepath.Dir(dst)
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(dst)+"-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)

	in, err := os.Open(src)
	if err != nil {
		tmp.Close()
		return err
	}
	_, copyErr := io.Copy(tmp, in)
	closeInErr := in.Close()
	chmodErr := tmp.Chmod(mode)
	closeOutErr := tmp.Close()
	if copyErr != nil || closeInErr != nil || chmodErr != nil || closeOutErr != nil {
		return fmt.Errorf("copy %s -> %s: %v %v %v %v", src, dst, copyErr, closeInErr, chmodErr, closeOutErr)
	}
	return os.Rename(tmpPath, dst)
}

// syncInstalledDevBinary refreshes client/brood (typically symlinked from
// ~/.local/bin/brood by `make install-dev`) when it already exists as a
// regular file, so subsequent shells launch the freshly rebuilt terminal.
func syncInstalledDevBinary(clientDir, builtTarget string) (bool, error) {
	installed := filepath.Join(clientDir, "brood")
	info, err := os.Lstat(installed)
	if err != nil {
		if os.IsNotExist(err) {
			return false, nil
		}
		return false, err
	}
	if !info.Mode().IsRegular() {
		return false, nil
	}
	pruneStaleStagingEntries(clientDir, ".brood-", staleStagingMaxAge, time.Now())
	mode := info.Mode().Perm()
	if mode&0o111 == 0 {
		mode = 0o755
	}
	if err := atomicCopyExecutable(builtTarget, installed, mode); err != nil {
		return false, err
	}
	return true, nil
}

// shouldRefreshDurableDevHelper prevents a feature-branch worktree rebuild
// from overwriting the shared stateDir/bin/brood-dev daemon helper unless
// this checkout owns the installed client/brood or matches defaultServerDir.
func canonicalCheckoutDir(dir string) string {
	norm := normalizeCheckoutDir(dir)
	if resolved, err := filepath.EvalSymlinks(norm); err == nil {
		return filepath.Clean(resolved)
	}
	return norm
}

func shouldRefreshDurableDevHelper(clientDir string, syncedInstalled bool) bool {
	if syncedInstalled {
		return true
	}
	if defaultServerDir == "" {
		return false
	}
	primaryClient := canonicalCheckoutDir(filepath.Join(filepath.Dir(normalizeCheckoutDir(defaultServerDir)), "client"))
	return canonicalCheckoutDir(clientDir) == primaryClient
}

// rebuildTerminalCmd compiles the checkout into a stable state-dir path off
// the UI loop; the freshly built binary becomes the re-exec target. Builds go
// through a private temp directory and atomic rename to avoid ETXTBSY when
// rebuilding over a running terminal-dev, clean up stale staging remnants, and
// refresh installed dev binaries so new shells and daemon helpers stay in sync.
func rebuildTerminalCmd(clientDir string) tea.Cmd {
	return rebuildTerminalCmdWithMode(clientDir, false)
}

func rebuildTerminalForDevUpdateCmd(clientDir string) tea.Cmd {
	return rebuildTerminalCmdWithMode(clientDir, true)
}

func rebuildTerminalCmdWithMode(clientDir string, devUpdate bool) tea.Cmd {
	return func() tea.Msg {
		clientDir = normalizeCheckoutDir(clientDir)
		state := stateDir()
		if err := os.MkdirAll(state, 0o700); err != nil {
			return terminalRebuiltMsg{err: fmt.Errorf("create state dir: %w", err), devUpdate: devUpdate}
		}
		pruneStaleStagingEntries(state, ".terminal-dev-", staleStagingMaxAge, time.Now())
		tmpDir, err := os.MkdirTemp(state, ".terminal-dev-*")
		if err != nil {
			return terminalRebuiltMsg{err: fmt.Errorf("stage rebuild dir: %w", err), devUpdate: devUpdate}
		}
		defer os.RemoveAll(tmpDir)

		tmpTarget := filepath.Join(tmpDir, "terminal-dev")
		if err := buildTerminal(clientDir, tmpTarget); err != nil {
			return terminalRebuiltMsg{err: err, devUpdate: devUpdate}
		}
		if !isExecutableFile(tmpTarget) {
			return terminalRebuiltMsg{err: fmt.Errorf("built binary %s is not executable", tmpTarget), devUpdate: devUpdate}
		}
		target := filepath.Join(state, "terminal-dev")
		if err := os.Rename(tmpTarget, target); err != nil {
			return terminalRebuiltMsg{err: fmt.Errorf("install rebuilt terminal: %w", err), devUpdate: devUpdate}
		}
		var warnings []string
		synced, err := syncInstalledDevBinary(clientDir, target)
		if err != nil {
			warnings = append(warnings, fmt.Sprintf("could not refresh %s: %v", filepath.Join(clientDir, "brood"), err))
		}
		if shouldRefreshDurableDevHelper(clientDir, synced) {
			if _, err := durableClientExecutable(target); err != nil {
				warnings = append(warnings, fmt.Sprintf("could not refresh dev helper: %v", err))
			}
		}
		return terminalRebuiltMsg{
			target:    target,
			warning:   strings.Join(warnings, "; "),
			devUpdate: devUpdate,
		}
	}
}

func devUpdateBroadcastCmd(b *backend, target string, id int) tea.Cmd {
	return func() tea.Msg {
		if err := b.request("daemon.restart_terminals", map[string]any{"target": target}); err != nil {
			return devUpdateBroadcastFailedMsg{id: id, target: target, err: err}
		}
		return nil
	}
}

func devUpdateBroadcastTimeoutCmd(id int, timeout time.Duration) tea.Cmd {
	return tea.Tick(timeout, func(time.Time) tea.Msg {
		return devUpdateBroadcastTimeoutMsg{id: id}
	})
}

func devUpdateRestartDaemonCmd(target, warning string) tea.Cmd {
	return func() tea.Msg {
		restarted, err := restartDaemonBackend()
		if restarted != nil {
			restarted.Close()
		}
		return devUpdateDaemonRestartedMsg{
			target:  target,
			warning: warning,
			err:     err,
		}
	}
}

// handleTerminalRebuilt finishes the dev restart (or advances dev /update):
// a successful build stages the fresh binary and quits into main's exec (or
// notifies peer terminals and restarts the local daemon first for /update);
// a failed build keeps the session alive and surfaces the compile error.
func (m model) handleTerminalRebuilt(msg terminalRebuiltMsg) (model, tea.Cmd) {
	if msg.err != nil {
		m.updating = false
		m.devUpdating = false
		m.devUpdateTarget = ""
		m.devUpdateWarning = ""
		m.devUpdateBroadcastID = 0
		m.devUpdateNeedsDaemonRestart = false
		m.devUpdateDaemonRestarting = false
		m.status = "Rebuild failed: " + msg.err.Error()
		return m, nil
	}
	if msg.devUpdate && m.devUpdating {
		m.devUpdateTarget = msg.target
		m.devUpdateWarning = msg.warning
		m.status = "Restarting terminals and daemon…"
		if m.backend != nil && !m.backend.remote && !m.backendStopped {
			m.devUpdateBroadcastSeq++
			broadcastID := m.devUpdateBroadcastSeq
			m.devUpdateBroadcastID = broadcastID
			return m, tea.Batch(
				devUpdateBroadcastCmd(m.backend, msg.target, broadcastID),
				devUpdateBroadcastTimeoutCmd(broadcastID, devUpdateBroadcastTimeout),
			)
		}
		m.devUpdateDaemonRestarting = true
		m.updateRestarting = true
		return m, devUpdateRestartDaemonCmd(msg.target, msg.warning)
	}
	setTerminalRestartTarget(msg.target)
	setTerminalRestartAgent(m.activeAgentID)
	setTerminalRestartWarning(msg.warning)
	if msg.warning != "" {
		m.status = "Restarting terminal… (" + msg.warning + ")"
	} else {
		m.status = "Restarting terminal…"
	}
	return m, tea.Quit
}

func (m model) handleDevUpdateDaemonRestarted(msg devUpdateDaemonRestartedMsg) (model, tea.Cmd) {
	m.updating = false
	m.devUpdating = false
	m.devUpdateDaemonRestarting = false
	m.devUpdateNeedsDaemonRestart = false
	m.updateRestarting = false
	m.devUpdateTarget = ""
	m.devUpdateWarning = ""
	m.devUpdateBroadcastID = 0
	if msg.err != nil {
		m.status = "Daemon restart failed: " + msg.err.Error()
		if m.backendStopped {
			delay := reconnectBackoff(m.reconnectAttempts)
			return m, reconnectDaemonCmd(m.backend, delay, true, m.nextConnectionGen())
		}
		return m, nil
	}
	setTerminalRestartTarget(msg.target)
	setTerminalRestartAgent(m.activeAgentID)
	setTerminalRestartWarning(msg.warning)
	if msg.warning != "" {
		m.status = "Restarting terminal… (" + msg.warning + ")"
	} else {
		m.status = "Restarting terminal…"
	}
	return m, tea.Quit
}

// restartTerminal implements /restart-terminal (and its Ctrl+U shortcut).
// Source builds recompile the checkout first so the restart actually picks up
// new code; when the checkout cannot be found (or in packaged builds) it
// re-execs the on-disk terminal binary, preferring the path staged in
// update-pending.json and falling back to this process's own executable.
// The pending file is deleted only once a valid exec target is confirmed;
// on failure it is kept so the update notice survives.
func (m model) restartTerminal() (model, tea.Cmd) {
	if rebuildOnRestart {
		if clientDir, err := findClientDir(); err == nil {
			m.status = "Rebuilding terminal…"
			return m, rebuildTerminalCmd(clientDir)
		}
	}
	pending, hasPending := loadUpdatePending()
	target := ""
	// The daemon named the very path it replaced, and this process matched it
	// as its own: re-exec that name rather than os.Executable, which after the
	// rename can still resolve to the unlinked old inode.
	if isExecutableFile(m.updateRestartPath) {
		target = m.updateRestartPath
	}
	if target == "" && hasPending && isExecutableFile(pending.TerminalPath) {
		target = pending.TerminalPath
	}
	if target == "" {
		if self, err := currentExecutable(); err == nil && self != "" {
			trimmed := strings.TrimSuffix(self, " (deleted)")
			if isExecutableFile(trimmed) {
				target = trimmed
			}
		}
	}
	if target == "" && len(os.Args) > 0 && os.Args[0] != "" {
		if lookedUp, err := execLookPath(os.Args[0]); err == nil && isExecutableFile(lookedUp) {
			target = lookedUp
		}
	}
	if target == "" {
		m.status = "Restart failed: no executable terminal binary found — update kept pending"
		return m, nil
	}
	if hasPending {
		if err := removeUpdatePending(updatePendingPath()); err != nil && !os.IsNotExist(err) {
			m.status = "Restart failed: " + err.Error()
			return m, nil
		}
	}
	m.updateReady = false
	m.updateRestartPath = ""
	setTerminalRestartTarget(target)
	setTerminalRestartAgent(m.activeAgentID)
	m.status = "Restarting terminal…"
	return m, tea.Quit
}

// restartTerminalTo re-execs directly into a pre-validated binary (used by
// dev peer terminals receiving a terminal_restart broadcast so they do not
// redundantly run go build) while preserving this terminal's focused agent.
func (m model) restartTerminalTo(target string) (model, tea.Cmd) {
	if !isExecutableFile(target) {
		m.status = "Restart failed: target terminal binary is not executable"
		return m, nil
	}
	m.updateReady = false
	m.updateRestartPath = ""
	setTerminalRestartTarget(target)
	setTerminalRestartAgent(m.activeAgentID)
	setTerminalRestartWarning("")
	m.status = "Restarting terminal…"
	return m, tea.Quit
}

// runUpdateCLI is `brood update`: it drives the latest packaged release
// through the same daemon protocol as in-app /update, printing progress on
// stdout, and then finishes the update — the daemon restarts itself and this
// command installs the terminal binary before it exits, so there is no second
// step for a user who is not sitting in a session.
func runUpdateCLI(b *backend) int {
	return runUpdateCLIWith(b, packagedBuild, b != nil && b.remote, finishTerminalInstall)
}

// runUpdateCLIWith is runUpdateCLI with the build flavor and the install step
// injected, so the completion path is exercisable from a source-build test.
func runUpdateCLIWith(b *backend, packaged, remote bool, install func() (updateInstall, error)) int {
	if !packaged {
		fmt.Fprintln(os.Stderr, "brood update: source builds do not self-update; pull from git and rebuild")
		return 1
	}
	if remote {
		fmt.Fprintln(os.Stderr, "brood update: remote gateway hosts manage image rolls; not available here")
		return 1
	}
	fmt.Println("Checking for updates…")
	if err := b.sendUpdate("latest", false); err != nil {
		fmt.Fprintln(os.Stderr, "brood update:", err)
		return 1
	}
	deadline := time.NewTimer(10 * time.Minute)
	defer deadline.Stop()
	for {
		select {
		case <-deadline.C:
			fmt.Fprintln(os.Stderr, "brood update: timed out waiting for the daemon")
			return 1
		case msg, ok := <-b.messages:
			if !ok {
				fmt.Fprintln(os.Stderr, "brood update: daemon connection closed")
				return 1
			}
			if msg.Type == "error" && msg.Error != "" {
				fmt.Fprintln(os.Stderr, "brood update:", msg.Error)
				return 1
			}
			if msg.Type != "event" {
				continue
			}
			switch msg.Event {
			case "update_progress":
				line := updateStageLabel(msg.Stage)
				if msg.Detail != "" {
					line += " · " + msg.Detail
				}
				fmt.Println(line)
			case "update_current":
				if msg.Version != "" {
					fmt.Println("Already up to date (" + msg.Version + ")")
				} else {
					fmt.Println("Already up to date")
				}
				return 0
			case "update_failed":
				reason := msg.Reason
				if reason == "" {
					reason = "unknown error"
				}
				fmt.Fprintln(os.Stderr, "Update failed:", reason)
				return 1
			case "update_staged":
				// The daemon is restarting itself from here; this process owns
				// no session, so it finishes the terminal half in place rather
				// than leaving the user a second step.
				fmt.Printf("Staged server %s, terminal %s — installing terminal binary…\n", msg.ServerVersion, msg.TerminalVersion)
				installed, err := install()
				if err != nil {
					fmt.Fprintln(os.Stderr, "brood update:", err)
					fmt.Fprintln(os.Stderr, "brood update: the terminal binary was left as it was; re-run `brood update` to retry")
					return 1
				}
				if installed.warning != "" {
					fmt.Fprintln(os.Stderr, "brood update:", installed.warning)
				}
				fmt.Printf("Updated to %s (%s); daemon restarting.\n", installed.version, installed.path)
				return 0
			}
		}
	}
}

// --- `brood update` completion -------------------------------------------
//
// The daemon replaces every terminal binary it can name and restarts itself,
// then leaves update-pending.json behind so a *running* session knows its own
// process is stale and can re-exec it (Ctrl+U). A one-shot `brood update`
// owns no session: it must finish the job here — confirm the binary the
// user's `brood` resolves to really is the new one, install it if the daemon
// could not name it, and consume the marker so nothing later asks the user to
// press anything.

// updateInstall reports what actually landed on disk, not what the daemon
// said it staged.
type updateInstall struct {
	version string
	path    string
	warning string
}

// terminalBinaryVersion asks a terminal binary to name itself. `brood
// --version` prints the stamped version before any backend is started, so it
// answers even while the daemon is mid-restart. Injectable for tests.
var terminalBinaryVersion = func(path string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, path, "--version").Output()
	if err != nil {
		return "", fmt.Errorf("%s --version failed: %w", path, err)
	}
	reported := strings.TrimSpace(string(out))
	if idx := strings.IndexByte(reported, '\n'); idx >= 0 {
		reported = strings.TrimSpace(reported[:idx])
	}
	if reported == "" {
		return "", fmt.Errorf("%s --version printed nothing", path)
	}
	return reported, nil
}

// replaceTerminalBinary copies source over target through a temp file in the
// target's own directory (same filesystem, so the rename is atomic) and
// refuses to commit unless the copy is executable and reports wantVersion.
// A failure removes the temp file and leaves target untouched: the user is
// never left without a working binary. Renaming over the running executable
// is safe — the running process keeps its old inode.
func replaceTerminalBinary(target, source, wantVersion string) error {
	contents, err := os.ReadFile(source)
	if err != nil {
		return err
	}
	mode := os.FileMode(0o755)
	if info, err := os.Stat(target); err == nil {
		mode = info.Mode().Perm() | 0o700
	}
	temp := fmt.Sprintf("%s.update-%d", target, os.Getpid())
	if err := os.WriteFile(temp, contents, mode); err != nil {
		return err
	}
	if err := os.Chmod(temp, mode); err != nil {
		os.Remove(temp)
		return err
	}
	if !isExecutableFile(temp) {
		os.Remove(temp)
		return fmt.Errorf("staged binary copied to %s is not executable", temp)
	}
	got, err := terminalBinaryVersion(temp)
	if err != nil {
		os.Remove(temp)
		return err
	}
	if wantVersion != "" && got != wantVersion {
		os.Remove(temp)
		return fmt.Errorf("staged binary reports %s, expected %s", got, wantVersion)
	}
	if err := os.Rename(temp, target); err != nil {
		os.Remove(temp)
		return err
	}
	return nil
}

// installStagedTerminal finishes a staged update for a caller that owns no
// session. It fails closed: any doubt about the staged bytes aborts before
// the rename, and the pending marker is consumed only once the installed
// binary has been re-read and confirmed.
func installStagedTerminal(pending updatePending, hasPending bool, installed string) (updateInstall, error) {
	if !hasPending {
		return updateInstall{}, fmt.Errorf("the daemon staged an update but left no pending marker at %s", updatePendingPath())
	}
	staged := pending.TerminalPath
	if !filepath.IsAbs(staged) || !isExecutableFile(staged) {
		return updateInstall{}, fmt.Errorf("staged terminal binary missing or not executable at %q", staged)
	}
	stagedVersion, err := terminalBinaryVersion(staged)
	if err != nil {
		return updateInstall{}, err
	}
	if pending.TerminalVersion != "" && stagedVersion != pending.TerminalVersion {
		return updateInstall{}, fmt.Errorf("staged binary reports %s but the daemon staged %s", stagedVersion, pending.TerminalVersion)
	}
	// With no resolvable installed path the daemon's own target is the only
	// binary anyone can name, and it is already in place.
	if installed == "" {
		installed = staged
	}
	if !sameTerminalFile(installed, staged) {
		if err := replaceTerminalBinary(installed, staged, stagedVersion); err != nil {
			return updateInstall{}, fmt.Errorf("could not install %s over %s: %w", staged, installed, err)
		}
	}
	installedVersion, err := terminalBinaryVersion(installed)
	if err != nil {
		return updateInstall{}, err
	}
	if installedVersion != stagedVersion {
		return updateInstall{}, fmt.Errorf("%s reports %s after install, expected %s", installed, installedVersion, stagedVersion)
	}
	result := updateInstall{version: installedVersion, path: installed}
	if err := os.Remove(updatePendingPath()); err != nil && !os.IsNotExist(err) {
		result.warning = "could not clear " + updatePendingPath() + ": " + err.Error()
	}
	return result, nil
}

// sameTerminalFile reports whether two paths name the same file on disk, so a
// binary the daemon already replaced is not needlessly rewritten.
func sameTerminalFile(left, right string) bool {
	leftInfo, err := os.Stat(left)
	if err != nil {
		return false
	}
	rightInfo, err := os.Stat(right)
	if err != nil {
		return false
	}
	return os.SameFile(leftInfo, rightInfo)
}

// finishTerminalInstall wires installStagedTerminal to live process state.
func finishTerminalInstall() (updateInstall, error) {
	pending, hasPending := loadUpdatePending()
	return installStagedTerminal(pending, hasPending, installedTerminalPath(currentExecutable, packagedBuild, false))
}
