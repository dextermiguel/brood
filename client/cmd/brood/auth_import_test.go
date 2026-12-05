package main

import (
	"path/filepath"
	"strings"
	"testing"
)

func remoteTestReport() *authReport {
	return &authReport{
		StorePath: "/var/lib/brood/auth.json",
		Store:     "missing",
		Providers: []providerStatus{
			{Provider: "anthropic", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys"},
			{Provider: "fireworks", Env: "FIREWORKS_API_KEY", Console: "fireworks.ai/account/api-keys"},
			{
				Provider: "xai", Env: "XAI_API_KEY", Console: "console.x.ai", Importable: true,
				OAuth: &externalLogin{Tool: "grok", Command: "brood login xai", Label: "xAI device sign-in"},
			},
			{
				Provider: "codex", Console: "ChatGPT", Importable: true,
				OAuth: &externalLogin{Tool: "codex", Command: "codex login", Label: "ChatGPT subscription"},
			},
			{
				Provider: "claude_code", Console: "Claude", Importable: true,
				OAuth: &externalLogin{Tool: "claude", Command: "claude auth login", Label: "Claude subscription"},
			},
			{
				Provider: "muse_code", Console: "Meta", Importable: true,
				OAuth: &externalLogin{Tool: "muse", Command: "muse login", Label: "Meta subscription"},
			},
		},
		ForeignLogins: []foreignLogin{
			{Tool: "codex", Label: "ChatGPT subscription", Path: "/var/lib/brood/home/.codex/auth.json"},
		},
	}
}

// The local guide's instructions all act on the machine the user is typing on.
// Printed verbatim for a container daemon they are not merely unhelpful, they
// are wrong: following them exactly changes nothing the daemon can see.
func TestRemoteSetupGuideNeverTellsTheUserToActOnTheirOwnMachine(t *testing.T) {
	guide := setupGuideFor(remoteTestReport(), true)

	for _, forbidden := range []string{"export ANTHROPIC_API_KEY", "export FIREWORKS_API_KEY", "run `codex login`", "run `claude auth login`", "run `muse login`"} {
		if strings.Contains(guide, forbidden) {
			t.Fatalf("remote guide tells the user to act locally: %q\n%s", forbidden, guide)
		}
	}
	for _, want := range []string{
		"brood login anthropic",
		"brood login fireworks",
		"brood login codex",
		"brood login claude_code",
		"brood login muse_code",
		"brood daemon local",
		"Checked on the daemon's machine, not this one",
	} {
		if !strings.Contains(guide, want) {
			t.Fatalf("remote guide is missing %q\n%s", want, guide)
		}
	}
}

// The local guide must keep its existing advice: those instructions are correct
// when the daemon is on this machine, and `brood login` is not the only way in.
func TestLocalSetupGuideStillNamesEnvironmentAndVendorLogins(t *testing.T) {
	guide := setupGuideFor(remoteTestReport(), false)
	for _, want := range []string{"export ANTHROPIC_API_KEY=…", "run `codex login`", "run `claude auth login`", "run `muse login`"} {
		if !strings.Contains(guide, want) {
			t.Fatalf("local guide is missing %q\n%s", want, guide)
		}
	}
	if strings.Contains(guide, "Checked on the daemon's machine") {
		t.Fatal("local guide used the remote summary")
	}
}

// A provider with both an API key and a vendor login collapses to one command
// remotely. Printing that command twice reads as a rendering bug.
func TestRemoteGuideDoesNotRepeatOneCommandForOneProvider(t *testing.T) {
	guide := setupGuideFor(remoteTestReport(), true)
	if count := strings.Count(guide, "brood login xai"); count != 1 {
		t.Fatalf("`brood login xai` appears %d times\n%s", count, guide)
	}
	if !strings.Contains(guide, "API key, or copies this machine's grok login") {
		t.Fatalf("merged xai row lost one of its two ways in\n%s", guide)
	}
}

// The subscription providers have no API-key form, so `storable` excludes them.
// Remotely, "copy this machine's login" is a real action and the user most
// likely already has that login — omitting them hides the easiest way in.
func TestRemoteProviderPickerOffersSubscriptionLogins(t *testing.T) {
	report := remoteTestReport()
	local := report.storable()
	for _, status := range local {
		if status.Provider == "codex" || status.Provider == "claude_code" || status.Provider == "muse_code" {
			t.Fatalf("%s should not be storable", status.Provider)
		}
	}
	found := map[string]bool{}
	for _, status := range report.providers() {
		if status.Env == "" && importableRemotely(report, status.Provider) {
			found[status.Provider] = true
		}
	}
	for _, provider := range []string{"codex", "claude_code", "muse_code"} {
		if !found[provider] {
			t.Fatalf("%s is not offered remotely", provider)
		}
	}
}

// Vendors relocate their config with these variables; resolving them wrong
// reports "no login found" to a user who is, in fact, logged in.
func TestHostLoginPathsHonourVendorEnvironmentOverrides(t *testing.T) {
	t.Setenv("CODEX_HOME", "/custom/codex")
	t.Setenv("GROK_HOME", "/custom/grok")
	t.Setenv("CLAUDE_CONFIG_DIR", "/custom/claude")
	t.Setenv("XDG_CONFIG_HOME", "/custom/xdg")

	want := map[string]string{
		"codex":       filepath.Join("/custom/codex", "auth.json"),
		"xai":         filepath.Join("/custom/grok", "auth.json"),
		"claude_code": filepath.Join("/custom/claude", ".credentials.json"),
		"muse_code":   filepath.Join("/custom/xdg", "muse", "auth.json"),
	}
	// An explicit auth-file override wins over the XDG layout, mirroring
	// the daemon's own resolution order.
	t.Setenv("MUSE_AUTH_PATH", "/custom/muse-auth.json")
	muse, ok := hostForeignLoginFor("muse_code")
	if !ok {
		t.Fatal("muse_code has no host login")
	}
	if got := muse.path(); got != "/custom/muse-auth.json" {
		t.Fatalf("muse_code path = %q, want %q", got, "/custom/muse-auth.json")
	}
	t.Setenv("MUSE_AUTH_PATH", "")

	for provider, expected := range want {
		login, ok := hostForeignLoginFor(provider)
		if !ok {
			t.Fatalf("%s has no host login", provider)
		}
		if got := login.path(); got != expected {
			t.Fatalf("%s path = %q, want %q", provider, got, expected)
		}
	}
}

// "Credential copied but unusable" has two causes with opposite fixes. Telling
// a user to re-run `claude auth login` when the daemon simply lacks the binary
// sends them to re-authenticate a login that was never the problem.
func TestMissingDaemonCLIIsDistinguishedFromAStaleToken(t *testing.T) {
	claude, _ := hostForeignLoginFor("claude_code")
	cli, needed := missingDaemonCLI(claude, providerStatus{
		Detail: "Claude Code is not installed; install the `claude` command",
	})
	if !needed || cli != "claude" {
		t.Fatalf("missing binary = %q, %v", cli, needed)
	}

	if _, needed := missingDaemonCLI(claude, providerStatus{
		Detail: "Claude Code is installed but not signed in",
	}); needed {
		t.Fatal("a signed-out login was reported as a missing binary")
	}

	// Codex has no installable CLI: its provider calls the vendor API
	// directly, so an install could never be the fix.
	codex, _ := hostForeignLoginFor("codex")
	if _, needed := missingDaemonCLI(codex, providerStatus{Detail: "codex is not installed"}); needed {
		t.Fatal("codex must not suggest an install; it needs only the credential file")
	}
}

// Only CLIs the daemon actually executes are installable. Offering an install
// for a provider that never runs a binary would download software for nothing.
func TestOnlyExecutedCLIsAreInstallable(t *testing.T) {
	if !installableCLI("claude") || !installableCLI("claude-code") {
		t.Fatal("claude must be installable under its common names")
	}
	for _, name := range []string{"codex", "grok", "node", ""} {
		if installableCLI(name) {
			t.Fatalf("%q must not be installable", name)
		}
	}
}
