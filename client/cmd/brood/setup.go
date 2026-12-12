package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/charmbracelet/lipgloss"
)

var (
	setupEyeColor = lipgloss.CompleteColor{
		TrueColor: "#e83b24",
		ANSI256:   "196",
		ANSI:      "9",
	}
	setupBodyColor = lipgloss.CompleteAdaptiveColor{
		Light: lipgloss.CompleteColor{
			TrueColor: "#121215",
			ANSI256:   "233",
			ANSI:      "0",
		},
		Dark: lipgloss.CompleteColor{
			TrueColor: "#f4f1ea",
			ANSI256:   "255",
			ANSI:      "15",
		},
	}
	setupTitleStyle = lipgloss.NewStyle().Bold(true)
	setupStepStyle  = lipgloss.NewStyle().Foreground(lipgloss.Color(accentColor)).Bold(true)
	setupDimStyle   = lipgloss.NewStyle().Foreground(lipgloss.Color("245"))
	setupRuleStyle  = lipgloss.NewStyle().Foreground(lipgloss.Color("240"))
	setupOKStyle    = lipgloss.NewStyle().Foreground(lipgloss.Color(completionColor)).Bold(true)
	setupCmdStyle   = lipgloss.NewStyle().Bold(true)
)

type carvedFlyRow struct {
	glyphs string
	colors string // '.' = blank, 'R' = vermilion eye/tail, 'W' = adaptive ink
}

// carvedFlyBraille is rasterized directly from assets/brood-mark-dark.svg onto
// a bilaterally symmetric 44x36 subpixel Unicode Braille grid (22 cols x 9 rows,
// aspect-corrected for standard monospace cells).
var carvedFlyBraille = []carvedFlyRow{
	{"       ⣴⣾⣿⡆⢰⣿⣷⣦       ", ".......RRRRRRRR......."},
	{"     ⠐⡄⠻⢾⡿  ⢿⡷⠟⢠⠂     ", ".....WWRRR..RRRWW....."},
	{"      ⠘⠤⣠⣶⡆⢰⣶⣄⠤⠃      ", "......WWWWWWWWWW......"},
	{"    ⢀⣤⣾⡁⣿⣿⡇⢸⣿⣿⢈⣷⣤⡀    ", "....WWWWWWWWWWWWWW...."},
	{"  ⣠⢞⣿⢟⣿⣷⡝⠛⠇⠸⠛⢫⣾⣿⡻⣿⡳⣄  ", "..WWWWWWWWWWWWWWWWWW.."},
	{"⢀⣮⡵⢟⣵⢟⡼⡋ ⣀⣉⣉⣀ ⢙⢧⡻⣮⡻⢮⣵⡀", "WWWWWWWW.WWWW.WWWWWWWW"},
	{"⣾⣯⣴⠿⠓⠉⢀⡧⣬⣭⣙⣋⣭⣥⢼⡀⠉⠚⠿⣦⣽⣷", "WWWWWWWWWWWWWWWWWWWWWW"},
	{"        ⠒⠶⠶⠶⠶⠒        ", "........WWWWWW........"},
	{"         ⠉⠒⠒⠉         ", ".........WRRW........."},
}

func renderCarvedFlyLines() []string {
	eyeStyle := lipgloss.NewStyle().Foreground(setupEyeColor)
	bodyStyle := lipgloss.NewStyle().Foreground(setupBodyColor)

	out := make([]string, 0, len(carvedFlyBraille))
	for _, row := range carvedFlyBraille {
		runes := []rune(row.glyphs)
		var line strings.Builder
		for i := 0; i < len(runes) && i < len(row.colors); {
			col := row.colors[i]
			j := i + 1
			for j < len(runes) && j < len(row.colors) && row.colors[j] == col {
				j++
			}
			seg := string(runes[i:j])
			switch col {
			case 'R':
				line.WriteString(eyeStyle.Render(seg))
			case 'W':
				line.WriteString(bodyStyle.Render(seg))
			default:
				line.WriteString(seg)
			}
			i = j
		}
		out = append(out, line.String())
	}
	return out
}

const setupRule = "──────────────────────────────────────────────────────────────────────"

