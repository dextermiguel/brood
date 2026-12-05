package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// hostForeignLogin is a credential file another vendor's CLI wrote on THIS
// machine — the one the terminal runs on, which is not necessarily the one the
// daemon runs on.
//
// Import exists for exactly that gap. `codex login` authenticates the machine
// it runs on; when the daemon is a container, no amount of logging in beside
// the terminal will ever produce a credential the daemon can see. So the
// terminal reads the file it already has and sends it over the authenticated
// connection.
type hostForeignLogin struct {
	provider string
	tool     string
	// command is what the user runs on this machine to create the file.
	command string
	// path resolves the file's location, honouring the vendor's own
	// environment overrides so a relocated home is not reported as "missing".
	path func() string
	// keychain marks a provider whose credential is not a file on this
	// platform, so the failure can say so instead of "not found".
	keychain func() (bool, string)
}

func hostHome() string {
	if home, err := os.UserHomeDir(); err == nil {
		return home
	}
	return os.Getenv("HOME")
}

func hostDir(variable, fallback string) string {
	if dir := strings.TrimSpace(os.Getenv(variable)); dir != "" {
		return dir
	}
	return filepath.Join(hostHome(), fallback)
}

func hostForeignLogins() []hostForeignLogin {
	return []hostForeignLogin{
		{
			provider: "codex",
			tool:     "codex",
			command:  "codex login",
			path:     func() string { return filepath.Join(hostDir("CODEX_HOME", ".codex"), "auth.json") },
		},
		{
			provider: "xai",
			tool:     "grok",
			command:  "brood login xai (or `grok login`)",
			path:     func() string { return filepath.Join(hostDir("GROK_HOME", ".grok"), "auth.json") },
		},
		{
			provider: "claude_code",
			tool:     "claude",
			command:  "claude auth login",
			path: func() string {
				return filepath.Join(hostDir("CLAUDE_CONFIG_DIR", ".claude"), ".credentials.json")
			},
			// On macOS Claude Code keeps the subscription credential in the
			// login keychain, so there is no file to copy. Saying that is the
			// difference between an actionable message and a wrong one.
			keychain: func() (bool, string) {
				if runtime.GOOS != "darwin" {
					return false, ""
				}
				return true, "Claude Code stores this credential in the macOS Keychain, not in a file, so it\n" +
					"cannot be copied to the daemon. Run `claude setup-token` to mint a long-lived\n" +
					"token and store it on the daemon with `brood login anthropic` instead."
			},
		},
		{
			provider: "muse_code",
			tool:     "muse",
			command:  "muse login",
			path: func() string {
				if override := strings.TrimSpace(os.Getenv("MUSE_AUTH_PATH")); override != "" {
					return override
				}
				return filepath.Join(hostDir("XDG_CONFIG_HOME", ".config"), "muse", "auth.json")
			},
		},
	}
}

func hostForeignLoginFor(provider string) (hostForeignLogin, bool) {
	for _, login := range hostForeignLogins() {
		if login.provider == provider {
			return login, true
		}
	}
	return hostForeignLogin{}, false
}

