package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/mattn/go-isatty"
)

// providerStatus mirrors Brood.Server.Credentials.provider_status/1. It never
// carries key material: the server reports which source won, not the secret.
type providerStatus struct {
	Provider   string         `json:"provider"`
	Configured bool           `json:"configured"`
	Source     string         `json:"source"`
	Type       string         `json:"type"`
	Env        string         `json:"env"`
	Console    string         `json:"console"`
	Detail     string         `json:"detail"`
	OAuth      *externalLogin `json:"oauth"`
	// Importable is retained only for wire compatibility with older daemons;
	// normalizeProviderStatus always clears it because Brood Agent never copies
	// vendor CLI credential files from the host machine.
	Importable bool `json:"importable"`
}

// externalLogin is an OAuth sign-in performed by another CLI on this machine.
// Brood Agent reuses the token that CLI wrote rather than running the flow itself,
// so a user already signed in with `codex login` needs no key.
type externalLogin struct {
	Tool    string `json:"tool"`
	Command string `json:"command"`
	Label   string `json:"label"`
	Path    string `json:"path"`
}

// authReport mirrors Brood.Server.Credentials.report/0 and rides the ready
// handshake so the gate can run before the terminal draws anything.
type authReport struct {
	Providers     []providerStatus `json:"providers"`
	Configured    bool             `json:"configured"`
	Store         string           `json:"store"`
	StoreError    string           `json:"store_error"`
	StorePath     string           `json:"store_path"`
	ForeignLogins []foreignLogin   `json:"foreign_logins"`
}

// foreignLogin is a legacy daemon report entry for external CLI login paths (no longer populated).
type foreignLogin struct {
	Tool  string `json:"tool"`
	Label string `json:"label"`
	Path  string `json:"path"`
}

func (login foreignLogin) label() string {
	if login.Label != "" {
		return login.Label
	}
	return login.Tool
}

// normalizeProviderStatus strips legacy xAI OAuth metadata, clears Importable
// for every provider, and clears OAuth.Path on a copied struct so an older
// daemon never leaks daemon-side credential paths or causes this client to
// offer copying vendor CLI credential files.
func normalizeProviderStatus(status providerStatus) providerStatus {
	status.Importable = false
	if status.Provider == "xai" {
		status.OAuth = nil
		return status
	}
	if status.OAuth != nil {
		copied := *status.OAuth
		copied.Path = ""
		status.OAuth = &copied
	}
	return status
}

func (r *authReport) provider(id string) (providerStatus, bool) {
	if r == nil {
		return providerStatus{}, false
	}
	for _, status := range r.Providers {
		if status.Provider == id {
			return normalizeProviderStatus(status), true
		}
	}
	return providerStatus{}, false
}

// storable lists the providers that accept an API key, i.e. everything except
// the subscription logins, which are established by another tool's CLI.
func (r *authReport) storable() []providerStatus {
	if r == nil {
		return nil
	}
	storable := make([]providerStatus, 0, len(r.Providers))
	for _, status := range r.Providers {
		if status.Env != "" {
			storable = append(storable, normalizeProviderStatus(status))
		}
	}
	return storable
}

// sourceLabel explains which credential won, so "why is it using that key" is
// answerable without reading any files.
func sourceLabel(status providerStatus) string {
	switch status.Source {
	case "stored":
		return "stored"
	case "environment":
		return "env: " + status.Env
	case "codex_subscription":
		return "via codex CLI (codex exec)"
	case "codex_api_key":
		return "OPENAI_API_KEY via codex CLI (metered)"
	case "claude_code_subscription":
		return "via claude CLI (claude -p)"
	case "claude_code_credentials":
		return "Claude Code credentials (claude -p)"
	// Naming the billing model is the point: this is the case where Claude Code
	// is installed but signed out, so runs quietly bill the user's API key.
	case "claude_code_api_key":
		return "ANTHROPIC_API_KEY (metered)"
	case "muse_code_subscription":
		return "via muse CLI (muse exec)"
	// Naming the billing model is the point, as with Claude Code: this is
	// the case where Muse Code is installed but signed out, so runs
	// quietly bill the user's API key.
	case "muse_code_api_key":
		return "META_API_KEY (metered)"
	case "ambient":
		if status.Provider == "antigravity" {
			return "via agy CLI"
		}
		return "detected on this machine"
	case "":
		return "not configured"
	default:
		return status.Source
	}
}

// padRight pads by rune count. The guide contains multi-byte characters such as
// the ellipsis, and %-*s pads by bytes, which visibly misaligns the columns.
func padRight(text string, width int) string {
	for count := utf8.RuneCountInString(text); count < width; count++ {
		text += " "
	}
	return text
}

func columnWidth(values ...string) int {
	width := 0
	for _, value := range values {
		if count := utf8.RuneCountInString(value); count > width {
			width = count
		}
	}
	return width
}

