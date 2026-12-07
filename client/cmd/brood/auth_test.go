package main

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

func codexLogin() *externalLogin {
	return &externalLogin{Tool: "codex", Command: "codex login", Label: "ChatGPT subscription (Codex CLI)"}
}

func configuredReport() *authReport {
	return &authReport{
		Configured: true,
		Store:      "ok",
		StorePath:  "/tmp/state/auth.json",
		Providers: []providerStatus{
			{Provider: "anthropic", Configured: true, Source: "stored", Type: "api_key", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys"},
			{Provider: "openai", Env: "OPENAI_API_KEY", Console: "platform.openai.com/api-keys", Detail: "openai is not configured; set OPENAI_API_KEY or run `brood login`"},
			{Provider: "codex", Configured: true, Source: "codex_subscription", Type: "external", Console: "sign in with a ChatGPT subscription", OAuth: codexLogin()},
		},
	}
}

func emptyReport() *authReport {
	return &authReport{
		Store:     "missing",
		StorePath: "/tmp/state/auth.json",
		Providers: []providerStatus{
			{Provider: "anthropic", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys"},
			{Provider: "xai", Env: "XAI_API_KEY", Console: "console.x.ai"},
			{Provider: "codex", Console: "sign in with a ChatGPT subscription", OAuth: codexLogin()},
		},
		ForeignLogins: []foreignLogin{
			{Tool: "codex", Label: "ChatGPT subscription (OAuth)", Path: "/home/user/.codex/auth.json"},
		},
	}
}

// The badge is how a user learns which credential is in use, so each source has
// to read as a distinct, human sentence rather than a raw atom.
func TestStatusBadgeNamesTheWinningSource(t *testing.T) {
	cases := map[string]string{
		"stored":             "✓ stored",
		"environment":        "✓ env: ANTHROPIC_API_KEY",
		"codex_subscription": "✓ via codex CLI (codex exec)",
		"codex_api_key":      "✓ OPENAI_API_KEY via codex CLI (metered)",
	}
	for source, want := range cases {
		badge := statusBadge(providerStatus{Provider: "anthropic", Configured: true, Source: source, Env: "ANTHROPIC_API_KEY"})
		if badge != want {
			t.Fatalf("source %q: got %q, want %q", source, badge, want)
		}
	}
	if badge := statusBadge(providerStatus{Provider: "openai"}); badge != "• not configured" {
		t.Fatalf("unconfigured badge: %q", badge)
	}
}

// Claude Code is configured either by its own login or by silently falling
// through to the user's metered API key. Those bill differently, so the badge
// must tell them apart instead of echoing the raw source atom.
// Muse Code bills the same two ways as Claude Code: its own login or a
// silent fall-through to the user's metered API key. The badge must tell
// them apart instead of echoing the raw source atom.
func TestMuseCodeBadgeDistinguishesLoginFromMeteredKey(t *testing.T) {
	badge := func(source string) string {
		return statusBadge(providerStatus{Provider: "muse_code", Configured: true, Source: source})
	}

	login := badge("muse_code_subscription")
	metered := badge("muse_code_api_key")

	if login == metered {
		t.Fatalf("a Muse Code login and a metered API-key fallback render identically: %q", login)
	}
	for _, source := range []string{"muse_code_subscription", "muse_code_api_key"} {
		if got := badge(source); strings.Contains(got, source) {
			t.Fatalf("source %q leaked its raw atom into the badge: %q", source, got)
		}
	}
	if !strings.Contains(strings.ToLower(metered), "metered") {
		t.Fatalf("metered fallback does not name its billing model: %q", metered)
	}
}

func TestClaudeCodeBadgeDistinguishesLoginFromMeteredKey(t *testing.T) {
	badge := func(source string) string {
		return statusBadge(providerStatus{Provider: "claude_code", Configured: true, Source: source})
	}

	login := badge("claude_code_subscription")
	metered := badge("claude_code_api_key")
	credentials := badge("claude_code_credentials")

	if login == metered {
		t.Fatalf("a Claude Code login and a metered API-key fallback render identically: %q", login)
	}
	for _, source := range []string{"claude_code_subscription", "claude_code_api_key", "claude_code_credentials"} {
		if got := badge(source); strings.Contains(got, source) {
			t.Fatalf("source %q leaked its raw atom into the badge: %q", source, got)
		}
	}
	if !strings.Contains(strings.ToLower(metered), "metered") {
		t.Fatalf("metered fallback does not name its billing model: %q", metered)
	}
	if credentials == "" {
		t.Fatalf("credentials source rendered empty")
	}
}

func TestCodexBadgeDistinguishesLoginFromMeteredKey(t *testing.T) {
	badge := func(source string) string {
		return statusBadge(providerStatus{Provider: "codex", Configured: true, Source: source})
	}

	login := badge("codex_subscription")
	metered := badge("codex_api_key")

	if login == metered {
		t.Fatalf("a Codex login and a metered API-key render identically: %q", login)
	}
	for _, source := range []string{"codex_subscription", "codex_api_key"} {
		if got := badge(source); strings.Contains(got, source) {
			t.Fatalf("source %q leaked its raw atom into the badge: %q", source, got)
		}
	}
	if !strings.Contains(strings.ToLower(metered), "metered") {
		t.Fatalf("metered Codex badge does not name its billing model: %q", metered)
	}
}

// A user who cannot start is owed every way in plus what was already checked;
// otherwise a missing export reads as a broken install.
func TestSetupGuideListsEveryWayInAndWhatWasChecked(t *testing.T) {
	guide := setupGuide(emptyReport())

	for _, want := range []string{
		"needs one provider",
		"export ANTHROPIC_API_KEY=",
		"export XAI_API_KEY=",
		"codex login",
		"brood login",
		"brood auth status",
		"Checked, found nothing usable",
		"/tmp/state/auth.json",
		"ChatGPT subscription (Codex CLI)",
	} {
		if !strings.Contains(guide, want) {
			t.Fatalf("guide is missing %q:\n%s", want, guide)
		}
	}
	if strings.Contains(guide, "/home/user/.codex/auth.json") {
		t.Fatalf("guide must not leak foreign CLI credential file paths:\n%s", guide)
	}
}

// An unreadable store is a different problem from an empty one and must lead
// with its remediation instead of a list of providers.
func TestSetupGuideLeadsWithTheStoreErrorWhenTheStoreIsUnreadable(t *testing.T) {
	guide := setupGuide(&authReport{
		Store:      "invalid",
		StoreError: "/tmp/state/auth.json is not valid JSON: unexpected byte",
		StorePath:  "/tmp/state/auth.json",
	})

	if !strings.HasPrefix(guide, "Brood Agent cannot read its credential store.") {
		t.Fatalf("guide does not lead with the store error:\n%s", guide)
	}
	for _, want := range []string{"is not valid JSON", "brood login", "auth.json.invalid"} {
		if !strings.Contains(guide, want) {
			t.Fatalf("guide is missing %q:\n%s", want, guide)
		}
	}
	if strings.Contains(guide, "export ANTHROPIC_API_KEY") {
		t.Fatalf("an unreadable store should not be answered with provider setup:\n%s", guide)
	}
}

// The gate is the only thing standing between a new user and a chat prompt that
// cannot answer, so each branch is pinned.
func TestGateOpensOnlyWithAUsableProvider(t *testing.T) {
	restore := interactiveTerminal
	interactiveTerminal = func() bool { return false }
	t.Cleanup(func() { interactiveTerminal = restore })

	var out bytes.Buffer
	if code := gate(&backend{auth: configuredReport(), onboarded: true}, &out); code != 0 {
		t.Fatalf("a configured provider must open the terminal, got %d", code)
	}
	if out.Len() != 0 {
		t.Fatalf("a configured provider must print nothing, got %q", out.String())
	}

	out.Reset()
	if code := gate(&backend{auth: emptyReport()}, &out); code != 1 {
		t.Fatalf("no provider must refuse to open, got %d", code)
	}
	if !strings.Contains(out.String(), "brood login") {
		t.Fatalf("the refusal must say how to fix it, got %q", out.String())
	}
	if strings.Contains(out.String(), "Set up a provider now?") {
		t.Fatalf("a headless caller cannot answer a prompt, got %q", out.String())
	}
}

// A handshake without a report must not brick the client: the in-terminal
// availability hint remains the fallback.
func TestGateFailsOpenWhenTheHandshakeCarriesNoReport(t *testing.T) {
	var out bytes.Buffer
	if code := gate(&backend{}, &out); code != 0 {
		t.Fatalf("missing report must fail open, got %d", code)
	}
}

func TestRenderAuthStatusShowsEveryProviderAndTheStorePath(t *testing.T) {
	rendered := renderAuthStatus(configuredReport())
	for _, want := range []string{"Anthropic", "✓ stored", "OpenAI API", "• not configured", "OpenAI Codex", "✓ via codex CLI (codex exec)", "/tmp/state/auth.json"} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("status is missing %q:\n%s", want, rendered)
		}
	}
}

