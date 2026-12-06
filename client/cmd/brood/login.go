package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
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
		encoded, err := json.MarshalIndent(report, "", "  ")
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
	// A remote daemon cannot see a login performed next to the terminal, so
	// the OAuth providers take a different path there: copy this machine's
	// credential file to the daemon rather than telling the user to run a
	// command whose effect would land on the wrong host.
	if b.remote && request.keyFromFile == "" && importableRemotely(report, provider) {
		return importHostLogin(b, provider)
	}
	if provider == "xai" && request.keyFromFile == "" && !b.remote {
		return runXaiDeviceLogin(b)
	}
	if status.Env == "" {
		// Providers with no key form authenticate through another CLI's OAuth
		// flow, so the only useful answer is the command that performs it.
		fmt.Fprintf(os.Stderr, "%s signs in with OAuth, not an API key.\n", providerLabel(provider))
		if status.OAuth != nil {
			fmt.Fprintf(os.Stderr, "  Run `%s` (%s), then start brood again.\n",
				status.OAuth.Command, status.OAuth.Label)
			fmt.Fprintf(os.Stderr, "  Brood Agent reuses the token it writes to %s.\n", status.OAuth.Path)
		}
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

// grokDeviceLogin is injectable so the interactive device-code handoff can be
// exercised without starting a real browser login in tests. Grok Build owns the
// OAuth client and refresh-token format; using its documented device flow keeps
// Brood Agent from baking a vendor client secret or a fragile auth-file format in.
var grokDeviceLogin = func() *exec.Cmd {
	return exec.Command("grok", "login", "--device-auth")
}

// runXaiDeviceLogin hands the terminal to Grok Build's documented device-code
// flow. It prints the verification URL and code, waits for approval, and writes
// the renewable OAuth session that Credentials.resolve("xai") already consumes.
func runXaiDeviceLogin(b *backend) int {
	fmt.Fprintln(os.Stderr, "Starting xAI device sign-in through Grok Build…")
	cmd := grokDeviceLogin()
	// Unlike Bubble Tea's ExecProcess, a plain exec.Cmd has no terminal streams
	// by default. Attach all three so the verification URL and device code are
	// actually visible when `brood login xai` is run from a shell.
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		if _, missing := err.(*exec.Error); missing {
			fmt.Fprintln(os.Stderr, "brood login: Grok Build is required for xAI device sign-in; install `grok` or use an XAI_API_KEY.")
		} else {
			fmt.Fprintln(os.Stderr, "brood login: xAI device sign-in did not complete:", err)
		}
		return 1
	}

	report, err := fetchAuthReport(b)
	if err != nil {
		fmt.Fprintln(os.Stderr, "brood login: could not verify xAI sign-in:", err)
		return 1
	}
	b.auth = report
	status, _ := report.provider("xai")
	if !status.Configured {
		fmt.Fprintln(os.Stderr, "brood login: Grok Build completed but no usable xAI credential was found.")
		return 1
	}
	fmt.Fprintln(os.Stderr, "xAI is ready — Grok Build OAuth selected.")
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
	fmt.Fprintf(os.Stderr, "Removed the stored %s key.\n", providerLabel(provider))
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
// Against a remote daemon it also lists the subscription providers. They have
// no API-key form, so locally they are not choices at all — but remotely
// "choose it and Brood Agent copies this machine's login over" is a real action, and
// leaving them out would hide the credential the user most likely already has.
func pickProvider(report *authReport, remote bool) string {
	choices := report.storable()
	if remote {
		for _, status := range report.providers() {
			if status.Env != "" || !importableRemotely(report, status.Provider) {
				continue
			}
			choices = append(choices, status)
		}
	}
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
		note := ""
		if remote {
			if status.Env == "" {
				note = "  — copies this machine's login"
			} else if _, hasHostLogin := hostForeignLoginFor(status.Provider); hasHostLogin {
				note = "  — API key, or copies this machine's login"
			}
		}
		fmt.Fprintf(os.Stderr, "  %d. %s  %s%s\n", i+1, padRight(labels[i], width), statusBadge(status), note)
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
