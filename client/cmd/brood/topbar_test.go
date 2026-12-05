package main

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/lipgloss"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestRenderTopBarIsAlwaysSingleRow(t *testing.T) {
	for _, width := range []int{20, 40, 80, 200} {
		d := topBarData{width: width, agentName: "a-very-long-agent-name-that-overflows"}
		out := renderTopBar(d)
		if got := lipgloss.Height(out); got != 1 {
			t.Fatalf("width %d: top bar height = %d, want 1", width, got)
		}
	}
}

func TestTopBarShowsAgentNameAndToastNotRuntimeDetails(t *testing.T) {
	m := testModel()
	m.width = 80
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.agents = []agentSummary{{ID: "agent-1", Name: "backend", Status: "idle"}}
	m.model, m.contextLimit, m.inputTokens, m.effort = "gpt-test", 200_000, 25_000, "high"
	m.status = "Copied 12 characters"
	m.statusChangedAt = time.Now()

	d := m.topBarData()
	if d.brand != "Brood Agent" || d.agentName != "backend" {
		t.Fatalf("brand/agent = %q/%q", d.brand, d.agentName)
	}
	if !strings.HasPrefix(d.details(), "gpt-test · 25k / 200k") {
		t.Fatalf("details = %q", d.details())
	}
	plain := xansi.Strip(renderTopBar(d))
	if !strings.HasPrefix(plain, "Brood Agent") {
		t.Fatalf("rendered top bar = %q", plain)
	}
	if !strings.Contains(plain, "backend") || strings.Contains(plain, "idle") || strings.Contains(plain, "working") {
		t.Fatalf("top bar should show static agent name without live status: %q", plain)
	}
	if strings.Contains(plain, "gpt-test") {
		t.Fatalf("top bar should not carry runtime details: %q", plain)
	}
	if strings.Contains(plain, "Copied 12 characters") {
		t.Fatalf("top bar must not carry toasts: %q", plain)
	}
}

func TestFormatContextUsageIncludesUsedAndLimit(t *testing.T) {
	if got := formatContextUsage(25_000, 200_000); got != "25k / 200k" {
		t.Fatalf("got %q", got)
	}
	if got := formatContextPercent(25_000, 200_000); got != "12.5%" {
		t.Fatalf("percent = %q", got)
	}
	if got := formatContextUsage(0, 0); got != "context unknown" {
		t.Fatalf("unknown = %q", got)
	}
	if got := formatContextPercent(0, 0); got != "" {
		t.Fatalf("unknown percent = %q", got)
	}
}

func TestTopBarFallsBackToBrandAndBlanksStaleDetails(t *testing.T) {
	m := testModel()
	m.width = 80
	m.model = "gpt-test"
	if d := m.topBarData(); d.brand != "Brood Agent" || d.agentName != "" || d.details() != "" {
		t.Fatalf("empty-conversation top bar = %+v", d)
	}

	m.activeAgentID = "agent-1"
	if d := m.topBarData(); d.agentName != "agent-1" || d.details() != "" {
		t.Fatalf("pre-retrieve top bar = %+v", d)
	}

	m.displayedAgentID = "agent-1"
	m.backendStopped = true
	if d := m.topBarData(); d.details() != "" || d.agentStatus != "" {
		t.Fatalf("disconnected top bar leaked runtime details: %+v", d)
	}
}

func TestStatusDetailsDropSegmentsInPriorityOrder(t *testing.T) {
	d := topBarData{agentName: "backend", model: "gpt-test", context: "25k / 200k", effort: "high", fast: true}
	full := "gpt-test · 25k / 200k · high · fast"
	got := []string{}
	for _, variant := range d.detailVariants() {
		got = append(got, strings.Join(variant, " · "))
	}
	want := []string{
		full,
		"gpt-test · 25k / 200k · fast",
		"gpt-test · 25k / 200k",
		"gpt-test",
		"",
	}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("variants = %#v, want %#v", got, want)
	}
}