// Injectable hooks so setup runtime selection is testable without Docker or a
// live daemon.
var (
	dockerLookPathForSetup = exec.LookPath
	runDockerSetupForSetup = runDaemonSetup
	gatewaySelectForSetup  = gatewaySelection
	disableGatewayForSetup = disableGateway
	startBackendForSetup   = startBackend
	runProviderLogin       = func(b *backend) int { return runLogin(b, loginRequest{}) }
)

// localOnboardingCompleted mirrors Brood.Server.Onboarding.completed?/0 on the
// host state directory so first-launch runtime selection (Native vs. Docker)
// can run before a local daemon is started.
func localOnboardingCompleted() bool {
	return onboardingCompletedIn(stateDir())
}

func onboardingCompletedIn(dir string) bool {
	data, err := os.ReadFile(filepath.Join(dir, "onboarding.json"))
	if err != nil {
		return false
	}
	var payload struct {
		CompletedAt string `json:"completed_at"`
	}
	if err := json.Unmarshal(data, &payload); err != nil {
		return false
	}
	return strings.TrimSpace(payload.CompletedAt) != ""
}

// shouldRunFirstLaunchRuntimeStep returns true when `brood` is launched
// interactively for the first time before onboarding has completed and before
// a remote gateway profile has been selected.
func shouldRunFirstLaunchRuntimeStep(localFlag bool) bool {
	if localFlag || !interactiveTerminal() {
		return false
	}
	if localOnboardingCompleted() {
		return false
	}
	if _, selected, err := gatewaySelectForSetup(); err == nil && selected {
		return false
	}
	return true
}

// renderOnboardingBanner draws the rasterized Carved Emblem Fly mark and header
// shown at the top of first-run onboarding and `brood setup`.
func renderOnboardingBanner() string {
	fly := renderCarvedFlyLines()
	title := setupTitleStyle.Render("BROOD AGENT")
	sub := setupDimStyle.Render("Elixir code-mode harness for coding agents")
	meta := setupDimStyle.Render(fmt.Sprintf("%s · broodagent.com", strings.TrimSpace(version)))

	aside := map[int]string{
		3: title,
		4: sub,
		5: meta,
	}

	lines := make([]string, 0, len(fly)+3)
	lines = append(lines, "")
	for i, row := range fly {
		if text, ok := aside[i]; ok {
			lines = append(lines, "  "+row+"   "+text)
		} else {
			lines = append(lines, "  "+row)
		}
	}
	lines = append(lines, setupRuleStyle.Render(setupRule), "")
	return strings.Join(lines, "\n")
}