// Only providers with an API key form can be logged into; subscription logins
// belong to another CLI and must not appear as pastable choices.
func TestStorableExcludesSubscriptionLogins(t *testing.T) {
	storable := configuredReport().storable()
	if len(storable) != 2 {
		t.Fatalf("expected 2 storable providers, got %d", len(storable))
	}
	for _, status := range storable {
		if status.Provider == "codex" {
			t.Fatal("codex has no API key form and must not be storable")
		}
	}
}

// On a terminal the gate offers the way in rather than only describing it.
// Declining must still refuse to open, and must not need a backend to do so.
func TestGateOffersSetupOnATerminalAndRespectsRefusal(t *testing.T) {
	restoreTerminal := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restoreTerminal })

	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := writer.WriteString("n\n"); err != nil {
		t.Fatal(err)
	}
	writer.Close()

	restoreStdin := os.Stdin
	os.Stdin = reader
	t.Cleanup(func() { os.Stdin = restoreStdin; reader.Close() })

	var out bytes.Buffer
	if code := gate(&backend{auth: emptyReport()}, &out); code != 1 {
		t.Fatalf("declining setup must refuse to open, got %d", code)
	}
	if !strings.Contains(out.String(), "Set up a provider now?") {
		t.Fatalf("a terminal must be offered setup, got %q", out.String())
	}
}

