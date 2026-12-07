package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/term"
)

type loginRequest struct {
	provider    string
	keyFromFile string // "-" reads the key from stdin, for scripted setup.
}

type authResponse struct {
	Auth         *authReport `json:"auth"`
	Error        string      `json:"error"`
	Provider     string      `json:"provider"`
	DefaultModel *struct {
		Provider string `json:"provider"`
		Model    string `json:"model"`
	} `json:"default_model"`
}

// Expected key prefixes, used as a warning only. A hard reject would refuse
// legitimate keys the moment a provider changes its format, and it still cannot
// catch a revoked key -- the live probe does that.
var keyPrefixes = map[string]string{
	"anthropic":   "sk-ant-",
	"openai":      "sk-",
	"google":      "AIza",
	"openrouter":  "sk-or-",
	"teamorouter": "sk-teamo-",
	"xai":         "xai-",
	"fireworks":   "fw_",
}

// call issues one protocol request and waits for its response. It is only valid
// before the terminal starts consuming b.messages; anything that arrives while
// waiting is requeued so the view still receives boot-time events.
func (b *backend) call(method string, params any, timeout time.Duration) (json.RawMessage, error) {
	if err := b.request(method, params); err != nil {
		return nil, err
	}
	b.writeMu.Lock()
	id := strconv.Itoa(b.nextID)
	b.writeMu.Unlock()

	timer := time.NewTimer(timeout)
	defer timer.Stop()
	var stashed []protocolMessage
	for {
		message, queued := b.popRequeued()
		if !queued {
			var ok bool
			select {
			case message, ok = <-b.messages:
				if !ok {
					b.requeue(stashed)
					return nil, fmt.Errorf("the backend exited before answering %s", method)
				}
			case <-timer.C:
				b.requeue(stashed)
				return nil, fmt.Errorf("timed out waiting for %s", method)
			}
		}
		if message.Type == "response" && message.ID == id {
			b.takeRequest(id)
			b.requeue(stashed)
			return message.Result, nil
		}
		if message.Type == "error" && (message.ID == "" || message.ID == id) {
			b.takeRequest(id)
			b.requeue(stashed)
			reason := strings.TrimSpace(message.Error)
			if reason == "" {
				reason = "backend returned an error"
			}
			return nil, fmt.Errorf("%s failed: %s", method, reason)
		}
		stashed = append(stashed, message)
	}
}

// requeue returns messages consumed while waiting for a response. Boot calls and
// the TUI drain this small in-memory prefix before reading the live protocol
// channel, so a closed or abandoned backend never leaves a sender goroutine.
func (b *backend) requeue(messages []protocolMessage) {
	if len(messages) == 0 {
		return
	}
	b.requeueMu.Lock()
	defer b.requeueMu.Unlock()
	queued := make([]protocolMessage, 0, len(messages)+len(b.requeued))
	queued = append(queued, messages...)
	queued = append(queued, b.requeued...)
	b.requeued = queued
}

func (b *backend) popRequeued() (protocolMessage, bool) {
	b.requeueMu.Lock()
	defer b.requeueMu.Unlock()
	if len(b.requeued) == 0 {
		return protocolMessage{}, false
	}
	message := b.requeued[0]
	b.requeued[0] = protocolMessage{}
	b.requeued = b.requeued[1:]
	return message, true
}

func decodeAuthResponse(result json.RawMessage) (authResponse, error) {
	var response authResponse
	if err := json.Unmarshal(result, &response); err != nil {
		return authResponse{}, err
	}
	if response.Error != "" {
		return response, fmt.Errorf("%s", response.Error)
	}
	return response, nil
}

func fetchAuthReport(b *backend) (*authReport, error) {
	result, err := b.call("auth.status", nil, 15*time.Second)
	if err != nil {
		return nil, err
	}
	response, err := decodeAuthResponse(result)
	if err != nil {
		return nil, err
	}
	if response.Auth == nil {
		return nil, fmt.Errorf("the backend reported no credential status")
	}
	return response.Auth, nil
}

func runAuthStatus(b *backend, asJSON bool) int {
	report, err := fetchAuthReport(b)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood auth status:", err)
		return 1
	}
	if asJSON {
		normalized := *report
		normalized.ForeignLogins = []foreignLogin{}
		if len(report.Providers) > 0 {
			normalized.Providers = report.providers()
		}
		encoded, err := json.MarshalIndent(&normalized, "", "  ")
		if err != nil {
			fmt.Fprintln(os.Stderr, "brood auth status:", err)
			return 1
		}
		fmt.Println(string(encoded))
		return 0
	}
	fmt.Print(renderAuthStatus(report))
	if !report.Configured {
		return 1
	}
	return 0
}