func TestFooterCarriesProviderAndTokenUsage(t *testing.T) {
	m := testModel()
	m.width = 80
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.provider, m.model = "xai", "grok-4.6"
	m.contextLimit, m.inputTokens, m.effort = 500_000, 50_000, "high"

	d := m.topBarData()
	if d.model != "xai/grok-4.6" {
		t.Fatalf("status model = %q, want xai/grok-4.6", d.model)
	}
	if !strings.Contains(d.details(), "50k / 500k") {
		t.Fatalf("details omitted used tokens: %q", d.details())
	}
	plain := xansi.Strip(renderTopBar(d))
	if strings.Contains(plain, "xai/grok-4.6") {
		t.Fatalf("provider leaked onto the top bar: %q", plain)
	}
	m.width = 120
	footer := xansi.Strip(renderFooter(m.footerData(time.Now())))
	if strings.Contains(footer, "xai/grok-4.6") {
		t.Fatalf("provider/model belong on the composer box, not the footer: %q", footer)
	}
	if !strings.Contains(footer, "50k / 500k") {
		t.Fatalf("footer status missing token usage: %q", footer)
	}
	if strings.Contains(footer, "high") {
		t.Fatalf("effort belongs on the composer box, not the footer: %q", footer)
	}
	box := xansi.Strip(m.renderComposerBox())
	if !strings.Contains(box, "xai · grok-4.6 · high") {
		t.Fatalf("composer box missing provider/model/effort: %q", box)
	}
}

func TestContextBarOrdersFastThenTokens(t *testing.T) {
	if got, want := (topBarData{context: "25k / 200k", contextPercent: "12.5%", effort: "high", fast: true}).contextBarStatus(), "fast · 12.5% · 25k / 200k"; got != want {
		t.Fatalf("contextBarStatus = %q, want %q", got, want)
	}
	if got, want := (topBarData{context: "25k / 200k", contextPercent: "12.5%", effort: "high"}).contextBarStatus(), "12.5% · 25k / 200k"; got != want {
		t.Fatalf("tokens-only = %q, want %q", got, want)
	}

	m := testModel()
	m.width = 120
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.contextLimit, m.inputTokens, m.effort = 200_000, 25_000, "high"
	m.fastMode = true
	footer := xansi.Strip(renderFooter(m.footerData(time.Now())))
	if !strings.Contains(footer, "fast · 12.5% · 25k / 200k") {
		t.Fatalf("footer context bar = %q, want fast · percent · tokens", footer)
	}
	if strings.Contains(footer, "high") {
		t.Fatalf("effort leaked onto the footer: %q", footer)
	}
	box := xansi.Strip(m.renderComposerBox())
	if !strings.Contains(box, "high") {
		t.Fatalf("composer box missing effort: %q", box)
	}
}

func TestTopBarPadsNameAndShowsWorkingCount(t *testing.T) {
	d := topBarData{
		width: 80, brand: "Brood Agent", agentName: "backend",
		agentStatus: "working", runningAgents: 2, spinner: "⠋",
	}
	plain := xansi.Strip(renderTopBar(d))
	if !strings.HasPrefix(plain, "Brood Agent") {
		t.Fatalf("top bar = %q, want Brood Agent branding on the left", plain)
	}
	if !strings.Contains(plain, "backend") || strings.Contains(plain, "working") {
		t.Fatalf("top bar = %q, want static agent name without working status", plain)
	}
	if got := lipgloss.Width(renderTopBar(d)); got != 80 {
		t.Fatalf("top bar width = %d, want 80", got)
	}

	idle := xansi.Strip(renderTopBar(topBarData{width: 80, brand: "Brood Agent", agentName: "backend", agentStatus: "idle"}))
	if strings.Contains(idle, "working") {
		t.Fatalf("idle top bar advertised working agents: %q", idle)
	}
	if !strings.HasPrefix(idle, "Brood Agent") || !strings.Contains(idle, "backend") {
		t.Fatalf("idle top bar = %q", idle)
	}
}

func TestTopBarDataCountsRunningAgentsWhenBackendIsUp(t *testing.T) {
	m := testModel()
	m.width = 80
	m.spinnerFrame = 2
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "backend", Status: "running"},
		{ID: "agent-2", Status: "running"},
		{ID: "agent-3", Status: "idle"},
	}

	d := m.topBarData()
	if d.brand != "Brood Agent" || d.agentName != "backend" || d.runningAgents != 2 || d.agentStatus != "working" {
		t.Fatalf("topBarData = %+v, want branded bar with backend working and 2 working", d)
	}
	plain := xansi.Strip(renderTopBar(d))
	if !strings.HasPrefix(plain, "Brood Agent") {
		t.Fatalf("rendered top bar = %q, want brand on the left", plain)
	}
	if !strings.Contains(plain, "backend") || strings.Contains(plain, "working") {
		t.Fatalf("rendered top bar = %q, want static agent name without working status", plain)
	}

	m.backendStopped = true
	stopped := m.topBarData()
	if stopped.runningAgents != 0 {
		t.Fatalf("disconnected top bar kept a running count: %+v", stopped)
	}
}