// A provider with both an API key and an OAuth sign-in renders both routes
// grouped under a single provider label, while API-key-only providers like xAI
// advertise only their API-key route.
func TestGuideOffersEveryWayIntoAProvider(t *testing.T) {
	report := &authReport{
		Store:     "missing",
		StorePath: "/tmp/state/auth.json",
		Providers: []providerStatus{
			{
				Provider: "openai",
				Env:      "OPENAI_API_KEY",
				Console:  "platform.openai.com/api-keys",
				OAuth:    codexLogin(),
			},
		},
	}
	guide := setupGuide(report)

	keyRow := -1
	oauthRow := -1
	for index, line := range strings.Split(guide, "\n") {
		if strings.Contains(line, "export OPENAI_API_KEY") {
			keyRow = index
		}
		if strings.Contains(line, "codex login") {
			oauthRow = index
		}
	}
	if keyRow < 0 || oauthRow < 0 {
		t.Fatalf("both sign-in routes must appear:\n%s", guide)
	}
	if oauthRow != keyRow+1 {
		t.Fatalf("the OAuth route must sit under its provider:\n%s", guide)
	}
	// The second route belongs to the same provider, so the name column is blank
	// on its row rather than repeating the provider.
	labelled := 0
	for _, line := range strings.Split(guide, "\n") {
		if strings.HasPrefix(line, "  OpenAI API ") {
			labelled++
		}
	}
	if labelled != 1 {
		t.Fatalf("the provider name should label exactly one row, got %d:\n%s", labelled, guide)
	}

	// Fallback xAI metadata is strictly API-key-only.
	fallbackGuide := setupGuide(nil)
	if !strings.Contains(fallbackGuide, "export XAI_API_KEY=") {
		t.Fatalf("fallback guide is missing xAI API key setup:\n%s", fallbackGuide)
	}
	if strings.Contains(fallbackGuide, "brood login xai") || strings.Contains(strings.ToLower(fallbackGuide), "grok") {
		t.Fatalf("fallback guide must not advertise Grok OAuth for xAI:\n%s", fallbackGuide)
	}
}