func statusBadge(status providerStatus) string {
	if status.Configured {
		return "✓ " + sourceLabel(status)
	}
	return "• not configured"
}

// setupGuide is the text a user sees instead of the terminal when no provider is
// usable. It names every way in and, critically, reports what was checked and
// not found so a missing export reads as a missing export rather than a bug.
func setupGuide(report *authReport) string {
	return setupGuideFor(report, false)
}

// remoteCredentialGuide is the setup guide for a daemon running somewhere else.
func remoteCredentialGuide(report *authReport) string {
	return setupGuideFor(report, true)
}

// setupGuideFor renders the guide for a local or a remote daemon.
//
// The distinction is not cosmetic. Every instruction the local guide gives —
// export a variable, run `codex login` — acts on the machine the user is typing
// on. When the daemon is a container, none of it reaches the daemon, so
// following the guide exactly produces no change and reads as a broken product.
// In remote mode API keys are sent over the authenticated connection with
// `brood login`, while CLI-boundary providers must be signed in on the
// daemon's own machine.
func setupGuideFor(report *authReport, remote bool) string {
	var out strings.Builder

	if report != nil && report.Store == "invalid" {
		out.WriteString("Brood Agent cannot read its credential store.\n\n")
		out.WriteString("  " + report.StoreError + "\n\n")
		out.WriteString("Fix that file, or run `brood login` to replace it (the unreadable\n")
		out.WriteString("copy is preserved next to it as auth.json.invalid).\n")
		return out.String()
	}

	if remote {
		out.WriteString("This terminal uses a remote daemon, and that daemon needs one provider\n")
		out.WriteString("before it can start. Set credentials on it with `brood login`:\n\n")
	} else {
		out.WriteString("Brood Agent needs one provider before it can start.\n\n")
	}

	// Every way in gets its own row. A provider can have both an API key and an
	// OAuth sign-in performed by another CLI, and hiding either one costs a user
	// the option they already have.
	type row struct{ label, action, hint string }
	rows := []row{}
	for _, status := range report.providers() {
		label := providerLabel(status.Provider)
		if status.Env != "" {
			action := "export " + status.Env + "=…"
			hint := status.Console
			if remote {
				action = "brood login " + status.Provider
				hint = "API key · " + status.Console
			}
			rows = append(rows, row{label, action, hint})
			label = "" // The provider name is not repeated for its second way in.
		}
		if status.OAuth != nil {
			action := "run `" + status.OAuth.Command + "`"
			hint := status.OAuth.Label
			if remote {
				// CLI-boundary providers never copy host credential files;
				// sign in directly on the daemon's own machine.
				action = "on the daemon: `" + status.OAuth.Command + "`"
			}
			rows = append(rows, row{label, action, hint})
		}
	}

	labels := []string{}
	actions := []string{}
	for _, entry := range rows {
		labels = append(labels, entry.label)
		actions = append(actions, entry.action)
	}
	labelWidth := columnWidth(labels...)
	actionWidth := columnWidth(actions...)
	for _, entry := range rows {
		out.WriteString("  " + padRight(entry.label, labelWidth) + "  " +
			padRight(entry.action, actionWidth) + "  " + entry.hint + "\n")
	}

	if remote {
		out.WriteString("\nPick a provider interactively:  brood login\n")
		out.WriteString("See what the daemon can use:    brood auth status\n")
		out.WriteString("Stop using the remote daemon:   brood daemon local\n")
		out.WriteString("\n" + checkedSummaryRemote(report))
		return out.String()
	}
	out.WriteString("\nStore a key now:      brood login\n")
	out.WriteString("See what was found:   brood auth status\n")
	out.WriteString("\n" + checkedSummary(report))
	return out.String()
}

// checkedSummaryRemote is checkedSummary's remote counterpart. The paths it
// lists are the daemon's, and saying so is the whole point: a user staring at
// `/home/brood/.codex/auth.json` needs to know that is not a path on their
// machine and that their own `codex login` was never going to satisfy it.
func checkedSummaryRemote(report *authReport) string {
	variables := []string{}
	for _, status := range report.providers() {
		if status.Env != "" {
			variables = append(variables, status.Env)
		}
	}
	sort.Strings(variables)

	rows := [][2]string{
		{"environment", strings.Join(variables, ", ")},
	}
	path := "auth.json"
	if report != nil && report.StorePath != "" {
		path = report.StorePath
	}
	rows = append(rows, [2]string{"credential store", path})

	labels := []string{}
	for _, row := range rows {
		labels = append(labels, row[0])
	}
	width := columnWidth(labels...)
	out := "Checked on the daemon's machine, not this one, and found nothing usable:\n"
	for _, row := range rows {
		out += "  " + padRight(row[0], width) + "  " + row[1] + "\n"
	}
	return out
}