func TestTopBarPrefersTheActiveAgentWorktreeBranch(t *testing.T) {
	m := testModel()
	m.width = 80
	m.workingDir = "/home/you/proj"
	m.gitBranch = "main"
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "isolated", Status: "idle", WorkRoot: "/tmp/wt", GitBranch: "feat/isolated"},
	}

	d := m.topBarData()
	if d.gitBranch != "feat/isolated" {
		t.Fatalf("topBarData.gitBranch = %q, want the attached worktree branch", d.gitBranch)
	}

	m.agents[0].GitBranch = ""
	d = m.topBarData()
	if d.gitBranch != "" {
		t.Fatalf("topBarData.gitBranch = %q, want empty when work_root is set but git_branch is omitted", d.gitBranch)
	}

	m.agents[0].WorkRoot = ""
	d = m.topBarData()
	if d.gitBranch != "main" {
		t.Fatalf("topBarData.gitBranch = %q, want the launch checkout when unattached", d.gitBranch)
	}
}

func TestTopBarAppliesAgentsUpdatedGitBranch(t *testing.T) {
	m := testModel()
	m.workingDir = "/home/you/proj"
	m.gitBranch = "main"
	m.gitBranchDir = m.workingDir
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"

	raw := []byte(`{"type":"event","event":"agents.updated","agents":[{"id":"agent-1","name":"isolated","status":"idle","work_root":"/tmp/wt","git_branch":"feat/socket-probe"}]}`)
	var envelope protocolMessage
	if err := json.Unmarshal(raw, &envelope); err != nil {
		t.Fatalf("unmarshal agents.updated: %v", err)
	}
	m.applyProtocol(envelope)
	if got := m.topBarData().gitBranch; got != "feat/socket-probe" {
		t.Fatalf("topBarData.gitBranch = %q, want feat/socket-probe from agents.updated", got)
	}

	raw = []byte(`{"type":"event","event":"agents.updated","agents":[{"id":"agent-1","name":"isolated","status":"idle","work_root":"/tmp/wt"}]}`)
	var omitted protocolMessage
	if err := json.Unmarshal(raw, &omitted); err != nil {
		t.Fatalf("unmarshal omitted git_branch: %v", err)
	}
	m.applyProtocol(omitted)
	if got := m.topBarData().gitBranch; got != "" {
		t.Fatalf("topBarData.gitBranch = %q, work_root without git_branch must not keep the launch branch", got)
	}
}

func TestTopBarRefreshPicksUpInPlaceCheckout(t *testing.T) {
	repo := initTempGitRepo(t, "main")
	m := testModel()
	m.workingDir = "/home/you/proj"
	m.gitBranch = "main"
	m.gitBranchDir = m.workingDir
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "isolated", Status: "idle", WorkRoot: repo, GitBranch: "main"},
	}

	if got := m.topBarData().gitBranch; got != "main" {
		t.Fatalf("before checkout topBarData.gitBranch = %q, want main", got)
	}

	runGit(t, repo, "checkout", "-b", "feat/renamed-in-place")
	updated, cmd := m.Update(gitBranchResultMsg{dir: repo, branch: detectGitBranch(repo)})
	if cmd == nil {
		t.Fatal("git branch result should re-arm asynchronous polling")
	}
	got := updated.(model)
	if branch := got.topBarData().gitBranch; branch != "feat/renamed-in-place" {
		t.Fatalf("after in-place checkout topBarData.gitBranch = %q, want feat/renamed-in-place", branch)
	}

	got.activeAgentID = ""
	got.workingDir = t.TempDir()
	stale, cmd := got.Update(gitBranchResultMsg{dir: repo, branch: "stale"})
	if cmd == nil {
		t.Fatal("stale result should re-arm polling for the current directory")
	}
	if branch := stale.(model).gitBranch; branch == "stale" {
		t.Fatal("stale branch result overwrote the current source directory")
	}
}

