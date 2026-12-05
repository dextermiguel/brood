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
	return &externalLogin{Tool: "codex", Command: "codex login", Label: "ChatGPT subscription (OAuth)", Path: "/home/user/.codex/auth.json"}
}

func grokLogin() *externalLogin {
	return &externalLogin{Tool: "grok", Command: "grok login", Label: "Grok Build sign-in (xAI OAuth)", Path: "/home/user/.grok/auth.json"}
}

func configuredReport() *authReport {
	return &authReport{
		Configured: true,
		Store:      "ok",
		StorePath:  "/tmp/state/auth.json",
		Providers: []providerStatus{
			{Provider: "anthropic", Configured: true, Source: "stored", Type: "api_key", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys"},
			{Provider: "openai", Env: "OPENAI_API_KEY", Console: "platform.openai.com/api-keys", Detail: "openai is not configured; set OPENAI_API_KEY or run `brood login`"},
			{Provider: "codex", Configured: true, Source: "codex_login", Type: "oauth", Console: "sign in with a ChatGPT subscription", OAuth: codexLogin()},
		},
	}
}

func emptyReport() *authReport {
	return &authReport{
		Store:     "missing",
		StorePath: "/tmp/state/auth.json",
		Providers: []providerStatus{
			{Provider: "anthropic", Env: "ANTHROPIC_API_KEY", Console: "console.anthropic.com/settings/keys"},
			{Provider: "xai", Env: "XAI_API_KEY", Console: "console.x.ai", OAuth: grokLogin()},
			{Provider: "codex", Console: "sign in with a ChatGPT subscription", OAuth: codexLogin()},
		},
		ForeignLogins: []foreignLogin{
			{Tool: "codex", Label: "ChatGPT subscription (OAuth)", Path: "/home/user/.codex/auth.json"},
			{Tool: "grok", Label: "Grok Build sign-in (xAI OAuth)", Path: "/home/user/.grok/auth.json"},
		},
	}
}

// The badge is how a user learns which credential is in use, so each source has
// to read as a distinct, human sentence rather than a raw atom.
func TestStatusBadgeNamesTheWinningSource(t *testing.T) {
	cases := map[string]string{
		"stored":      "✓ stored",
		"environment": "✓ env: ANTHROPIC_API_KEY",
		"codex_login": "✓ ChatGPT login",
		"grok_build":  "✓ Grok Build login",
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
		"/home/user/.codex/auth.json",
		"/home/user/.grok/auth.json",
		"Grok Build sign-in (xAI OAuth)",
		"ChatGPT subscription (OAuth)",
	} {
		if !strings.Contains(guide, want) {
			t.Fatalf("guide is missing %q:\n%s", want, guide)
		}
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
	for _, want := range []string{"Anthropic", "✓ stored", "OpenAI API", "• not configured", "OpenAI Codex", "✓ ChatGPT login", "/tmp/state/auth.json"} {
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

// xAI has both an API key and an OAuth sign-in performed by Grok Build. Offering
// only the key would cost a signed-in user the option they already have.
func TestGuideOffersEveryWayIntoAProvider(t *testing.T) {
	guide := setupGuide(emptyReport())

	xai := -1
	grok := -1
	for index, line := range strings.Split(guide, "\n") {
		if strings.Contains(line, "export XAI_API_KEY") {
			xai = index
		}
		if strings.Contains(line, "grok login") {
			grok = index
		}
	}
	if xai < 0 || grok < 0 {
		t.Fatalf("both xAI sign-in routes must appear:\n%s", guide)
	}
	if grok != xai+1 {
		t.Fatalf("the OAuth route must sit under its provider:\n%s", guide)
	}
	// The second route belongs to the same provider, so the name column is blank
	// on its row rather than repeating the provider.
	labelled := 0
	for _, line := range strings.Split(guide, "\n") {
		if strings.HasPrefix(line, "  xAI ") {
			labelled++
		}
	}
	if labelled != 1 {
		t.Fatalf("the provider name should label exactly one row, got %d:\n%s", labelled, guide)
	}
}

// A provider that is not configured should advertise its OAuth flow, so a user
// who has never held an API key still has a way in.
func TestAuthStatusAdvertisesOAuthForUnconfiguredProviders(t *testing.T) {
	rendered := renderAuthStatus(emptyReport())
	for _, want := range []string{"run `grok login`", "run `codex login`"} {
		if !strings.Contains(rendered, want) {
			t.Fatalf("status is missing %q:\n%s", want, rendered)
		}
	}

	// Once it is configured, the advice is noise: the badge already answers it.
	rendered = renderAuthStatus(configuredReport())
	if strings.Contains(rendered, "run `codex login`") {
		t.Fatalf("a configured provider should not be told to sign in:\n%s", rendered)
	}
	if !strings.Contains(rendered, "✓ ChatGPT login") {
		t.Fatalf("a configured OAuth provider should show its source:\n%s", rendered)
	}
}

type gateRecordedCall struct {
	method string
	params json.RawMessage
}

type callResponder struct {
	t        *testing.T
	messages chan protocolMessage
	mu       sync.Mutex
	calls    []gateRecordedCall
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
	case "auth.set":
		result = json.RawMessage(`{"auth":{"configured":true,"providers":[]}}`)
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