func runLogin(b *backend, request loginRequest) int {
	report, err := fetchAuthReport(b)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood login:", err)
		return 1
	}

	provider := request.provider
	if provider == "" {
		if request.keyFromFile != "" {
			fmt.Fprintln(os.Stderr, "brood login: name a provider when reading a key from stdin")
			return 2
		}
		provider = pickProvider(report, b.remote)
		if provider == "" {
			return 1
		}
	}

	status, known := report.provider(provider)
	if !known {
		fmt.Fprintf(os.Stderr, "brood login: unknown provider %q\n", provider)
		fmt.Fprint(os.Stderr, renderAuthStatus(report))
		return 2
	}
	if status.Env == "" {
		fmt.Fprint(os.Stderr, oauthOnlyLoginNotice(provider, status, b.remote))
		return 2
	}

	// A provider can have both ways in. Naming the OAuth flow here means a user
	// never has to hunt for an API key they did not need.
	if status.OAuth != nil && !status.Configured {
		fmt.Fprintf(os.Stderr, "\n%s can also sign in with OAuth: run `%s`.\n",
			providerLabel(provider), status.OAuth.Command)
	}

	key, err := readKey(provider, status, request)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood login:", err)
		return 1
	}
	if key == "" && !isLocalProvider(provider) {
		fmt.Fprintln(os.Stderr, "brood login: no key entered")
		return 1
	}
	if prefix, ok := keyPrefixes[provider]; ok && !strings.HasPrefix(key, prefix) {
		fmt.Fprintf(os.Stderr, "Warning: %s keys usually start with %q. Storing it anyway.\n",
			providerLabel(provider), prefix)
	}

	result, err := b.call("auth.set", map[string]string{"provider": provider, "key": key}, 15*time.Second)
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
		if isLocalProvider(provider) {
			fmt.Fprintf(os.Stderr, "Stored the %s host in %s.\n",
				providerLabel(provider), response.Auth.StorePath)
		} else {
			fmt.Fprintf(os.Stderr, "Stored the %s key in %s (readable only by you).\n",
				providerLabel(provider), response.Auth.StorePath)
		}
	}
	if response.DefaultModel != nil {
		fmt.Fprintf(os.Stderr, "%s is ready — %s selected.\n",
			providerLabel(provider), response.DefaultModel.Model)
	}
	return 0
}

func runLogout(b *backend, provider string) int {
	if provider == "" {
		fmt.Fprintln(os.Stderr, "brood logout: name a provider")
		return 2
	}
	result, err := b.call("auth.delete", map[string]string{"provider": provider}, 15*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood logout:", err)
		return 1
	}
	response, err := decodeAuthResponse(result)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood logout:", err)
		return 1
	}
	if provider == "codex" {
		fmt.Fprintln(os.Stderr, "Signed out of the Codex CLI on the daemon host (`codex logout`); this affects every `codex` use on that machine.")
	} else {
		fmt.Fprintf(os.Stderr, "Removed the stored %s key.\n", providerLabel(provider))
	}
	// Say what was not touched, so a still-working provider is not a surprise.
	if status, ok := response.Auth.provider(provider); ok && status.Configured {
		fmt.Fprintf(os.Stderr, "%s is still configured from %s; that source is unchanged.\n",
			providerLabel(provider), sourceLabel(status))
	}
	return 0
}

// pickProvider is the plain-text provider picker. It shows the same badges the
// terminal will, so the credential in use is never a mystery.
//
// Only storable providers (API keys and local host URLs) are listed, both
// locally and remotely — CLI-boundary subscription providers sign in directly
// on the daemon's machine rather than copying host credential files.
func pickProvider(report *authReport, _ bool) string {
	choices := report.storable()
	if len(choices) == 0 {
		return ""
	}
	fmt.Fprintln(os.Stderr, "\nWhich provider?")
	labels := []string{}
	for _, status := range choices {
		labels = append(labels, providerLabel(status.Provider))
	}
	width := columnWidth(labels...)
	for i, status := range choices {
		fmt.Fprintf(os.Stderr, "  %d. %s  %s\n", i+1, padRight(labels[i], width), statusBadge(status))
	}
	fmt.Fprintf(os.Stderr, "\nNumber [1-%d]: ", len(choices))

	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && line == "" {
		return ""
	}
	index, err := strconv.Atoi(strings.TrimSpace(line))
	if err != nil || index < 1 || index > len(choices) {
		fmt.Fprintln(os.Stderr, "Not a listed choice.")
		return ""
	}
	return choices[index-1].Provider
}