func initTempGitRepo(t *testing.T, branch string) string {
	t.Helper()
	dir := t.TempDir()
	runGit(t, dir, "init", "-b", branch)
	runGit(t, dir, "config", "user.email", "brood@example.com")
	runGit(t, dir, "config", "user.name", "Brood Test")
	if err := os.WriteFile(filepath.Join(dir, "README"), []byte("ok\n"), 0o644); err != nil {
		t.Fatalf("write repo file: %v", err)
	}
	runGit(t, dir, "add", "README")
	runGit(t, dir, "commit", "-m", "init")
	return dir
}

func runGit(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, out)
	}
}

func TestTopBarShowsBrandCwdBranchAndAgentOnTheRight(t *testing.T) {
	d := topBarData{
		width:       100,
		brand:       "Brood Agent",
		workingDir:  "~/dev/brood",
		gitBranch:   "main",
		agentName:   "tui-chrome",
		agentStatus: "idle",
	}
	plain := xansi.Strip(renderTopBar(d))
	if !strings.HasPrefix(strings.TrimSpace(plain), "Brood Agent") {
		t.Fatalf("top bar = %q, want Brood Agent first", plain)
	}
	if !strings.Contains(plain, "~/dev/brood") {
		t.Fatalf("top bar missing working directory: %q", plain)
	}
	if !strings.Contains(plain, gitBranchGlyph+" main") && !strings.Contains(plain, "main") {
		t.Fatalf("top bar missing git branch: %q", plain)
	}
	brandAt := strings.Index(plain, "Brood Agent")
	cwdAt := strings.Index(plain, "~/dev/brood")
	branchAt := strings.Index(plain, "main")
	nameAt := strings.LastIndex(plain, "tui-chrome")
	if brandAt < 0 || cwdAt <= brandAt || branchAt <= cwdAt || nameAt <= branchAt {
		t.Fatalf("expected brand, cwd, branch, then agent name: %q", plain)
	}
	if strings.Contains(plain, "idle") || strings.Contains(plain, "working") {
		t.Fatalf("top bar should not show live status: %q", plain)
	}
	if !strings.HasPrefix(plain, "Brood Agent   ~/dev/brood") {
		t.Fatalf("left clusters should be spaced: %q", plain)
	}
	if got := lipgloss.Width(renderTopBar(d)); got != 100 {
		t.Fatalf("top bar width = %d, want 100", got)
	}
}

func TestConnectingReplacesIdleAndWorkingOnTheTopBar(t *testing.T) {
	m := testModel()
	m.width = 80
	m.spinnerFrame = 2
	m.agents = []agentSummary{
		{ID: "agent-1", Name: "backend", Status: "idle"},
		{ID: "agent-2", Status: "running"},
	}
	// A remembered idle conversation must not keep "idle" / "N working"
	// on the right once this terminal starts a new handshake.
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.creatingAgent = true
	m.status = connectingStatusLabel
	m.loading = true

	d := m.topBarData()
	if d.agentStatus != connectingStatusLabel {
		t.Fatalf("topBarData.agentStatus = %q, want %q", d.agentStatus, connectingStatusLabel)
	}
	plain := xansi.Strip(renderTopBar(d))
	if !strings.Contains(plain, connectingStatusLabel) {
		t.Fatalf("top bar missing Connecting…: %q", plain)
	}
	if strings.Contains(plain, "idle") {
		t.Fatalf("Connecting… must replace idle: %q", plain)
	}
	if strings.Contains(plain, "working") {
		t.Fatalf("Connecting… must replace the fleet working count: %q", plain)
	}

	// Boot handshake with no agent selected uses the same slot.
	boot := testModel()
	boot.width = 80
	if got := boot.topBarData().agentStatus; got != connectingStatusLabel {
		t.Fatalf("blank boot topBarData.agentStatus = %q, want %q", got, connectingStatusLabel)
	}
}

func TestCompactHomePathRewritesTheHomePrefix(t *testing.T) {
	if got := compactHomePath(""); got != "" {
		t.Fatalf("empty = %q", got)
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		t.Skip("no home directory")
	}
	if got := compactHomePath(home); got != "~" {
		t.Fatalf("home = %q", got)
	}
	if got := compactHomePath(home + "/dev/brood"); got != "~/dev/brood" {
		t.Fatalf("nested = %q", got)
	}
	if got := compactHomePath("/tmp/other"); got != "/tmp/other" {
		t.Fatalf("foreign = %q", got)
	}
}

