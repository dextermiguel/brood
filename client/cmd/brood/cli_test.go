package main

import (
	"strings"
	"testing"
)

func TestParseArgs(t *testing.T) {
	cases := []struct {
		name  string
		args  []string
		kind  commandKind
		check func(*testing.T, command)
	}{
		{name: "no arguments opens the terminal", args: nil, kind: commandTerminal},
		{name: "help", args: []string{"--help"}, kind: commandHelp},
		{name: "short help", args: []string{"-h"}, kind: commandHelp},
		{name: "bare login", args: []string{"login"}, kind: commandLogin},
		{
			name: "login with a provider",
			args: []string{"login", "anthropic"},
			kind: commandLogin,
			check: func(t *testing.T, parsed command) {
				if parsed.login.provider != "anthropic" {
					t.Fatalf("provider = %q", parsed.login.provider)
				}
			},
		},
		{
			name: "login reading the key from stdin",
			args: []string{"login", "openai", "--api-key", "-"},
			kind: commandLogin,
			check: func(t *testing.T, parsed command) {
				if parsed.login.provider != "openai" || parsed.login.keyFromFile != "-" {
					t.Fatalf("parsed = %+v", parsed.login)
				}
			},
		},
		{
			name: "logout",
			args: []string{"logout", "xai"},
			kind: commandLogout,
			check: func(t *testing.T, parsed command) {
				if parsed.login.provider != "xai" {
					t.Fatalf("provider = %q", parsed.login.provider)
				}
			},
		},
		{name: "auth status", args: []string{"auth", "status"}, kind: commandAuthStatus},
		{
			name: "exec with a prompt",
			args: []string{"exec", "write hello.txt"},
			kind: commandExec,
			check: func(t *testing.T, parsed command) {
				if parsed.exec.prompt != "write hello.txt" {
					t.Fatalf("prompt = %q", parsed.exec.prompt)
				}
				if parsed.exec.permissionMode != "allow_all" {
					t.Fatalf("permission mode = %q", parsed.exec.permissionMode)
				}
			},
		},
		{
			name: "daemon status",
			args: []string{"daemon", "status"},
			kind: commandDaemon,
			check: func(t *testing.T, parsed command) {
				if parsed.daemonAction != "status" {
					t.Fatalf("daemon action = %q", parsed.daemonAction)
				}
			},
		},
		{
			name: "agent flag",
			args: []string{"--agent", "agent-123"},
			kind: commandTerminal,
			check: func(t *testing.T, parsed command) {
				if parsed.agentID != "agent-123" {
					t.Fatalf("agentID = %q", parsed.agentID)
				}
			},
		},
		{
			name: "inline and agent= flag",
			args: []string{"--inline", "--agent=agent-456"},
			kind: commandTerminal,
			check: func(t *testing.T, parsed command) {
				if !parsed.inline || parsed.agentID != "agent-456" {
					t.Fatalf("parsed = %+v", parsed)
				}
			},
		},
		{
			name: "auth status as json",
			args: []string{"auth", "status", "--json"},
			kind: commandAuthStatus,
			check: func(t *testing.T, parsed command) {
				if !parsed.asJSON {
					t.Fatal("--json was not parsed")
				}
			},
		},
	}

	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			parsed, err := parseArgs(testCase.args)
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if parsed.kind != testCase.kind {
				t.Fatalf("kind = %v, want %v", parsed.kind, testCase.kind)
			}
			if testCase.check != nil {
				testCase.check(t, parsed)
			}
		})
	}
}

// A mistyped command must not silently open the terminal, because the gate and
// the setup guide are what a confused user needs to see.
func TestParseArgsRejectsUnusableInput(t *testing.T) {
	for _, args := range [][]string{
		{"nonsense"},
		{"web"},
		{"login", "--api-key"},
		{"login", "openai", "--api-key", "key.txt"},
		{"login", "openai", "extra"},
		{"login", "--unknown"},
		{"logout"},
		{"logout", "a", "b"},
		{"auth"},
		{"auth", "list"},
		{"auth", "status", "--verbose"},
		{"daemon"},
		{"daemon", "start"},
		{"daemon", "status", "extra"},
		{"exec", "--timeout", "nope"},
	} {
		if _, err := parseArgs(args); err == nil {
			t.Fatalf("parseArgs(%q) should have failed", args)
		}
	}
}

// The usage text is the documented entry point for setup, so it has to keep
// naming every provider and the resolution order the UI reports.
func TestUsageDocumentsProvidersAndPrecedence(t *testing.T) {
	for _, want := range []string{
		"brood login",
		"brood auth status",
		"brood daemon status",
		"ANTHROPIC_API_KEY",
		"OPENAI_API_KEY",
		"OPENROUTER_API_KEY",
		"XAI_API_KEY",
		"codex login",
		"BROOD_STATE_DIR",
		"another tool's login",
		"FIREWORKS_API_KEY",
		"TYPESAFE_API_KEY",
		"console.typesafe.ai",
		"brood daemon local",
		"brood daemon connect",
		"brood --local",
		"brood exec",
	} {
		if !strings.Contains(usage, want) {
			t.Fatalf("usage is missing %q", want)
		}
	}
}

// The help text is the whole interface for anyone — or anything — driving
// Brood Agent without reading its source, so a claim in it is a contract. This
// pins the two that are easiest to get wrong by drift.
func TestUsageDescribesTheCommandSurfaceAccurately(t *testing.T) {
	installLine := usage[strings.Index(usage, "Installable:"):]
	installLine = installLine[:strings.Index(installLine, "\n")]
	for _, name := range installableCLINames() {
		if !strings.Contains(installLine, name) {
			t.Fatalf("usage does not name %q as installable: %q", name, installLine)
		}
	}
	for _, notInstallable := range []string{"grok"} {
		if strings.Contains(installLine, notInstallable) {
			t.Fatalf("usage advertises %q as installable: %q", notInstallable, installLine)
		}
	}

	// Every provider the daemon actually knows has to appear, or an agent
	// reading --help cannot discover it.
	for _, provider := range []string{"anthropic", "openai", "google", "vertex", "openrouter", "teamorouter", "fireworks", "tinfoil", "xai", "codex", "claude_code", "muse_code", "ollama", "llamacpp"} {
		if !strings.Contains(usage, provider) {
			t.Fatalf("usage is missing provider %q", provider)
		}
	}

	// CLI-boundary providers must sign in on the daemon's machine; help text
	// must never claim Brood copies vendor CLI credential files from the host.
	for _, want := range []string{
		"never copies vendor CLI credential files",
		"directly on the daemon's machine for CLI-boundary providers",
		"codex login --device-auth",
	} {
		if !strings.Contains(usage, want) {
			t.Fatalf("usage is missing %q", want)
		}
	}
	for _, forbidden := range []string{
		"copies THIS machine's existing login file",
		"For importable providers",
		"importable logins",
		"any imported login",
		".credentials.json",
	} {
		if strings.Contains(usage, forbidden) {
			t.Fatalf("usage must not advertise host credential copying (%q)", forbidden)
		}
	}
}