// runRuntimeStep handles Step 1 / 3 (Native vs. Docker container) before
// connecting to the daemon. It never deletes or clobbers Brood state files.
func runRuntimeStep(out io.Writer, prompts *promptReader, interactive bool) int {
	profile, remoteSelected, _ := gatewaySelectForSetup()
	_, dockerErr := dockerLookPathForSetup("docker")
	dockerAvailable := dockerErr == nil

	fmt.Fprint(out, setupStepStyle.Render("1 / 3")+"  "+setupTitleStyle.Render("Daemon runtime")+"\n\n")
	fmt.Fprintln(out, "  Choose where Brood's Elixir daemon and coding agents run:")
	fmt.Fprintln(out)
	fmt.Fprintf(out, "    %s  %s       %s\n",
		setupCmdStyle.Render("[1]"),
		setupTitleStyle.Render("Native (local)"),
		setupDimStyle.Render("Fastest; direct access to local tools, Ollama, and CLI logins."),
	)
	dockerNote := "Isolated filesystem/process boundary via Docker."
	if !dockerAvailable {
		dockerNote = "Isolated container boundary (docker not found on PATH)."
	}
	fmt.Fprintf(out, "    %s  %s     %s\n",
		setupCmdStyle.Render("[2]"),
		setupTitleStyle.Render("Docker container"),
		setupDimStyle.Render(dockerNote),
	)

	if remoteSelected {
		fmt.Fprintf(out, "\n  %s Currently using remote/Docker daemon (%s).\n", setupDimStyle.Render("•"), profile.Address)
	}

	if !interactive {
		if remoteSelected {
			fmt.Fprintf(out, "  %s Keeping configured daemon (%s).\n\n", setupOKStyle.Render("✓"), profile.Address)
		} else {
			fmt.Fprintf(out, "\n  %s Using native local daemon.\n\n", setupOKStyle.Render("✓"))
		}
		return 0
	}

	defaultChoice := "1"
	if remoteSelected {
		defaultChoice = "2"
	}
	fmt.Fprintf(out, "\n  Choose runtime [1/2] (default %s): ", defaultChoice)
	ans, ok := prompts.readAnswer()
	if !ok || ans == "" {
		ans = defaultChoice
	}

	switch ans {
	case "1", "native", "local":
		if remoteSelected {
			if err := disableGatewayForSetup(); err != nil {
				fmt.Fprintf(out, "  could not switch to native daemon: %v\n", err)
				return 1
			}
			forceLocalDaemon = false
		}
		fmt.Fprintf(out, "  %s Using native local daemon.\n\n", setupOKStyle.Render("✓"))
		return 0

	case "2", "docker", "container":
		if remoteSelected {
			fmt.Fprintf(out, "  Keep existing Docker/remote daemon at %s? [Y/n] ", profile.Address)
			if prompts.confirmDefaultYes() {
				fmt.Fprintf(out, "  %s Keeping daemon at %s.\n\n", setupOKStyle.Render("✓"), profile.Address)
				return 0
			}
		}
		fmt.Fprintln(out)
		if code := runDockerSetupForSetup(daemonSetupRequest{runtime: "docker"}); code != 0 {
			fmt.Fprint(out, "\n  Docker setup did not finish. Use native local daemon instead? [Y/n] ")
			if prompts.confirmDefaultYes() {
				if remoteSelected {
					_ = disableGatewayForSetup()
				}
				fmt.Fprintf(out, "  %s Falling back to native local daemon.\n\n", setupOKStyle.Render("✓"))
				return 0
			}
			return code
		}
		forceLocalDaemon = false
		fmt.Fprintf(out, "\n  %s Docker daemon configured and ready.\n\n", setupOKStyle.Render("✓"))
		return 0

	default:
		fmt.Fprintf(out, "  Unrecognized choice %q — keeping default (%s).\n\n", ans, defaultChoice)
		return 0
	}
}

func renderConfiguredProviders(report *authReport, remote bool) string {
	var out strings.Builder
	where := "on this machine"
	if remote {
		where = "on the remote daemon this terminal uses"
	}
	out.WriteString(setupStepStyle.Render("2 / 3") + "  " + setupTitleStyle.Render("Model providers") + "\n\n")
	out.WriteString(fmt.Sprintf("  %s Detected configured providers %s:\n\n", setupOKStyle.Render("✓"), where))

	configured := configuredModelProviders(report)
	width := 0
	for _, s := range configured {
		if n := len(providerLabel(s.Provider)); n > width {
			width = n
		}
	}
	for _, s := range configured {
		label := providerLabel(s.Provider)
		pad := strings.Repeat(" ", width-len(label))
		out.WriteString(fmt.Sprintf("    %s %s%s   %s\n",
			setupOKStyle.Render("✓"),
			label,
			pad,
			setupDimStyle.Render(sourceLabel(s)),
		))
	}
	out.WriteString("\n")
	out.WriteString(setupDimStyle.Render("  Add local models (`brood login ollama`) or API keys anytime.\n"))
	return out.String()
}

func configuredModelProviders(report *authReport) []providerStatus {
	if report == nil {
		return nil
	}
	var out []providerStatus
	for _, s := range report.Providers {
		if s.Provider == "typesafe" || !s.Configured {
			continue
		}
		out = append(out, s)
	}
	return out
}

func renderTypeSafeIntro(report *authReport) (string, bool) {
	var out strings.Builder
	out.WriteString("\n" + setupStepStyle.Render("3 / 3") + "  " + setupTitleStyle.Render("Auto-approval classification") + " " + setupDimStyle.Render("(optional · TypeSafe AI)") + "\n\n")
	out.WriteString("  Brood asks before running risky shell commands or editing files\n")
	out.WriteString("  outside your workspace. With a TypeSafe AI key (console.typesafe.ai),\n")
	out.WriteString("  Brood auto-classifies safe vs. dangerous actions so routine work\n")
	out.WriteString("  runs uninterrupted while risky commands still prompt you.\n\n")

	if ts, ok := report.provider("typesafe"); ok && ts.Configured {
		out.WriteString(fmt.Sprintf("  %s TypeSafe AI is already configured (%s).\n",
			setupOKStyle.Render("✓"),
			sourceLabel(ts),
		))
		return out.String(), true
	}
	return out.String(), false
}