// A provider that is not configured should advertise its OAuth flow, so a user
// who has never held an API key still has a way in.
func TestAuthStatusAdvertisesOAuthForUnconfiguredProviders(t *testing.T) {
	rendered := renderAuthStatus(emptyReport())
	if !strings.Contains(rendered, "run `codex login`") {
		t.Fatalf("status is missing %q:\n%s", "run `codex login`", rendered)
	}
	if strings.Contains(strings.ToLower(rendered), "grok") {
		t.Fatalf("status must not advertise Grok OAuth for xAI:\n%s", rendered)
	}

	// Once it is configured, the advice is noise: the badge already answers it.
	rendered = renderAuthStatus(configuredReport())
	if strings.Contains(rendered, "run `codex login`") {
		t.Fatalf("a configured provider should not be told to sign in:\n%s", rendered)
	}
	if !strings.Contains(rendered, "✓ via codex CLI (codex exec)") {
		t.Fatalf("a configured Codex CLI provider should show its source:\n%s", rendered)
	}
}

func captureStderr(t *testing.T, fn func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	orig := os.Stderr
	os.Stderr = w
	fn()
	os.Stderr = orig
	w.Close()
	var buf bytes.Buffer
	_, _ = buf.ReadFrom(r)
	r.Close()
	return buf.String()
}

func TestRunLoginXaiStoresAPIKeyLikeStandardProviders(t *testing.T) {
	restoreTerminal := interactiveTerminal
	interactiveTerminal = func() bool { return false }
	t.Cleanup(func() { interactiveTerminal = restoreTerminal })

	for _, remote := range []bool{false, true} {
		name := "local"
		if remote {
			name = "remote"
		}
		t.Run(name, func(t *testing.T) {
			messages := make(chan protocolMessage, 8)
			writer := &callResponder{t: t, messages: messages}
			b := &backend{
				auth:     emptyReport(),
				remote:   remote,
				messages: messages,
				stdin:    writer,
				pending:  make(map[string]requestContext),
			}

			// Non-interactive `brood login xai` without --api-key - fails at the API-key
			// prompt instead of launching an external device flow or host import.
			var code int
			stderr := captureStderr(t, func() {
				code = runLogin(b, loginRequest{provider: "xai"})
			})
			if code != 1 {
				t.Fatalf("non-interactive xai login without --api-key - exited %d, want 1 (stderr=%q)", code, stderr)
			}
			if !strings.Contains(stderr, "pass --api-key - to read the key from stdin") {
				t.Fatalf("expected API-key prompt error, got %q", stderr)
			}
			if containsMethod(writer.methods(), "auth.set") || containsMethod(writer.methods(), "auth.import") {
				t.Fatalf("unexpected write calls without key: %v", writer.methods())
			}

			// Passing --api-key - stores the xAI key via auth.set.
			gateStdin(t, "xai-test-key\n")
			if code := runLogin(b, loginRequest{provider: "xai", keyFromFile: "-"}); code != 0 {
				t.Fatalf("xai login with --api-key - exited %d, want 0", code)
			}
			var params map[string]string
			if err := json.Unmarshal(writer.paramsFor("auth.set"), &params); err != nil {
				t.Fatalf("decode auth.set params: %v", err)
			}
			if params["provider"] != "xai" || params["key"] != "xai-test-key" {
				t.Fatalf("auth.set params = %#v, want provider=xai key=xai-test-key", params)
			}
		})
	}
}

