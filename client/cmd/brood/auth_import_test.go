package main

import (
	"encoding/json"
	"os"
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
			{Provider: "xai", Env: "XAI_API_KEY", Console: "console.x.ai"},
			{
				Provider: "codex", Console: "ChatGPT", Importable: true,
				OAuth: &externalLogin{Tool: "codex", Command: "codex login", Label: "ChatGPT subscription", Path: "/var/lib/brood/home/.codex/auth.json"},
			},
			{
				Provider: "claude_code", Console: "Claude", Importable: true,
				OAuth: &externalLogin{Tool: "claude", Command: "claude auth login", Label: "Claude subscription", Path: "/var/lib/brood/home/.claude/.credentials.json"},
			},
			{
				Provider: "muse_code", Console: "Meta", Importable: true,
				OAuth: &externalLogin{Tool: "muse", Command: "muse login", Label: "Meta subscription", Path: "/var/lib/brood/home/.config/muse/auth.json"},
			},
			{
				Provider: "antigravity", Console: "Antigravity", Importable: true,
				OAuth: &externalLogin{Tool: "agy", Command: "agy auth login", Label: "Antigravity CLI", Path: "/var/lib/brood/home/.config/agy/auth.json"},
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
// Remotely, API keys go through `brood login`, while every CLI-only provider
// directs the user to sign in on the daemon's own machine — never copying host
// credential files.
func TestRemoteSetupGuideNeverOffersHostCredentialCopying(t *testing.T) {
	guide := setupGuideFor(remoteTestReport(), true)

	for _, forbidden := range []string{
		"export ANTHROPIC_API_KEY",
		"export FIREWORKS_API_KEY",
		"run `codex login`",
		"run `claude auth login`",
		"run `muse login`",
		"run `agy auth login`",
		"brood login codex",
		"brood login claude_code",
		"brood login muse_code",
		"brood login antigravity",
		"copies this machine's",
	} {
		if strings.Contains(guide, forbidden) {
			t.Fatalf("remote guide contains forbidden host-action or copy wording %q:\n%s", forbidden, guide)
		}
	}
	for _, want := range []string{
		"brood login anthropic",
		"brood login fireworks",
		"brood login xai",
		"on the daemon: `codex login`",
		"on the daemon: `claude auth login`",
		"on the daemon: `muse login`",
		"on the daemon: `agy auth login`",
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
	for _, want := range []string{"export ANTHROPIC_API_KEY=…", "run `codex login`", "run `claude auth login`", "run `muse login`", "run `agy auth login`"} {
		if !strings.Contains(guide, want) {
			t.Fatalf("local guide is missing %q\n%s", want, guide)
		}
	}
	if strings.Contains(guide, "Checked on the daemon's machine") {
		t.Fatal("local guide used the remote summary")
	}
}

// Even if a legacy daemon reports a provider with both an API key and an OAuth
// entry marked Importable: true, the remote guide shows `brood login <provider>`
// for the API key and `on the daemon: <cmd>` for the CLI login — never offering
// to copy this machine's login.
func TestRemoteGuideShowsDaemonSideLoginForDualProviderWithoutCopying(t *testing.T) {
	report := &authReport{
		StorePath: "/var/lib/brood/auth.json",
		Store:     "missing",
		Providers: []providerStatus{
			{
				Provider: "claude_code", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys", Importable: true,
				OAuth: &externalLogin{Tool: "claude", Command: "claude auth login", Label: "Claude subscription", Path: "/var/lib/brood/home/.claude/.credentials.json"},
			},
		},
	}
	guide := setupGuideFor(report, true)
	if strings.Contains(guide, "copies this machine's") {
		t.Fatalf("remote guide must never offer copying host logins:\n%s", guide)
	}
	for _, want := range []string{"brood login claude_code", "API key · console.anthropic.com/settings/keys", "on the daemon: `claude auth login`"} {
		if !strings.Contains(guide, want) {
			t.Fatalf("remote guide is missing %q:\n%s", want, guide)
		}
	}

	// xAI is API-key-only remotely and never advertises a host login copy.
	remoteGuide := setupGuideFor(remoteTestReport(), true)
	if !strings.Contains(remoteGuide, "brood login xai") || !strings.Contains(remoteGuide, "API key · console.x.ai") {
		t.Fatalf("remote guide is missing API-key-only xAI row:\n%s", remoteGuide)
	}
	if strings.Contains(strings.ToLower(remoteGuide), "grok") {
		t.Fatalf("remote guide must not advertise grok login for xAI:\n%s", remoteGuide)
	}
}

// Brood Agent never reads or copies any vendor CLI's credential file from the
// terminal's host machine, so zero providers are registered in hostForeignLogins
// and importableRemotely always returns false even against an older daemon.
func TestNoProviderIsHostForeignOrImportableRemotely(t *testing.T) {
	if logins := hostForeignLogins(); len(logins) != 0 {
		t.Fatalf("hostForeignLogins() must be empty, got %+v", logins)
	}

	legacyReport := remoteTestReport()
	legacyReport.Providers = append(legacyReport.Providers, providerStatus{
		Provider:   "xai",
		Env:        "XAI_API_KEY",
		Console:    "console.x.ai",
		Importable: true,
		OAuth:      &externalLogin{Tool: "grok", Command: "brood login xai", Label: "xAI device sign-in"},
	})

	for _, provider := range []string{"claude_code", "muse_code", "codex", "antigravity", "xai", "anthropic"} {
		if login, ok := hostForeignLoginFor(provider); ok {
			t.Fatalf("%s must not have a host foreign login, got %+v", provider, login)
		}
		if importableRemotely(legacyReport, provider) {
			t.Fatalf("%s must not be remotely importable even when an older daemon sets Importable: true", provider)
		}
		if importableRemotely(nil, provider) {
			t.Fatalf("%s must not be remotely importable when report is nil", provider)
		}
	}
}

// Remotely, `pickProvider` lists only storable API-key providers — never
// subscription/CLI providers and never "copies this machine's login".
func TestRemoteProviderPickerListsOnlyStorableProviders(t *testing.T) {
	report := remoteTestReport()
	for _, status := range report.storable() {
		if status.Provider == "codex" || status.Provider == "claude_code" || status.Provider == "muse_code" || status.Provider == "antigravity" {
			t.Fatalf("%s should not be storable", status.Provider)
		}
	}

	gateStdin(t, "1\n")
	var picked string
	stderr := captureStderr(t, func() {
		picked = pickProvider(report, true)
	})
	if picked != "anthropic" {
		t.Fatalf("pickProvider(report, true) = %q, want %q", picked, "anthropic")
	}
	for _, forbidden := range []string{"Claude Code", "Muse Code", "Codex", "Antigravity", "copies this machine's login"} {
		if strings.Contains(stderr, forbidden) {
			t.Fatalf("remote provider picker listed forbidden entry %q:\n%s", forbidden, stderr)
		}
	}
}

// xAI is API-key-only: even against an older remote daemon that still sends
// Importable: true + OAuth for xai and with a legacy ~/.grok/auth.json on disk,
// the client ignores the file and uses the standard API-key login path.
func TestHostImportIgnoresGrokAuthFileForXai(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("GROK_HOME", filepath.Join(dir, ".grok"))
	t.Setenv("CODEX_HOME", filepath.Join(dir, ".codex"))
	t.Setenv("CLAUDE_CONFIG_DIR", filepath.Join(dir, ".claude"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(dir, ".config"))
	t.Setenv("MUSE_AUTH_PATH", "")
	if err := os.MkdirAll(filepath.Join(dir, ".grok"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".grok", "auth.json"), []byte(`{"token":"legacy"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	legacyReport := &authReport{
		StorePath: "/var/lib/brood/auth.json",
		Store:     "missing",
		Providers: []providerStatus{
			{
				Provider:   "xai",
				Env:        "XAI_API_KEY",
				Console:    "console.x.ai",
				Importable: true,
				OAuth:      &externalLogin{Tool: "grok", Command: "brood login xai", Label: "xAI device sign-in"},
			},
			{
				Provider:   "codex",
				Console:    "ChatGPT",
				Importable: true,
				OAuth:      &externalLogin{Tool: "codex", Command: "codex login", Label: "ChatGPT subscription"},
			},
		},
	}

	restoreTerminal := interactiveTerminal
	interactiveTerminal = func() bool { return false }
	t.Cleanup(func() { interactiveTerminal = restoreTerminal })

	messages := make(chan protocolMessage, 8)
	writer := &callResponder{t: t, messages: messages, authReport: legacyReport}
	b := &backend{
		auth:     legacyReport,
		remote:   true,
		messages: messages,
		stdin:    writer,
		pending:  make(map[string]requestContext),
	}

	var code int
	stderr := captureStderr(t, func() {
		code = runLogin(b, loginRequest{provider: "xai"})
	})
	if code != 1 {
		t.Fatalf("remote xai login without key exited %d, want 1 (stderr=%q)", code, stderr)
	}
	if !strings.Contains(stderr, "pass --api-key - to read the key from stdin") {
		t.Fatalf("remote xai login should reach API-key prompt, got %q", stderr)
	}
	if containsMethod(writer.methods(), "auth.import") {
		t.Fatalf("remote xai login must never call auth.import: %v", writer.methods())
	}

	gateStdin(t, "xai-remote-key\n")
	if code := runLogin(b, loginRequest{provider: "xai", keyFromFile: "-"}); code != 0 {
		t.Fatalf("remote xai login with --api-key - exited %d, want 0", code)
	}
	var params map[string]string
	if err := json.Unmarshal(writer.paramsFor("auth.set"), &params); err != nil {
		t.Fatalf("decode auth.set params: %v", err)
	}
	if params["provider"] != "xai" || params["key"] != "xai-remote-key" {
		t.Fatalf("auth.set params = %#v, want provider=xai key=xai-remote-key", params)
	}
}

// Even when host vendor credential files exist on disk and a legacy remote
// daemon still reports Importable: true and OAuth.Path, `brood login` for any
// CLI-boundary provider never calls `auth.import`, never reads host credential
// files, and prints actionable daemon-side login guidance.
func TestRemoteLoginForCLIProvidersNeverCallsAuthImport(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("HOME", dir)
	t.Setenv("CLAUDE_CONFIG_DIR", filepath.Join(dir, ".claude"))
	t.Setenv("CODEX_HOME", filepath.Join(dir, ".codex"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(dir, ".config"))
	t.Setenv("MUSE_AUTH_PATH", filepath.Join(dir, ".config", "muse", "auth.json"))

	for _, rel := range []string{
		filepath.Join(".claude", ".credentials.json"),
		filepath.Join(".codex", "auth.json"),
		filepath.Join(".config", "muse", "auth.json"),
	} {
		full := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(`{"token":"host-secret"}`), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	cases := []struct {
		provider  string
		want      []string
		forbidden []string
	}{
		{
			provider: "claude_code",
			want: []string{
				"Claude Code",
				"daemon's machine",
				"does not copy",
				"brood daemon install claude",
				"claude auth login",
			},
			forbidden: []string{".credentials.json", "auth.import", "Copied this machine's"},
		},
		{
			provider: "muse_code",
			want: []string{
				"Muse Code",
				"daemon's machine",
				"does not copy",
				"muse login",
			},
			forbidden: []string{"muse/auth.json", "auth.import", "brood daemon install", "Copied this machine's"},
		},
		{
			provider: "codex",
			want: []string{
				"Codex",
				"daemon's machine",
				"does not copy",
				"brood daemon install codex",
				"codex login --device-auth",
			},
			forbidden: []string{".codex/auth.json", "auth.import", "Copied this machine's"},
		},
		{
			provider: "antigravity",
			want: []string{
				"Antigravity",
				"daemon's machine",
				"does not copy",
				"agy auth login",
			},
			forbidden: []string{"agy/auth.json", "auth.import", "brood daemon install", "Copied this machine's"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.provider, func(t *testing.T) {
			legacyReport := remoteTestReport()
			messages := make(chan protocolMessage, 8)
			writer := &callResponder{t: t, messages: messages, authReport: legacyReport}
			b := &backend{
				auth:     legacyReport,
				remote:   true,
				messages: messages,
				stdin:    writer,
				pending:  make(map[string]requestContext),
			}

			var code int
			stderr := captureStderr(t, func() {
				code = runLogin(b, loginRequest{provider: tc.provider})
			})
			if code != 2 {
				t.Fatalf("remote %s login exited %d, want 2 (stderr=%q)", tc.provider, code, stderr)
			}
			if containsMethod(writer.methods(), "auth.import") || containsMethod(writer.methods(), "auth.set") {
				t.Fatalf("remote %s login must never call auth.import or auth.set: %v", tc.provider, writer.methods())
			}
			for _, want := range tc.want {
				if !strings.Contains(stderr, want) {
					t.Fatalf("remote %s login notice missing %q:\n%s", tc.provider, want, stderr)
				}
			}
			for _, forbidden := range tc.forbidden {
				if strings.Contains(stderr, forbidden) {
					t.Fatalf("remote %s login notice contained forbidden %q:\n%s", tc.provider, forbidden, stderr)
				}
			}
		})
	}
}

// Only CLIs the daemon actually executes are installable. Offering an install
// for a provider that never runs a binary would download software for nothing.
func TestOnlyExecutedCLIsAreInstallable(t *testing.T) {
	if !installableCLI("claude") || !installableCLI("claude-code") {
		t.Fatal("claude must be installable under its common names")
	}
	if !installableCLI("codex") || !installableCLI("codex-cli") || !installableCLI("openai-codex") {
		t.Fatal("codex must be installable under its common names")
	}
	for _, name := range []string{"grok", "muse", "agy", "node", ""} {
		if installableCLI(name) {
			t.Fatalf("%q must not be installable", name)
		}
	}
}

func TestOAuthOnlyLoginNoticeForCLIProvidersLocalAndRemote(t *testing.T) {
	cases := []struct {
		provider   string
		status     providerStatus
		localWant  []string
		remoteWant []string
	}{
		{
			provider: "codex",
			status: providerStatus{
				Provider: "codex",
				OAuth: &externalLogin{
					Tool:    "codex",
					Command: "codex login",
					Label:   "ChatGPT subscription (Codex CLI)",
					Path:    "/legacy/path/.codex/auth.json",
				},
			},
			localWant:  []string{"codex login", "invokes the `codex` CLI directly"},
			remoteWant: []string{"daemon's machine", "does not copy", "brood daemon install codex", "codex login --device-auth"},
		},
		{
			provider: "claude_code",
			status: providerStatus{
				Provider: "claude_code",
				OAuth: &externalLogin{
					Tool:    "claude",
					Command: "claude auth login",
					Label:   "Claude subscription",
					Path:    "/legacy/path/.claude/.credentials.json",
				},
			},
			localWant:  []string{"claude auth login", "invokes the `claude` CLI directly"},
			remoteWant: []string{"daemon's machine", "does not copy", "brood daemon install claude", "claude auth login"},
		},
		{
			provider: "muse_code",
			status: providerStatus{
				Provider: "muse_code",
				OAuth: &externalLogin{
					Tool:    "muse",
					Command: "muse login",
					Label:   "Meta subscription",
					Path:    "/legacy/path/.config/muse/auth.json",
				},
			},
			localWant:  []string{"muse login", "invokes the `muse` CLI directly"},
			remoteWant: []string{"daemon's machine", "does not copy", "Run `muse login` on the daemon host."},
		},
		{
			provider: "antigravity",
			status: providerStatus{
				Provider: "antigravity",
				OAuth: &externalLogin{
					Tool:    "agy",
					Command: "agy auth login",
					Label:   "Antigravity CLI",
					Path:    "/legacy/path/.config/agy/auth.json",
				},
			},
			localWant:  []string{"agy auth login", "invokes the `agy` CLI directly"},
			remoteWant: []string{"daemon's machine", "does not copy", "Run `agy auth login` on the daemon host."},
		},
	}

	for _, tc := range cases {
		t.Run(tc.provider, func(t *testing.T) {
			local := oauthOnlyLoginNotice(tc.provider, tc.status, false)
			if strings.Contains(local, "writes to") || strings.Contains(local, "/legacy/path/") {
				t.Fatalf("local %s login notice leaked credential path:\n%s", tc.provider, local)
			}
			for _, want := range tc.localWant {
				if !strings.Contains(local, want) {
					t.Fatalf("local %s login notice missing %q:\n%s", tc.provider, want, local)
				}
			}

			remote := oauthOnlyLoginNotice(tc.provider, tc.status, true)
			if strings.Contains(remote, "then start brood again") || strings.Contains(remote, "/legacy/path/") {
				t.Fatalf("remote %s login notice leaked local guidance or path:\n%s", tc.provider, remote)
			}
			for _, want := range tc.remoteWant {
				if !strings.Contains(remote, want) {
					t.Fatalf("remote %s login notice missing %q:\n%s", tc.provider, want, remote)
				}
			}
		})
	}
}