// The context bar must render the server's own accounting (Brood.context/0),
// not a client recompute from input_tokens. Before the first provider-measured
// turn the server reports an estimate (source "estimated") while input_tokens
// is still 0; the TUI must show that estimate — the same figure web and
// Telegram show — never 0. This decodes a real metadata.updated envelope whose
// `context` object rides as a sibling of metadata.
func TestContextBarRendersServerEstimateBeforeMeasuredTurn(t *testing.T) {
	m := testModel()
	m.width = 120
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.provider, m.model = "anthropic", "claude-opus"

	raw := `{"type":"event","event":"metadata.updated","agent_id":"agent-1",` +
		`"metadata":{"agent_id":"agent-1","provider":"anthropic","model":"claude-opus","context_limit":200000,"input_tokens":0},` +
		`"context":{"used":68400,"limit":200000,"headroom":131600,"used_pct":34.2,` +
		`"compacts_at":180000,"compact_ratio":0.9,"headroom_to_compact":111600,` +
		`"compact_imminent":false,"source":"estimated"}}`
	var envelope protocolMessage
	if err := json.Unmarshal([]byte(raw), &envelope); err != nil {
		t.Fatalf("decode envelope: %v", err)
	}
	m.onMetadataUpdated(envelope)

	// The resolved accounting comes straight from the server payload.
	if !m.contextUsedKnown || m.contextUsed != 68400 {
		t.Fatalf("used = %d known=%v, want 68400/true", m.contextUsed, m.contextUsedKnown)
	}
	if !m.contextUsedPctKnown || m.contextUsedPct != 34.2 {
		t.Fatalf("used_pct = %v known=%v, want 34.2/true", m.contextUsedPct, m.contextUsedPctKnown)
	}
	if m.contextSource != "estimated" {
		t.Fatalf("source = %q, want estimated", m.contextSource)
	}
	if m.contextCompactsAt != 180000 {
		t.Fatalf("compacts_at = %d, want 180000", m.contextCompactsAt)
	}

	// The bar shows the server estimate, not the still-zero input_tokens.
	d := m.topBarData()
	if d.contextPercent != "34.2%" {
		t.Fatalf("context percent = %q, want 34.2%% (the server estimate, not 0)", d.contextPercent)
	}
	if d.context != "68k / 200k" {
		t.Fatalf("context tokens = %q, want 68k / 200k", d.context)
	}
	// Guard against the old recompute-from-input_tokens divergence.
	if strings.Contains(d.contextPercent, "0.0%") {
		t.Fatalf("bar recomputed from input_tokens and showed 0 instead of the estimate: %q", d.contextPercent)
	}
}

// The imminent indicator is driven by the server's compact_imminent flag.
func TestContextBarImminentIndicatorFollowsServerFlag(t *testing.T) {
	m := testModel()
	m.activeAgentID, m.displayedAgentID = "agent-1", "agent-1"
	m.provider, m.model = "anthropic", "claude-opus"

	raw := `{"type":"event","event":"metadata.updated","agent_id":"agent-1",` +
		`"metadata":{"agent_id":"agent-1","provider":"anthropic","model":"claude-opus","context_limit":200000,"input_tokens":185000},` +
		`"context":{"used":185000,"limit":200000,"used_pct":92.5,"compacts_at":180000,` +
		`"compact_ratio":0.9,"headroom_to_compact":0,"compact_imminent":true,"source":"measured"}}`
	var envelope protocolMessage
	if err := json.Unmarshal([]byte(raw), &envelope); err != nil {
		t.Fatalf("decode envelope: %v", err)
	}
	m.onMetadataUpdated(envelope)

	if !m.contextCompactImminent {
		t.Fatal("compact_imminent flag from the server was dropped")
	}
	status := m.topBarData().contextBarStatus()
	if !strings.Contains(status, "compact next turn") {
		t.Fatalf("imminent indicator missing from bar: %q", status)
	}
	if m.contextSource != "measured" {
		t.Fatalf("source = %q, want measured", m.contextSource)
	}
}