type curatorState struct {
	Decided     bool    `json:"decided"`
	Enabled     bool    `json:"enabled"`
	LastSuccess *string `json:"last_success"`
	LastError   *string `json:"last_error"`
	NextRun     *string `json:"next_run"`
	Running     bool    `json:"running"`
}

type curatorRPCResponse struct {
	Curator *curatorState `json:"curator"`
	Error   string        `json:"error"`
}

func fetchCuratorState(b *backend) (*curatorState, error) {
	if b == nil || b.messages == nil {
		return nil, fmt.Errorf("backend unavailable")
	}
	result, err := b.call("curator.get", nil, 5*time.Second)
	if err != nil {
		return nil, err
	}
	var resp curatorRPCResponse
	if err := json.Unmarshal(result, &resp); err != nil {
		return nil, err
	}
	if resp.Error != "" {
		return nil, fmt.Errorf("%s", resp.Error)
	}
	return resp.Curator, nil
}

func persistCuratorPreference(b *backend, enabled bool, onboarding bool) (*curatorState, error) {
	params := map[string]any{"enabled": enabled}
	if onboarding {
		params["onboarding"] = true
	}
	result, err := b.call("curator.set", params, 10*time.Second)
	if err != nil {
		return nil, err
	}
	var resp curatorRPCResponse
	if err := json.Unmarshal(result, &resp); err != nil {
		return nil, err
	}
	if resp.Error != "" {
		return nil, fmt.Errorf("%s", resp.Error)
	}
	return resp.Curator, nil
}

func codexConfigured(report *authReport) bool {
	if report == nil {
		return false
	}
	status, ok := report.provider("codex")
	return ok && status.Configured
}

func renderCuratorIntro(state *curatorState, auth *authReport) string {
	var out strings.Builder
	out.WriteString("\n" + setupTitleStyle.Render("Automatic memory curator") + " " + setupDimStyle.Render("(optional · off by default)") + "\n\n")
	out.WriteString("  For all agents on this daemon, idle reviews use your Codex quota.\n")
	out.WriteString("  Brood sends each agent's SOUL.md and recent transcript excerpts\n")
	out.WriteString("  (including tool output) to Codex to suggest background memory edits.\n")
	out.WriteString("  This is off by default; you can enable or disable it anytime in /settings.\n\n")

	if auth != nil && !codexConfigured(auth) {
		out.WriteString("  " + setupDimStyle.Render("Note: Codex is not signed in yet (`codex login` or `brood login codex`).") + "\n")
	}

	if state != nil && state.Decided {
		status := "off"
		if state.Enabled {
			status = "enabled"
		}
		out.WriteString(fmt.Sprintf("  %s Automatic memory curator is currently %s.\n",
			setupDimStyle.Render("•"),
			status,
		))
	}
	return out.String()
}

func warnIfCodexMissing(out io.Writer, auth *authReport) {
	if auth == nil || codexConfigured(auth) {
		return
	}
	fmt.Fprintln(out, "  "+setupDimStyle.Render("Warning: Codex is not configured yet — background curation will not run until you sign in with `codex login` or `brood login codex`."))
}

// ensureCuratorConsent asks interactive local users once (both first-run and
// existing already-onboarded users) whether to opt in to the automatic memory
// curator. Headless callers, remote daemons, already-decided users, and older
// daemons that do not implement curator.get skip silently without blocking.
func ensureCuratorConsent(b *backend, out io.Writer, prompts *promptReader) {
	if b == nil || b.remote || !interactiveTerminal() {
		return
	}
	state, err := fetchCuratorState(b)
	if err != nil || state == nil || state.Decided {
		return
	}
	if prompts == nil {
		prompts = newPromptReader(os.Stdin)
	}
	promptCuratorUndecided(b, out, prompts, state)
}