// An older daemon may still send legacy OAuth/Importable metadata for xAI.
// The client must ignore it everywhere so users are never told to run a
// removed device flow or copy a host login that is no longer supported.
func TestLegacyDaemonXaiOAuthMetadataIsIgnored(t *testing.T) {
	legacy := &authReport{
		Store:     "missing",
		StorePath: "/tmp/state/auth.json",
		Providers: []providerStatus{
			{
				Provider:   "xai",
				Env:        "XAI_API_KEY",
				Console:    "console.x.ai",
				Importable: true,
				OAuth: &externalLogin{
					Tool:    "grok",
					Command: "brood login xai",
					Label:   "xAI device sign-in (via Grok Build)",
				},
			},
		},
	}

	for name, rendered := range map[string]string{
		"auth status":  renderAuthStatus(legacy),
		"local guide":  setupGuideFor(legacy, false),
		"remote guide": setupGuideFor(legacy, true),
		"login list":   (model{auth: legacy, showLogin: true, width: 100, height: 30}).loginView(),
		"login entry":  (model{auth: legacy, showLogin: true, loginEntering: true, loginProvider: "xai", width: 100, height: 30}).loginEntryView(),
	} {
		lower := strings.ToLower(rendered)
		if strings.Contains(lower, "grok") || strings.Contains(lower, "device sign-in") || strings.Contains(lower, "no key? run") {
			t.Fatalf("%s leaked legacy xAI OAuth hint:\n%s", name, rendered)
		}
	}
}

type gateRecordedCall struct {
	method string
	params json.RawMessage
}

type callResponder struct {
	t          *testing.T
	messages   chan protocolMessage
	authReport *authReport
	mu         sync.Mutex
	calls      []gateRecordedCall
}