// providers returns the report's providers, tolerating a nil report so the gate
// can still explain itself if the handshake carried nothing.
func (r *authReport) providers() []providerStatus {
	if r == nil || len(r.Providers) == 0 {
		return []providerStatus{
			{Provider: "anthropic", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys"},
			{Provider: "openai", Env: "OPENAI_API_KEY", Console: "platform.openai.com/api-keys"},
			{Provider: "google", Env: "GEMINI_API_KEY", Console: "aistudio.google.com/apikey"},
			{Provider: "vertex", Env: "VERTEX_API_KEY", Console: "console.cloud.google.com/vertex-ai"},
			{Provider: "openrouter", Env: "OPENROUTER_API_KEY", Console: "openrouter.ai/keys"},
			{Provider: "teamorouter", Env: "TEAMOROUTER_API_KEY", Console: "teamorouter.com"},
			{Provider: "fireworks", Env: "FIREWORKS_API_KEY", Console: "fireworks.ai/account/api-keys"},
			{Provider: "tinfoil", Env: "TINFOIL_API_KEY", Console: "dash.tinfoil.sh"},
			{Provider: "zai", Env: "ZAI_API_KEY", Console: "z.ai/manage-apikey/apikey-list"},
			{Provider: "xai", Env: "XAI_API_KEY", Console: "console.x.ai"},
			{Provider: "codex", Console: "sign in with a ChatGPT subscription", OAuth: &externalLogin{Tool: "codex", Command: "codex login", Label: "ChatGPT subscription (OAuth)"}},
		}
	}
	out := make([]providerStatus, len(r.Providers))
	for i, status := range r.Providers {
		out[i] = normalizeProviderStatus(status)
	}
	return out
}

func checkedSummary(report *authReport) string {
	variables := []string{}
	for _, status := range report.providers() {
		if status.Env != "" {
			variables = append(variables, status.Env)
		}
	}
	sort.Strings(variables)

	store := "no keys stored yet"
	if report != nil && report.Store == "ok" {
		store = "no usable keys"
	}
	path := "~/.brood/auth.json"
	if report != nil && report.StorePath != "" {
		path = report.StorePath
	}

	rows := [][2]string{
		{"environment", strings.Join(variables, ", ")},
		{"credential store", path + " (" + store + ")"},
	}

	labels := []string{}
	for _, row := range rows {
		labels = append(labels, row[0])
	}
	width := columnWidth(labels...)
	out := "Checked, found nothing usable:\n"
	for _, row := range rows {
		out += "  " + padRight(row[0], width) + "  " + row[1] + "\n"
	}
	return out
}

// renderAuthStatus is the `brood auth status` view and the same data the
// login picker shows, so both agree on which credential is in use.
func renderAuthStatus(report *authReport) string {
	var out strings.Builder
	labels := []string{}
	for _, status := range report.providers() {
		labels = append(labels, providerLabel(status.Provider))
	}
	width := columnWidth(labels...)
	for i, status := range report.providers() {
		out.WriteString("  " + padRight(labels[i], width) + "  " + statusBadge(status) + "\n")
		// An unconfigured provider with an OAuth flow has a way in that costs no
		// API key, so the status view names it rather than leaving it to the docs.
		if !status.Configured && status.OAuth != nil {
			out.WriteString("  " + padRight("", width) + "  run `" + status.OAuth.Command +
				"` for " + status.OAuth.Label + "\n")
		}
	}
	if report != nil {
		out.WriteString("\nCredential store: " + report.StorePath)
		switch report.Store {
		case "missing":
			out.WriteString(" (not created yet)")
		case "invalid":
			out.WriteString(" (unreadable: " + report.StoreError + ")")
		}
		out.WriteString("\n")
	}
	return out.String()
}

// gate is the pre-terminal door. Two independent conditions matter:
//
//  1. first-run onboarding has never been completed — welcome the user and make
//     sure they leave with a usable provider;
//  2. credentials are missing after onboarding — recover them the same way.
//
// On a terminal it offers the way in rather than only describing it; anywhere
// else it fails with instructions, because a headless caller cannot answer a
// prompt.
func gate(b *backend, out io.Writer) int {
	return gateWithOptions(b, out, false, nil)
}

func gateWithOptions(b *backend, out io.Writer, bannerAlreadyShown bool, prompts *promptReader) int {
	// An unreported handshake must not brick the client: fail open and let the
	// existing in-terminal availability hint do its job.
	if b.auth == nil {
		return 0
	}
	if b.onboarded && b.auth.Configured {
		return 0
	}

	firstRun := !b.onboarded
	b.firstRun = firstRun
	if firstRun {
		if bannerAlreadyShown {
			fmt.Fprint(out, welcomeBodyFor(b.auth, b.remote))
		} else {
			fmt.Fprint(out, welcomeGuideFor(b.auth, b.remote))
		}
	} else {
		fmt.Fprint(out, setupGuideFor(b.auth, b.remote))
	}

	if prompts == nil {
		prompts = newPromptReader(os.Stdin)
	}

	if !b.auth.Configured {
		if !interactiveTerminal() {
			return 1
		}
		fmt.Fprint(out, "\nSet up a provider now? [Y/n] ")
		if !prompts.confirmDefaultYes() {
			return 1
		}
		if code := runProviderLogin(b); code != 0 {
			return code
		}
		// The store changed underneath the handshake, so re-read it before deciding.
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

	if firstRun && interactiveTerminal() && b.auth.Configured {
		offerTypeSafeWithPrompts(b, out, prompts)
	}

	if firstRun {
		if err := markOnboarded(b); err != nil {
			fmt.Fprintln(out, "could not record onboarding:", err)
			// Still open: the user is configured, and a durable write failure
			// must not strand them outside the terminal they just set up.
		}
		if interactiveTerminal() {
			fmt.Fprint(out, renderOnboardingSummary(true))
		}
	}
	return 0
}

// welcomeGuide is the first-run counterpart of setupGuide. It leads with a
// greeting and, when a provider is already usable, names what was found so the
// user knows why no key was requested.
func welcomeGuide(report *authReport) string {
	return welcomeGuideFor(report, false)
}

func welcomeGuideFor(report *authReport, remote bool) string {
	return renderOnboardingBanner() + welcomeBodyFor(report, remote)
}

func welcomeBodyFor(report *authReport, remote bool) string {
	var out strings.Builder
	if report != nil && report.Store == "invalid" {
		out.WriteString(setupGuideFor(report, remote))
		return out.String()
	}

	if report != nil && report.Configured {
		out.WriteString(renderConfiguredProviders(report, remote))
		return out.String()
	}

	// No usable provider yet: lead with Step 2 and the ordinary setup path.
	out.WriteString(setupStepStyle.Render("2 / 3") + "  " + setupTitleStyle.Render("Model providers") + "\n\n")
	out.WriteString(setupGuideFor(report, remote))
	return out.String()
}

// markOnboarded persists first-run completion on the server so the next launch
// skips the welcome even if this process exits immediately after.
func markOnboarded(b *backend) error {
	result, err := b.call("onboarding.complete", nil, 15*time.Second)
	if err != nil {
		return err
	}
	var response struct {
		Onboarded bool   `json:"onboarded"`
		Error     string `json:"error"`
	}
	if err := json.Unmarshal(result, &response); err != nil {
		return err
	}
	if response.Error != "" {
		return fmt.Errorf("%s", response.Error)
	}
	b.onboarded = true
	return nil
}

// runTypeSafeLogin is injectable so first-run tests can accept or fail the
// optional TypeSafe step without driving the hidden key prompt.
var runTypeSafeLogin = func(b *backend) int {
	return runLogin(b, loginRequest{provider: "typesafe"})
}

func offerTypeSafe(b *backend, out io.Writer) {
	offerTypeSafeWithPrompts(b, out, newPromptReader(os.Stdin))
}

func offerTypeSafeWithPrompts(b *backend, out io.Writer, prompts *promptReader) {
	intro, alreadyConfigured := renderTypeSafeIntro(b.auth)
	fmt.Fprint(out, intro)
	if alreadyConfigured {
		return
	}
	fmt.Fprint(out, "  Set up TypeSafe AI auto-classification? [y/N] ")
	if !prompts.confirmDefaultNo() {
		fmt.Fprintln(out, setupDimStyle.Render("  Skipped — enable anytime with `brood login typesafe` or `brood setup`."))
		return
	}
	if runTypeSafeLogin(b) != 0 {
		return
	}
	if err := persistApproveDefault(b); err != nil {
		fmt.Fprintln(out, "  could not set approve default:", err)
		return
	}
	fmt.Fprintln(out, "  "+setupOKStyle.Render("✓")+" Auto-approval mode enabled (TypeSafe AI).")
}

func persistApproveDefault(b *backend) error {
	result, err := b.call("defaults.update", map[string]any{"permission_mode": "approve"}, 15*time.Second)
	if err != nil {
		return err
	}
	var response struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(result, &response); err != nil {
		return err
	}
	if response.Error != "" {
		return fmt.Errorf("%s", response.Error)
	}
	return nil
}

// interactiveTerminal is a variable so tests can exercise both the prompting and
// the headless branch of the gate.
var interactiveTerminal = func() bool {
	return isatty.IsTerminal(os.Stdin.Fd()) && isatty.IsTerminal(os.Stderr.Fd())
}