func promptCuratorUndecided(b *backend, out io.Writer, prompts *promptReader, state *curatorState) {
	fmt.Fprint(out, renderCuratorIntro(state, b.auth))
	fmt.Fprint(out, "  Enable automatic memory curator? [y/N] ")
	// EOF/Ctrl-D explicitly takes the safe default (OFF) and records the
	// decision with onboarding:true so non-interactive-ish PTYs never repeat.
	enabled := prompts.confirmDefaultNo()
	saved, err := persistCuratorPreference(b, enabled, true)
	if err != nil {
		fmt.Fprintf(out, "  could not save memory curator preference: %v\n", err)
		return
	}
	effective := enabled
	if saved != nil {
		effective = saved.Enabled
	}
	if effective {
		fmt.Fprintln(out, "  "+setupOKStyle.Render("✓")+" Automatic memory curator enabled. Change anytime in /settings.")
		warnIfCodexMissing(out, b.auth)
	} else {
		fmt.Fprintln(out, setupDimStyle.Render("  Skipped — automatic memory curator stays off. Enable anytime in /settings."))
	}
}

func offerCuratorInSetup(b *backend, out io.Writer, prompts *promptReader, interactive bool) {
	if b == nil || b.remote || !interactive {
		return
	}
	state, err := fetchCuratorState(b)
	if err != nil || state == nil {
		return
	}
	if !state.Decided {
		promptCuratorUndecided(b, out, prompts, state)
		return
	}
	fmt.Fprint(out, renderCuratorIntro(state, b.auth))
	if state.Enabled {
		fmt.Fprint(out, "  Disable automatic memory curator? [y/N] ")
		if !prompts.confirmDefaultNo() {
			return
		}
		if _, err := persistCuratorPreference(b, false, false); err != nil {
			fmt.Fprintf(out, "  could not save memory curator preference: %v\n", err)
			return
		}
		fmt.Fprintln(out, setupDimStyle.Render("  Automatic memory curator disabled. Change anytime in /settings."))
		return
	}
	fmt.Fprint(out, "  Enable automatic memory curator? [y/N] ")
	if !prompts.confirmDefaultNo() {
		return
	}
	if _, err := persistCuratorPreference(b, true, false); err != nil {
		fmt.Fprintf(out, "  could not save memory curator preference: %v\n", err)
		return
	}
	fmt.Fprintln(out, "  "+setupOKStyle.Render("✓")+" Automatic memory curator enabled. Change anytime in /settings.")
	warnIfCodexMissing(out, b.auth)
}

func renderOnboardingSummary(openingTerminal bool) string {
	var out strings.Builder
	out.WriteString("\n" + setupRuleStyle.Render(setupRule) + "\n")
	if openingTerminal {
		out.WriteString(setupOKStyle.Render("✓ Ready.") + " Opening terminal...\n\n")
	} else {
		out.WriteString(setupOKStyle.Render("✓ Setup complete.") + "\n\n")
		out.WriteString(fmt.Sprintf("  %s         %s\n", setupCmdStyle.Render("brood"), setupDimStyle.Render("open the terminal TUI")))
	}
	out.WriteString(fmt.Sprintf("  %s     %s\n", setupCmdStyle.Render("brood web"), setupDimStyle.Render("open the browser UI")))
	out.WriteString(fmt.Sprintf("  %s        %s\n", setupCmdStyle.Render("/model"), setupDimStyle.Render("switch local & frontier models mid-thread")))
	out.WriteString(fmt.Sprintf("  %s   %s\n\n", setupCmdStyle.Render("brood setup"), setupDimStyle.Render("re-run this setup anytime")))
	return out.String()
}

// promptReader reads single-line confirmations from a shared buffered reader so
// multi-step interactive flows (and piped tests) never drop lines.
type promptReader struct {
	r *bufio.Reader
}

func newPromptReader(in io.Reader) *promptReader {
	return &promptReader{r: bufio.NewReader(in)}
}

func (p *promptReader) readAnswer() (string, bool) {
	line, err := p.r.ReadString('\n')
	if err != nil && line == "" {
		return "", false
	}
	return strings.ToLower(strings.TrimSpace(line)), true
}

func (p *promptReader) confirmDefaultYes() bool {
	ans, ok := p.readAnswer()
	if !ok {
		return false
	}
	return ans == "" || ans == "y" || ans == "yes"
}

func (p *promptReader) confirmDefaultNo() bool {
	ans, ok := p.readAnswer()
	if !ok {
		return false
	}
	return ans == "y" || ans == "yes"
}