func (w *callResponder) Write(payload []byte) (int, error) {
	var req struct {
		ID     string          `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if err := json.Unmarshal(payload, &req); err != nil {
		w.t.Fatalf("decode request: %v", err)
	}
	w.mu.Lock()
	w.calls = append(w.calls, gateRecordedCall{method: req.Method, params: req.Params})
	w.mu.Unlock()
	result := json.RawMessage(`{}`)
	switch req.Method {
	case "onboarding.complete":
		result = json.RawMessage(`{"onboarded":true}`)
	case "defaults.update":
		result = json.RawMessage(`{"defaults":{"permission_mode":"approve"}}`)
	case "auth.status":
		report := w.authReport
		if report == nil {
			report = emptyReport()
		}
		encoded, err := json.Marshal(map[string]any{"auth": report})
		if err != nil {
			w.t.Fatalf("encode auth.status: %v", err)
		}
		result = encoded
	case "auth.set":
		result = json.RawMessage(`{"auth":{"configured":true,"providers":[]}}`)
	case "auth.delete":
		report := w.authReport
		if report == nil {
			report = emptyReport()
		}
		encoded, err := json.Marshal(map[string]any{"auth": report})
		if err != nil {
			w.t.Fatalf("encode auth.delete: %v", err)
		}
		result = encoded
	}
	w.messages <- protocolMessage{Type: "response", ID: req.ID, Result: result}
	return len(payload), nil
}

func (w *callResponder) Close() error { return nil }

func (w *callResponder) methods() []string {
	w.mu.Lock()
	defer w.mu.Unlock()
	methods := make([]string, 0, len(w.calls))
	for _, call := range w.calls {
		methods = append(methods, call.method)
	}
	return methods
}

func containsMethod(methods []string, want string) bool {
	for _, method := range methods {
		if method == want {
			return true
		}
	}
	return false
}

func (w *callResponder) paramsFor(method string) json.RawMessage {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, call := range w.calls {
		if call.method == method {
			return call.params
		}
	}
	return nil
}

func gateStdin(t *testing.T, answers string) {
	t.Helper()
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := writer.WriteString(answers); err != nil {
		t.Fatal(err)
	}
	writer.Close()
	restore := os.Stdin
	os.Stdin = reader
	t.Cleanup(func() { os.Stdin = restore; reader.Close() })
}

func interactiveGateBackend(t *testing.T) (*backend, *callResponder) {
	t.Helper()
	restoreTerminal := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restoreTerminal })

	messages := make(chan protocolMessage, 8)
	writer := &callResponder{t: t, messages: messages}
	return &backend{
		auth:     configuredReport(),
		messages: messages,
		stdin:    writer,
		pending:  make(map[string]requestContext),
	}, writer
}

func TestGateSkipTypeSafeStillOnboards(t *testing.T) {
	b, writer := interactiveGateBackend(t)
	gateStdin(t, "\n")

	var out bytes.Buffer
	if code := gate(b, &out); code != 0 {
		t.Fatalf("skipping TypeSafe must open the terminal, got %d", code)
	}
	if !b.onboarded {
		t.Fatal("skipping TypeSafe must still mark onboarding complete")
	}
	if !containsMethod(writer.methods(), "onboarding.complete") {
		t.Fatalf("onboarding.complete was not called: %v", writer.methods())
	}
	if containsMethod(writer.methods(), "defaults.update") {
		t.Fatalf("skip must not set an approve default: %v", writer.methods())
	}
}

func TestGateAcceptTypeSafeSetsApproveDefault(t *testing.T) {
	b, writer := interactiveGateBackend(t)
	gateStdin(t, "y\n")
	restoreLogin := runTypeSafeLogin
	runTypeSafeLogin = func(b *backend) int {
		_, err := b.call("auth.set", map[string]string{"provider": "typesafe", "key": "ts-test-key"}, 15*time.Second)
		if err != nil {
			t.Fatalf("auth.set: %v", err)
		}
		return 0
	}
	t.Cleanup(func() { runTypeSafeLogin = restoreLogin })

	var out bytes.Buffer
	if code := gate(b, &out); code != 0 {
		t.Fatalf("accepted TypeSafe must open the terminal, got %d", code)
	}
	if !b.onboarded {
		t.Fatal("accepted TypeSafe must mark onboarding complete")
	}
	set := writer.paramsFor("auth.set")
	if !strings.Contains(string(set), `"provider":"typesafe"`) {
		t.Fatalf("auth.set typesafe missing: %s methods=%v", set, writer.methods())
	}
	update := writer.paramsFor("defaults.update")
	if !strings.Contains(string(update), `"permission_mode":"approve"`) {
		t.Fatalf("defaults.update approve missing: %s methods=%v", update, writer.methods())
	}
	if !containsMethod(writer.methods(), "onboarding.complete") {
		t.Fatalf("onboarding.complete was not called: %v", writer.methods())
	}
}

func TestGateTypeSafeLoginFailureStillOnboards(t *testing.T) {
	b, writer := interactiveGateBackend(t)
	gateStdin(t, "y\n")
	restoreLogin := runTypeSafeLogin
	runTypeSafeLogin = func(*backend) int { return 1 }
	t.Cleanup(func() { runTypeSafeLogin = restoreLogin })

	var out bytes.Buffer
	if code := gate(b, &out); code != 0 {
		t.Fatalf("TypeSafe login failure must still open the terminal, got %d", code)
	}
	if !b.onboarded {
		t.Fatal("TypeSafe login failure must still mark onboarding complete")
	}
	if params := writer.paramsFor("defaults.update"); params != nil {
		t.Fatalf("failed TypeSafe login must not set approve default: %s", params)
	}
	if !containsMethod(writer.methods(), "onboarding.complete") {
		t.Fatalf("onboarding.complete was not called: %v", writer.methods())
	}
}

func TestGateHeadlessFirstRunOnboardsWithoutTypeSafe(t *testing.T) {
	restore := interactiveTerminal
	interactiveTerminal = func() bool { return false }
	t.Cleanup(func() { interactiveTerminal = restore })

	messages := make(chan protocolMessage, 8)
	writer := &callResponder{t: t, messages: messages}
	b := &backend{auth: configuredReport(), messages: messages, stdin: writer, pending: make(map[string]requestContext)}

	var out bytes.Buffer
	if code := gate(b, &out); code != 0 {
		t.Fatalf("headless first-run with a provider must open, got %d", code)
	}
	if !b.onboarded {
		t.Fatal("headless first-run must still mark onboarding complete")
	}
	if writer.paramsFor("defaults.update") != nil {
		t.Fatalf("headless first-run must not prompt TypeSafe: %v", writer.methods())
	}
}

func TestNormalizeProviderStatusStripsImportableAndOAuthPathForAllProviders(t *testing.T) {
	codexOAuth := &externalLogin{
		Tool:    "codex",
		Command: "codex login",
		Label:   "ChatGPT subscription (OAuth)",
		Path:    "/var/lib/brood/home/.codex/auth.json",
	}
	claudeOAuth := &externalLogin{
		Tool:    "claude",
		Command: "claude auth login",
		Label:   "Claude subscription",
		Path:    "/var/lib/brood/home/.claude/.credentials.json",
	}
	museOAuth := &externalLogin{
		Tool:    "muse",
		Command: "muse login",
		Label:   "Meta subscription",
		Path:    "/var/lib/brood/home/.config/muse/auth.json",
	}
	agyOAuth := &externalLogin{
		Tool:    "agy",
		Command: "agy auth login",
		Label:   "Antigravity CLI",
		Path:    "/var/lib/brood/home/.config/agy/auth.json",
	}
	xaiOAuth := &externalLogin{
		Tool:    "grok",
		Command: "brood login xai",
		Label:   "xAI device sign-in",
		Path:    "/var/lib/brood/home/.grok/auth.json",
	}

	report := &authReport{
		Providers: []providerStatus{
			{Provider: "codex", Importable: true, OAuth: codexOAuth},
			{Provider: "claude_code", Importable: true, OAuth: claudeOAuth},
			{Provider: "muse_code", Importable: true, OAuth: museOAuth},
			{Provider: "antigravity", Importable: true, OAuth: agyOAuth},
			{Provider: "xai", Env: "XAI_API_KEY", Importable: true, OAuth: xaiOAuth},
			{Provider: "anthropic", Env: "ANTHROPIC_API_KEY", Importable: true},
		},
	}

	for _, tc := range []struct {
		provider  string
		origOAuth *externalLogin
		origPath  string
	}{
		{"codex", codexOAuth, "/var/lib/brood/home/.codex/auth.json"},
		{"claude_code", claudeOAuth, "/var/lib/brood/home/.claude/.credentials.json"},
		{"muse_code", museOAuth, "/var/lib/brood/home/.config/muse/auth.json"},
		{"antigravity", agyOAuth, "/var/lib/brood/home/.config/agy/auth.json"},
	} {
		status, ok := report.provider(tc.provider)
		if !ok {
			t.Fatalf("expected %s provider status", tc.provider)
		}
		if status.Importable {
			t.Fatalf("legacy daemon %s Importable must be stripped", tc.provider)
		}
		if status.OAuth == nil || status.OAuth.Path != "" {
			t.Fatalf("legacy daemon %s OAuth.Path must be cleared, got %+v", tc.provider, status.OAuth)
		}
		// Original struct must not be mutated in place.
		if tc.origOAuth.Path != tc.origPath {
			t.Fatalf("normalizeProviderStatus mutated shared OAuth pointer for %s: %q", tc.provider, tc.origOAuth.Path)
		}
	}

	xaiStatus, ok := report.provider("xai")
	if !ok || xaiStatus.Importable || xaiStatus.OAuth != nil {
		t.Fatalf("xai must clear Importable and OAuth, got %+v", xaiStatus)
	}
	anthropicStatus, ok := report.provider("anthropic")
	if !ok || anthropicStatus.Importable {
		t.Fatalf("anthropic must clear Importable, got %+v", anthropicStatus)
	}

	// `brood auth status --json` must also emit normalized providers without
	// legacy Importable or OAuth.Path values.
	messages := make(chan protocolMessage, 8)
	writer := &callResponder{t: t, messages: messages, authReport: report}
	b := &backend{
		auth:     report,
		remote:   true,
		messages: messages,
		stdin:    writer,
		pending:  make(map[string]requestContext),
	}
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	origStdout := os.Stdout
	os.Stdout = w
	code := runAuthStatus(b, true)
	os.Stdout = origStdout
	w.Close()
	var stdout bytes.Buffer
	_, _ = stdout.ReadFrom(r)
	r.Close()
	if code != 0 {
		t.Fatalf("runAuthStatus(--json) exited %d, want 0", code)
	}
	var decoded authReport
	if err := json.Unmarshal(stdout.Bytes(), &decoded); err != nil {
		t.Fatalf("decode auth status --json: %v\n%s", err, stdout.String())
	}
	for _, p := range decoded.Providers {
		if p.Importable {
			t.Fatalf("auth status --json leaked Importable=true for %s", p.Provider)
		}
		if p.OAuth != nil && p.OAuth.Path != "" {
			t.Fatalf("auth status --json leaked OAuth.Path=%q for %s", p.OAuth.Path, p.Provider)
		}
	}
}

func TestRunLogoutWordingForCodexCLIAndAPIKeyProviders(t *testing.T) {
	cases := []struct {
		name     string
		provider string
		report   *authReport
		want     []string
	}{
		{
			name:     "codex warns about daemon host CLI logout",
			provider: "codex",
			report: &authReport{
				Providers: []providerStatus{
					{Provider: "codex", OAuth: codexLogin()},
				},
			},
			want: []string{
				"Signed out of the Codex CLI on the daemon host (`codex logout`); this affects every `codex` use on that machine.",
			},
		},
		{
			name:     "API-key provider reports removed stored key",
			provider: "anthropic",
			report: &authReport{
				Providers: []providerStatus{
					{Provider: "anthropic", Env: "ANTHROPIC_API_KEY"},
				},
			},
			want: []string{
				"Removed the stored Anthropic key.",
			},
		},
		{
			name:     "API-key provider still configured via env notes unchanged source",
			provider: "xai",
			report: &authReport{
				Providers: []providerStatus{
					{Provider: "xai", Env: "XAI_API_KEY", Configured: true, Source: "environment"},
				},
			},
			want: []string{
				"Removed the stored xAI key.",
				"xAI is still configured from env: XAI_API_KEY; that source is unchanged.",
			},
		},
		{
			name:     "CLI-only non-codex provider reports signed out",
			provider: "claude_code",
			report: &authReport{
				Providers: []providerStatus{
					{Provider: "claude_code", OAuth: &externalLogin{Tool: "claude", Command: "claude auth login"}},
				},
			},
			want: []string{
				"Removed the stored Claude Code key.",
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			messages := make(chan protocolMessage, 8)
			writer := &callResponder{t: t, messages: messages, authReport: tc.report}
			b := &backend{
				auth:     tc.report,
				messages: messages,
				stdin:    writer,
				pending:  make(map[string]requestContext),
			}

			var code int
			stderr := captureStderr(t, func() {
				code = runLogout(b, tc.provider)
			})
			if code != 0 {
				t.Fatalf("runLogout(%q) exited %d, want 0 (stderr=%q)", tc.provider, code, stderr)
			}
			if !containsMethod(writer.methods(), "auth.delete") {
				t.Fatalf("runLogout(%q) did not call auth.delete: %v", tc.provider, writer.methods())
			}
			for _, want := range tc.want {
				if !strings.Contains(stderr, want) {
					t.Fatalf("runLogout(%q) stderr missing %q:\n%s", tc.provider, want, stderr)
				}
			}
		})
	}
}
