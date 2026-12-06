package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/lipgloss"
)

func TestParseArgsSetup(t *testing.T) {
	cmd, err := parseArgs([]string{"setup"})
	if err != nil {
		t.Fatalf("parseArgs(setup) failed: %v", err)
	}
	if cmd.kind != commandSetup {
		t.Fatalf("expected commandSetup, got %v", cmd.kind)
	}

	localCmd, err := parseArgs([]string{"--local", "setup"})
	if err != nil {
		t.Fatalf("parseArgs(--local setup) failed: %v", err)
	}
	if localCmd.kind != commandSetup || !localCmd.local {
		t.Fatalf("expected local commandSetup, got %+v", localCmd)
	}

	if _, err := parseArgs([]string{"setup", "extra"}); err == nil {
		t.Fatal("expected error for extra argument to setup")
	}
}

func TestOnboardingCompletedInDetectsValidMarkerOnly(t *testing.T) {
	dir := t.TempDir()
	if onboardingCompletedIn(dir) {
		t.Fatal("missing onboarding.json must not report completed")
	}
	if err := os.WriteFile(filepath.Join(dir, "onboarding.json"), []byte("{bad"), 0o600); err != nil {
		t.Fatal(err)
	}
	if onboardingCompletedIn(dir) {
		t.Fatal("malformed onboarding.json must not report completed")
	}
	if err := os.WriteFile(filepath.Join(dir, "onboarding.json"), []byte(`{"completed_at":"2026-12-05T18:00:00Z"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if !onboardingCompletedIn(dir) {
		t.Fatal("valid onboarding.json must report completed")
	}
}

func TestRunRuntimeStepNativeAndDockerAndFallback(t *testing.T) {
	origLook := dockerLookPathForSetup
	origDocker := runDockerSetupForSetup
	origSelect := gatewaySelectForSetup
	origDisable := disableGatewayForSetup
	t.Cleanup(func() {
		dockerLookPathForSetup = origLook
		runDockerSetupForSetup = origDocker
		gatewaySelectForSetup = origSelect
		disableGatewayForSetup = origDisable
	})

	dockerLookPathForSetup = func(string) (string, error) { return "/usr/bin/docker", nil }
	gatewaySelectForSetup = func() (gatewayProfile, bool, error) { return gatewayProfile{}, false, nil }

	// Default choice (empty enter) selects Native without invoking Docker.
	dockerCalled := false
	runDockerSetupForSetup = func(req daemonSetupRequest) int {
		dockerCalled = true
		return 0
	}
	var out bytes.Buffer
	if code := runRuntimeStep(&out, newPromptReader(strings.NewReader("\n")), true); code != 0 {
		t.Fatalf("default native choice failed: %d\n%s", code, out.String())
	}
	if dockerCalled {
		t.Fatal("default choice must not invoke Docker setup")
	}
	if !strings.Contains(out.String(), "Native (local)") || !strings.Contains(out.String(), "Docker container") {
		t.Fatalf("runtime step must present both Native and Docker options:\n%s", out.String())
	}

	// Choice 2 invokes Docker setup with runtime="docker" and clears --local.
	out.Reset()
	forceLocalDaemon = true
	t.Cleanup(func() { forceLocalDaemon = false })
	var gotRuntime string
	runDockerSetupForSetup = func(req daemonSetupRequest) int {
		gotRuntime = req.runtime
		return 0
	}
	if code := runRuntimeStep(&out, newPromptReader(strings.NewReader("2\n")), true); code != 0 {
		t.Fatalf("docker choice failed: %d\n%s", code, out.String())
	}
	if gotRuntime != "docker" {
		t.Fatalf("expected runtime=docker, got %q", gotRuntime)
	}
	if forceLocalDaemon {
		t.Fatal("choosing Docker must clear forceLocalDaemon so setup connects to the configured container")
	}

	// Switching back from a configured Docker/remote daemon to Native disables gateway without clobbering state.
	out.Reset()
	disabled := false
	gatewaySelectForSetup = func() (gatewayProfile, bool, error) {
		return gatewayProfile{Address: "ws://127.0.0.1:7777/socket"}, true, nil
	}
	disableGatewayForSetup = func() error {
		disabled = true
		return nil
	}
	if code := runRuntimeStep(&out, newPromptReader(strings.NewReader("1\n")), true); code != 0 {
		t.Fatalf("switching back to native failed: %d\n%s", code, out.String())
	}
	if !disabled {
		t.Fatal("choosing Native while on Docker/remote must call disableGateway")
	}

	// Failed Docker setup offers fallback to Native cleanly.
	out.Reset()
	gatewaySelectForSetup = func() (gatewayProfile, bool, error) { return gatewayProfile{}, false, nil }
	runDockerSetupForSetup = func(req daemonSetupRequest) int { return 1 }
	if code := runRuntimeStep(&out, newPromptReader(strings.NewReader("2\ny\n")), true); code != 0 {
		t.Fatalf("fallback to native after docker failure should succeed: %d\n%s", code, out.String())
	}
	if !strings.Contains(out.String(), "Falling back to native local daemon") {
		t.Fatalf("expected fallback confirmation:\n%s", out.String())
	}
}

func TestRunSetupRunsAgainWithoutClobberingOnboardingMarker(t *testing.T) {
	b, writer := interactiveGateBackend(t)
	b.onboarded = true
	// Decline adding another provider, accept TypeSafe AI setup.
	gateStdin(t, "n\ny\n")

	restoreTypeSafe := runTypeSafeLogin
	runTypeSafeLogin = func(b *backend) int {
		_, err := b.call("auth.set", map[string]string{"provider": "typesafe", "key": "ts-key"}, 15*time.Second)
		if err != nil {
			t.Fatalf("auth.set: %v", err)
		}
		return 0
	}
	t.Cleanup(func() { runTypeSafeLogin = restoreTypeSafe })

	var out bytes.Buffer
	if code := runSetup(b, &out); code != 0 {
		t.Fatalf("runSetup failed with %d:\n%s", code, out.String())
	}

	rendered := out.String()
	for _, want := range []string{
		"BROOD AGENT",
		"2 / 3",
		"3 / 3",
		"TypeSafe AI",
		"Auto-approval mode enabled",
		"Setup complete",
	} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("setup output missing %q:\n%s", want, rendered)
		}
	}
	if params := writer.paramsFor("defaults.update"); !strings.Contains(string(params), `"permission_mode":"approve"`) {
		t.Fatalf("expected approve default after TypeSafe setup, got %s", params)
	}
	if containsMethod(writer.methods(), "onboarding.complete") {
		t.Fatalf("already-onboarded runSetup should not rewrite onboarding.complete: %v", writer.methods())
	}
}

type setupStatusResponder struct {
	callResponder
	statusReport *authReport
}

func (w *setupStatusResponder) Write(payload []byte) (int, error) {
	var req struct {
		ID     string `json:"id"`
		Method string `json:"method"`
	}
	if err := json.Unmarshal(payload, &req); err != nil {
		w.t.Fatalf("decode request: %v", err)
	}
	if req.Method == "auth.status" {
		w.mu.Lock()
		w.calls = append(w.calls, gateRecordedCall{method: req.Method})
		w.mu.Unlock()
		raw, err := json.Marshal(map[string]any{"auth": w.statusReport})
		if err != nil {
			w.t.Fatalf("marshal report: %v", err)
		}
		w.messages <- protocolMessage{Type: "response", ID: req.ID, Result: raw}
		return len(payload), nil
	}
	return w.callResponder.Write(payload)
}

func TestRunSetupConfiguresProviderAndMarksOnboarded(t *testing.T) {
	restoreTerminal := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restoreTerminal })

	messages := make(chan protocolMessage, 16)
	writer := &setupStatusResponder{
		callResponder: callResponder{t: t, messages: messages},
		statusReport:  configuredReport(),
	}
	b := &backend{
		auth:     emptyReport(),
		messages: messages,
		stdin:    writer,
		pending:  make(map[string]requestContext),
	}

	// Accept provider setup, decline TypeSafe AI.
	gateStdin(t, "y\nn\n")

	loginCalled := false
	restoreProv := runProviderLogin
	runProviderLogin = func(b *backend) int {
		loginCalled = true
		return 0
	}
	t.Cleanup(func() { runProviderLogin = restoreProv })

	var out bytes.Buffer
	if code := runSetup(b, &out); code != 0 {
		t.Fatalf("runSetup failed with %d:\n%s", code, out.String())
	}
	if !loginCalled {
		t.Fatal("expected runProviderLogin to be invoked")
	}
	if !b.onboarded {
		t.Fatal("expected runSetup to mark onboarding complete")
	}
	if !containsMethod(writer.methods(), "onboarding.complete") {
		t.Fatalf("expected onboarding.complete RPC, got %v", writer.methods())
	}
	if containsMethod(writer.methods(), "defaults.update") {
		t.Fatalf("declining TypeSafe must not call defaults.update: %v", writer.methods())
	}
	if !strings.Contains(out.String(), "manual mode") {
		t.Fatalf("expected skipping TypeSafe to clarify manual mode default:\n%s", out.String())
	}
}

func TestRunSetupRecognizesAlreadyConfiguredTypeSafe(t *testing.T) {
	b, writer := interactiveGateBackend(t)
	b.onboarded = true
	b.auth.Providers = append(b.auth.Providers, providerStatus{
		Provider:   "typesafe",
		Configured: true,
		Source:     "stored",
		Env:        "TYPESAFE_API_KEY",
	})
	// Decline adding provider, decline updating TypeSafe.
	gateStdin(t, "n\nn\n")

	var out bytes.Buffer
	if code := runSetup(b, &out); code != 0 {
		t.Fatalf("runSetup failed with %d:\n%s", code, out.String())
	}
	rendered := out.String()
	if !strings.Contains(rendered, "TypeSafe AI is already configured") {
		t.Fatalf("expected already-configured TypeSafe notice:\n%s", rendered)
	}
	if !strings.Contains(rendered, "Update TypeSafe AI key?") {
		t.Fatalf("expected update prompt for configured TypeSafe:\n%s", rendered)
	}
	if containsMethod(writer.methods(), "defaults.update") {
		t.Fatalf("declining update must not call defaults.update: %v", writer.methods())
	}
}

func TestAmbientAndCLISourceLabelsAreHumanReadable(t *testing.T) {
	if got := providerLabel("antigravity"); got != "Antigravity" {
		t.Fatalf("expected Antigravity label, got %q", got)
	}
	agy := statusBadge(providerStatus{Provider: "antigravity", Configured: true, Source: "ambient"})
	if strings.Contains(agy, "ambient") || !strings.Contains(agy, "agy") {
		t.Fatalf("antigravity ambient badge should name agy CLI, got %q", agy)
	}
	cc := statusBadge(providerStatus{Provider: "claude_code", Configured: true, Source: "claude_code_subscription"})
	if !strings.Contains(cc, "claude") {
		t.Fatalf("claude_code badge should name claude CLI, got %q", cc)
	}
	mc := statusBadge(providerStatus{Provider: "muse_code", Configured: true, Source: "muse_code_subscription"})
	if !strings.Contains(mc, "muse") {
		t.Fatalf("muse_code badge should name muse CLI, got %q", mc)
	}
}

func TestRunSetupHeadlessFailsClosedWhenUnconfigured(t *testing.T) {

	restore := interactiveTerminal
	interactiveTerminal = func() bool { return false }
	t.Cleanup(func() { interactiveTerminal = restore })

	var out bytes.Buffer
	if code := runSetup(&backend{auth: emptyReport()}, &out); code != 1 {
		t.Fatalf("headless unconfigured runSetup must exit 1, got %d", code)
	}
	if !strings.Contains(out.String(), "BROOD AGENT") {
		t.Fatalf("expected banner in setup output:\n%s", out.String())
	}
}

func TestRenderCarvedFlyLinesHaveUniformDisplayWidth(t *testing.T) {
	lines := renderCarvedFlyLines()
	if len(lines) == 0 {
		t.Fatal("expected non-empty carved fly lines")
	}
	wantWidth := len([]rune(carvedFlyBraille[0].glyphs))
	for i, row := range carvedFlyBraille {
		glyphLen := len([]rune(row.glyphs))
		if glyphLen != wantWidth {
			t.Fatalf("row %d glyph width = %d, want %d", i, glyphLen, wantWidth)
		}
		if len(row.colors) != glyphLen {
			t.Fatalf("row %d color mask length = %d, want %d", i, len(row.colors), glyphLen)
		}
	}
	for i, line := range lines {
		if got := lipgloss.Width(line); got != wantWidth {
			t.Fatalf("rendered line %d width = %d, want %d (%q)", i, got, wantWidth, line)
		}
	}
}