// runSetupCommand executes `brood setup` end-to-end: Step 1 (Native vs. Docker)
// runs BEFORE connecting to the daemon, then Steps 2 & 3 run against the chosen
// daemon without clobbering any existing Brood files.
func runSetupCommand(out io.Writer) int {
	interactive := interactiveTerminal()
	prompts := newPromptReader(os.Stdin)

	fmt.Fprint(out, renderOnboardingBanner())

	if code := runRuntimeStep(out, prompts, interactive); code != 0 {
		return code
	}

	b, err := startBackendForSetup()
	if err != nil {
		fmt.Fprintln(out, "error connecting to Brood Agent backend:", err)
		return 1
	}
	defer b.Close()

	return runSetupDaemonSteps(b, out, prompts, interactive)
}

// runSetup runs the daemon-connected portion of `brood setup` (Steps 2 & 3).
// When called directly (e.g. in tests with an existing backend), it prints the
// banner first.
func runSetup(b *backend, out io.Writer) int {
	interactive := interactiveTerminal()
	prompts := newPromptReader(os.Stdin)
	fmt.Fprint(out, renderOnboardingBanner())
	return runSetupDaemonSteps(b, out, prompts, interactive)
}

func runSetupDaemonSteps(b *backend, out io.Writer, prompts *promptReader, interactive bool) int {
	if b.auth == nil {
		report, err := fetchAuthReport(b)
		if err != nil {
			fmt.Fprintln(out, "could not inspect credentials:", err)
			return 1
		}
		b.auth = report
	}

	if b.auth.Store == "invalid" {
		fmt.Fprint(out, setupGuideFor(b.auth, b.remote))
		return 1
	}

	// Step 2 / 3: Model providers
	if b.auth.Configured {
		fmt.Fprint(out, renderConfiguredProviders(b.auth, b.remote))
		if interactive {
			fmt.Fprint(out, "\n  Add or update a provider? [y/N] ")
			if prompts.confirmDefaultNo() {
				if code := runProviderLogin(b); code == 0 {
					if refreshed, err := fetchAuthReport(b); err == nil {
						b.auth = refreshed
					}
				}
			}
		}
	} else {
		fmt.Fprint(out, setupStepStyle.Render("2 / 3")+"  "+setupTitleStyle.Render("Model providers")+"\n\n")
		fmt.Fprint(out, setupGuideFor(b.auth, b.remote))
		if !interactive {
			return 1
		}
		fmt.Fprint(out, "\nSet up a provider now? [Y/n] ")
		if !prompts.confirmDefaultYes() {
			return 1
		}
		if code := runProviderLogin(b); code != 0 {
			return code
		}
		report, err := fetchAuthReport(b)
		if err != nil {
			fmt.Fprintln(out, "could not re-check credentials:", err)
			return 1
		}
		b.auth = report
		if !report.Configured {
			return 1
		}
	}

	// Step 3 / 3: TypeSafe AI auto-classification (optional)
	intro, alreadyConfigured := renderTypeSafeIntro(b.auth)
	fmt.Fprint(out, intro)
	if interactive {
		if alreadyConfigured {
			fmt.Fprint(out, "  Update TypeSafe AI key? [y/N] ")
		} else {
			fmt.Fprint(out, "  Set up TypeSafe AI auto-classification? [y/N] ")
		}
		if prompts.confirmDefaultNo() {
			if runTypeSafeLogin(b) == 0 {
				if err := persistApproveDefault(b); err != nil {
					fmt.Fprintln(out, "  could not set approve default:", err)
				} else {
					fmt.Fprintln(out, "  "+setupOKStyle.Render("✓")+" Auto-approval mode enabled (TypeSafe AI).")
				}
			}
		} else if !alreadyConfigured {
			fmt.Fprintln(out, setupDimStyle.Render("  Skipped — Brood will ask before risky actions (manual mode). Enable anytime with `brood login typesafe` or `brood setup`."))
		}
	}

	offerCuratorInSetup(b, out, prompts, interactive)

	if !b.onboarded {
		if err := markOnboarded(b); err != nil {
			fmt.Fprintln(out, "could not record onboarding:", err)
		}
	}

	fmt.Fprint(out, renderOnboardingSummary(false))
	return 0
}