// importHostLogin copies this machine's credential for provider to the daemon.
func importHostLogin(b *backend, provider string) int {
	login, known := hostForeignLoginFor(provider)
	if !known {
		fmt.Fprintf(os.Stderr, "brood login: %s has no importable login\n", providerLabel(provider))
		return 2
	}

	path := login.path()
	contents, err := os.ReadFile(path)
	if err != nil {
		if keychain, explanation := loginKeychainNote(login); keychain {
			fmt.Fprintf(os.Stderr, "%s\n", explanation)
			return 1
		}
		fmt.Fprintf(os.Stderr, "brood login: no %s login found on this machine.\n\n", login.tool)
		fmt.Fprintf(os.Stderr, "  Looked for: %s\n", path)
		fmt.Fprintf(os.Stderr, "  Create it:  %s\n\n", login.command)
		fmt.Fprintf(os.Stderr, "Then run `brood login %s` again to copy it to the daemon.\n", provider)
		return 1
	}
	if len(strings.TrimSpace(string(contents))) == 0 {
		fmt.Fprintf(os.Stderr, "brood login: %s is empty; run `%s` again.\n", path, login.command)
		return 1
	}

	result, err := b.call("auth.import",
		map[string]string{"provider": provider, "contents": string(contents)}, 20*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood login:", err)
		return 1
	}
	response, err := decodeAuthResponse(result)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood login:", err)
		return 1
	}
	if response.Auth != nil {
		b.auth = response.Auth
	}

	where := "the daemon"
	if b.remote {
		where = "the remote daemon at " + b.gateway.Address
	}
	fmt.Fprintf(os.Stderr, "Copied this machine's %s login to %s.\n", login.tool, where)

	// Report what the daemon now resolves rather than assuming the copy
	// worked: an expired token imports fine and still cannot authenticate.
	if status, ok := response.Auth.provider(provider); ok {
		if status.Configured {
			fmt.Fprintf(os.Stderr, "%s is ready — %s.\n", providerLabel(provider), sourceLabel(status))
		} else {
			fmt.Fprintf(os.Stderr, "\nThe daemon still cannot use it: %s\n", status.Detail)
			// A credential the daemon holds but cannot use has two very
			// different causes, and the wrong advice wastes real time:
			// either the token is stale (fix it here and re-import) or the
			// provider's CLI is absent over there (install it there).
			if cli, needed := missingDaemonCLI(login, status); needed {
				fmt.Fprintf(os.Stderr, "\nThe credential copied fine — the daemon is missing the `%s` command.\n", cli)
				fmt.Fprintf(os.Stderr, "Install it on the daemon with:\n\n  brood daemon install %s\n", cli)
			} else {
				fmt.Fprintf(os.Stderr, "Refresh the login on this machine with `%s`, then import again.\n", login.command)
			}
			return 1
		}
	}
	if response.DefaultModel != nil {
		fmt.Fprintf(os.Stderr, "%s selected.\n", response.DefaultModel.Model)
	}
	return 0
}

// missingDaemonCLI reports the CLI a daemon needs before it can use a
// credential it already holds. The daemon says so in plain words rather than a
// code, so match on its own phrasing and only for a provider that actually has
// an installable CLI — never guess an install as the cure for a stale token.
func missingDaemonCLI(login hostForeignLogin, status providerStatus) (string, bool) {
	installer, installable := lookupInstallableCLI(login.tool)
	if !installable {
		return "", false
	}
	detail := strings.ToLower(status.Detail)
	if strings.Contains(detail, "is not installed") || strings.Contains(detail, "install the") {
		return installer.name, true
	}
	return "", false
}

func loginKeychainNote(login hostForeignLogin) (bool, string) {
	if login.keychain == nil {
		return false, ""
	}
	return login.keychain()
}

// importableRemotely reports whether the daemon accepts an import for provider.
// The daemon is the authority — it knows its own build — so its report is used
// when it carries the field, and the client's own list is only the fallback for
// an older daemon that does not report it.
func importableRemotely(report *authReport, provider string) bool {
	if status, ok := report.provider(provider); ok && status.Importable {
		return true
	}
	_, known := hostForeignLoginFor(provider)
	return known
}

// hostLoginSummary describes the logins this machine could hand to a daemon, so
// setup can offer them instead of making the user discover them.
func hostLoginSummary() string {
	var out strings.Builder
	for _, login := range hostForeignLogins() {
		path := login.path()
		if _, err := os.Stat(path); err != nil {
			continue
		}
		out.WriteString(fmt.Sprintf("  %-14s brood login %s\n", login.tool, login.provider))
	}
	if out.Len() == 0 {
		return ""
	}
	return "This machine has logins the daemon could use:\n" + out.String()
}

// encodeForImport is used by tests to build vendor-shaped fixtures.
func encodeForImport(document map[string]any) string {
	encoded, err := json.Marshal(document)
	if err != nil {
		return "{}"
	}
	return string(encoded)
}