func readKey(provider string, status providerStatus, request loginRequest) (string, error) {
	if request.keyFromFile == "-" {
		key, err := io.ReadAll(os.Stdin)
		if err != nil {
			return "", err
		}
		return strings.TrimSpace(string(key)), nil
	}
	if !interactiveTerminal() {
		return "", fmt.Errorf("no terminal to prompt on; pass --api-key - to read the key from stdin")
	}

	if isLocalProvider(provider) {
		return readLocalHost(provider, status)
	}

	fmt.Fprintf(os.Stderr, "\n%s key (%s)\n", providerLabel(provider), status.Console)
	if status.Source == "environment" {
		// Tell the user their environment already works, so they can back out.
		fmt.Fprintf(os.Stderr, "Detected %s in your environment; a stored key takes precedence over it.\n", status.Env)
	}
	fmt.Fprint(os.Stderr, "Paste it here (input hidden, Enter to cancel): ")

	key, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(key)), nil
}

func readLocalHost(provider string, status providerStatus) (string, error) {
	if !interactiveTerminal() {
		return "", fmt.Errorf("no terminal to prompt on; pass --api-key - to read the host from stdin")
	}

	def := "http://127.0.0.1:11434"
	if provider == "llamacpp" {
		def = "http://127.0.0.1:8080"
	}
	fmt.Fprintf(os.Stderr, "\n%s host (no API key)\n", providerLabel(provider))
	fmt.Fprintf(os.Stderr, "  Default: %s\n", def)
	fmt.Fprintln(os.Stderr, "  Docker daemon + server on the host: http://host.docker.internal:<port>")
	fmt.Fprintln(os.Stderr, "  Otherwise: the LAN or container URL the daemon can reach.")
	if status.Source == "environment" {
		fmt.Fprintf(os.Stderr, "Detected %s in your environment; a stored host takes precedence over it.\n", status.Env)
	}
	fmt.Fprintf(os.Stderr, "Host [%s]: ", def)

	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && line == "" {
		return "", err
	}
	return strings.TrimSpace(line), nil
}

func confirmed() bool {
	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && line == "" {
		return false
	}
	answer := strings.ToLower(strings.TrimSpace(line))
	return answer == "" || answer == "y" || answer == "yes"
}

func confirmedYes() bool {
	line, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil && line == "" {
		return false
	}
	answer := strings.ToLower(strings.TrimSpace(line))
	return answer == "y" || answer == "yes"
}

// oauthOnlyLoginNotice explains how to sign in to a provider that has no API key
// form. CLI-boundary providers never copy credential files; against a remote
// daemon they must be authenticated directly on the daemon host (using
// `--device-auth` for headless/container environments where supported).
func oauthOnlyLoginNotice(provider string, status providerStatus, remote bool) string {
	var out strings.Builder
	label := providerLabel(provider)
	if status.OAuth == nil {
		if remote {
			fmt.Fprintf(&out, "%s signs in on the daemon's machine, not with an API key.\n", label)
			fmt.Fprintf(&out, "  Brood Agent does not copy %s credentials from this host.\n", label)
			return out.String()
		}
		fmt.Fprintf(&out, "%s signs in with OAuth, not an API key.\n", label)
		return out.String()
	}
	if remote {
		tool := status.OAuth.Tool
		if tool == "" {
			tool = provider
		}
		cmd := status.OAuth.Command
		if provider == "codex" && cmd == "codex login" {
			cmd = "codex login --device-auth"
		}
		fmt.Fprintf(&out, "%s signs in through the `%s` CLI on the daemon's machine, not an API key.\n", label, tool)
		fmt.Fprintf(&out, "  Brood Agent does not copy %s credentials from this host.\n", label)
		if installableCLI(tool) {
			fmt.Fprintf(&out, "  Install `%s` on the daemon (`brood daemon install %s` for Docker), then run `%s` on the daemon host.\n", tool, tool, cmd)
		} else {
			fmt.Fprintf(&out, "  Run `%s` on the daemon host.\n", cmd)
		}
		return out.String()
	}

	fmt.Fprintf(&out, "%s signs in with OAuth, not an API key.\n", label)
	fmt.Fprintf(&out, "  Run `%s` (%s), then start brood again.\n",
		status.OAuth.Command, status.OAuth.Label)
	if status.OAuth.Tool != "" {
		fmt.Fprintf(&out, "  Brood Agent invokes the `%s` CLI directly and checks its login status.\n", status.OAuth.Tool)
	}
	return out.String()
}
