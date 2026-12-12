package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/coder/websocket"
)

func TestCuratorConsentLocalWebSocket(t *testing.T) {
	restore := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restore })

	var sets atomic.Int32
	server, _ := newDaemonTestWSServer(t, func(conn *websocket.Conn, method, id string, _ func()) {
		if method == "curator.set" {
			sets.Add(1)
		}
		reply, _ := json.Marshal(map[string]any{
			"type": "response", "id": id,
			"result": map[string]any{"curator": curatorState{Decided: sets.Load() > 0}},
		})
		_ = conn.Write(t.Context(), websocket.MessageText, reply)
	})
	b, err := connectBackend(websocketURL(server.URL))
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	var out bytes.Buffer
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("\n")))
	if out.Len() == 0 || sets.Load() != 1 {
		t.Fatal("local WebSocket launch did not prompt and save a decision")
	}
	out.Reset()
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 || sets.Load() != 1 {
		t.Fatal("repeated consent after a decision")
	}
}

type curatorTestResponder struct {
	callResponder
	state            *curatorState
	getError         string
	setError         string
	omitCuratorField bool
}

func (w *curatorTestResponder) Write(payload []byte) (int, error) {
	var req struct {
		ID     string          `json:"id"`
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if err := json.Unmarshal(payload, &req); err != nil {
		w.t.Fatalf("decode request: %v", err)
	}
	switch req.Method {
	case "curator.get":
		w.mu.Lock()
		w.calls = append(w.calls, gateRecordedCall{method: req.Method, params: req.Params})
		w.mu.Unlock()
		if w.getError != "" {
			w.messages <- protocolMessage{Type: "error", ID: req.ID, Error: w.getError}
			return len(payload), nil
		}
		if w.omitCuratorField {
			w.messages <- protocolMessage{Type: "response", ID: req.ID, Result: json.RawMessage(`{}`)}
			return len(payload), nil
		}
		raw, err := json.Marshal(map[string]any{"curator": w.state})
		if err != nil {
			w.t.Fatalf("marshal curator.get: %v", err)
		}
		w.messages <- protocolMessage{Type: "response", ID: req.ID, Result: raw}
		return len(payload), nil

	case "curator.set":
		w.mu.Lock()
		w.calls = append(w.calls, gateRecordedCall{method: req.Method, params: req.Params})
		w.mu.Unlock()
		if w.setError != "" {
			w.messages <- protocolMessage{Type: "error", ID: req.ID, Error: w.setError}
			return len(payload), nil
		}
		var params struct {
			Enabled    bool `json:"enabled"`
			Onboarding bool `json:"onboarding"`
		}
		if err := json.Unmarshal(req.Params, &params); err != nil {
			w.t.Fatalf("decode curator.set params: %v", err)
		}
		if w.state == nil {
			w.state = &curatorState{}
		}
		// Match server contract: onboarding:true only records if undecided.
		if !params.Onboarding || !w.state.Decided {
			w.state.Decided = true
			w.state.Enabled = params.Enabled
		}
		raw, err := json.Marshal(map[string]any{"curator": w.state})
		if err != nil {
			w.t.Fatalf("marshal curator.set: %v", err)
		}
		w.messages <- protocolMessage{Type: "response", ID: req.ID, Result: raw}
		return len(payload), nil
	}
	return w.callResponder.Write(payload)
}

func newCuratorTestBackend(t *testing.T, state *curatorState) (*backend, *curatorTestResponder) {
	t.Helper()
	restore := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restore })

	messages := make(chan protocolMessage, 16)
	writer := &curatorTestResponder{
		callResponder: callResponder{t: t, messages: messages},
		state:         state,
	}
	b := &backend{
		auth:      configuredReport(),
		onboarded: true,
		messages:  messages,
		stdin:     writer,
		pending:   make(map[string]requestContext),
	}
	return b, writer
}

func authReportWithoutCodex() *authReport {
	return &authReport{
		Configured: true,
		Providers: []providerStatus{
			{Provider: "anthropic", Configured: true, Source: "env", Env: "ANTHROPIC_API_KEY"},
			{Provider: "codex", Configured: false},
		},
	}
}

func TestCuratorConsentDefaultOffAndNoRepeatForExistingUser(t *testing.T) {
	b, writer := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	var out bytes.Buffer

	// Empty Enter accepts default OFF for an already-onboarded user.
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("\n")))
	if out.Len() == 0 {
		t.Fatal("undecided interactive local user must be prompted")
	}

	params := writer.paramsFor("curator.set")
	var got struct {
		Enabled    bool `json:"enabled"`
		Onboarding bool `json:"onboarding"`
	}
	if err := json.Unmarshal(params, &got); err != nil {
		t.Fatalf("decode curator.set params %s: %v", params, err)
	}
	if got.Enabled {
		t.Fatalf("default choice must keep curator disabled, got %s", params)
	}
	if !got.Onboarding {
		t.Fatalf("one-time consent must pass onboarding:true, got %s", params)
	}
	if !writer.state.Decided || writer.state.Enabled {
		t.Fatalf("expected state decided=true enabled=false, got %+v", writer.state)
	}

	// Second launch must not prompt or send another curator.set.
	out.Reset()
	callsBefore := len(writer.methods())
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 {
		t.Fatalf("already-decided user must not be prompted again:\n%s", out.String())
	}
	if len(writer.methods()) != callsBefore+1 {
		t.Fatalf("second launch should only check curator.get, got methods %v", writer.methods())
	}
}

func TestCuratorConsentOptInPersistsEnabledWithOnboardingFlag(t *testing.T) {
	b, writer := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	b.onboarded = false
	var out bytes.Buffer

	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("y\n")))

	params := writer.paramsFor("curator.set")
	var got struct {
		Enabled    bool `json:"enabled"`
		Onboarding bool `json:"onboarding"`
	}
	if err := json.Unmarshal(params, &got); err != nil {
		t.Fatalf("decode curator.set params %s: %v", params, err)
	}
	if !got.Enabled || !got.Onboarding {
		t.Fatalf("expected enabled:true and onboarding:true, got %s", params)
	}
	if !writer.state.Decided || !writer.state.Enabled {
		t.Fatalf("expected persisted state decided=true enabled=true, got %+v", writer.state)
	}
}

func TestCuratorConsentEOFRecordsDefaultOffAndDoesNotRepeat(t *testing.T) {
	b, writer := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	var out bytes.Buffer

	// EOF / Ctrl-D must record default OFF with onboarding:true so closed-stdin
	// PTYs do not re-prompt on every subsequent launch.
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("")))

	var got struct {
		Enabled    bool `json:"enabled"`
		Onboarding bool `json:"onboarding"`
	}
	params := writer.paramsFor("curator.set")
	if err := json.Unmarshal(params, &got); err != nil {
		t.Fatalf("expected EOF to persist default-off via curator.set, got params=%q err=%v", params, err)
	}
	if got.Enabled || !got.Onboarding {
		t.Fatalf("expected EOF to persist enabled=false onboarding=true, got %+v", got)
	}
	if !writer.state.Decided || writer.state.Enabled {
		t.Fatalf("expected state decided=true enabled=false, got %+v", writer.state)
	}

	// Subsequent launch must not prompt again.
	out.Reset()
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 {
		t.Fatalf("second launch after EOF must not repeat prompt:\n%s", out.String())
	}
}

func TestCuratorConsentWarnsWhenEnablingWithoutCodexAuth(t *testing.T) {
	if codexConfigured(nil) {
		t.Fatal("nil auth report must not report Codex configured")
	}
	if codexConfigured(authReportWithoutCodex()) {
		t.Fatal("report without configured codex must return false")
	}
	if !codexConfigured(configuredReport()) {
		t.Fatal("configuredReport includes configured codex and must return true")
	}

	// Compare output when enabling with vs. without Codex configured.
	bWithCodex, _ := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	var outWithCodex bytes.Buffer
	ensureCuratorConsent(bWithCodex, &outWithCodex, newPromptReader(strings.NewReader("y\n")))

	bNoCodex, writerNoCodex := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	bNoCodex.auth = authReportWithoutCodex()
	var outNoCodex bytes.Buffer
	ensureCuratorConsent(bNoCodex, &outNoCodex, newPromptReader(strings.NewReader("y\n")))

	if !writerNoCodex.state.Enabled {
		t.Fatal("enabling without Codex auth should still record preference with a warning")
	}
	if len(outNoCodex.String()) <= len(outWithCodex.String()) {
		t.Fatalf("enabling without Codex auth should emit an extra warning:\nwith codex:\n%s\nwithout codex:\n%s",
			outWithCodex.String(), outNoCodex.String())
	}
}

func TestCuratorConsentSkipsHeadlessAndRemote(t *testing.T) {
	// Headless
	b, writer := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	interactiveTerminal = func() bool { return false }
	var out bytes.Buffer
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 || len(writer.methods()) != 0 {
		t.Fatalf("headless launch must not prompt or call RPCs: out=%q methods=%v", out.String(), writer.methods())
	}

	// Remote
	bRemote, writerRemote := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	bRemote.remote = true
	out.Reset()
	ensureCuratorConsent(bRemote, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 || len(writerRemote.methods()) != 0 {
		t.Fatalf("remote daemon launch must not prompt or call RPCs: out=%q methods=%v", out.String(), writerRemote.methods())
	}
}

func TestCuratorConsentDoesNotBlockOrPromptOldDaemon(t *testing.T) {
	// Case 1: old daemon returns unknown-method error for curator.get.
	b, writer := newCuratorTestBackend(t, nil)
	writer.getError = "unknown method: curator.get"
	var out bytes.Buffer
	ensureCuratorConsent(b, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 {
		t.Fatalf("old daemon error must skip silently:\n%s", out.String())
	}
	if containsMethod(writer.methods(), "curator.set") {
		t.Fatalf("old daemon must not receive curator.set: %v", writer.methods())
	}

	// Case 2: response without top-level curator object.
	b2, writer2 := newCuratorTestBackend(t, nil)
	writer2.omitCuratorField = true
	out.Reset()
	ensureCuratorConsent(b2, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() != 0 || containsMethod(writer2.methods(), "curator.set") {
		t.Fatalf("missing curator object must skip silently: out=%q methods=%v", out.String(), writer2.methods())
	}

	// Case 3: curator.set failure does not panic or block.
	b3, writer3 := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	writer3.setError = "disk full"
	out.Reset()
	ensureCuratorConsent(b3, &out, newPromptReader(strings.NewReader("y\n")))
	if out.Len() == 0 {
		t.Fatal("expected non-blocking error output when curator.set fails")
	}
}

func TestRunSetupCuratorStepUndecidedAndToggle(t *testing.T) {
	// Undecided user in `brood setup`: decline provider add, decline TypeSafe, opt in to curator.
	b, writer := newCuratorTestBackend(t, &curatorState{Decided: false, Enabled: false})
	gateStdin(t, "n\nn\ny\n")
	var out bytes.Buffer
	if code := runSetup(b, &out); code != 0 {
		t.Fatalf("runSetup failed: %d\n%s", code, out.String())
	}
	if !writer.state.Decided || !writer.state.Enabled {
		t.Fatalf("expected curator decided+enabled after setup opt-in, got %+v", writer.state)
	}
	var setParams struct {
		Enabled    bool `json:"enabled"`
		Onboarding bool `json:"onboarding"`
	}
	if err := json.Unmarshal(writer.paramsFor("curator.set"), &setParams); err != nil {
		t.Fatalf("decode curator.set: %v", err)
	}
	if !setParams.Enabled || !setParams.Onboarding {
		t.Fatalf("expected onboarding:true when undecided in setup, got %+v", setParams)
	}

	// Already-decided user re-running `brood setup`: disable curator (must NOT pass onboarding:true).
	b2, writer2 := newCuratorTestBackend(t, &curatorState{Decided: true, Enabled: true})
	gateStdin(t, "n\nn\ny\n")
	out.Reset()
	if code := runSetup(b2, &out); code != 0 {
		t.Fatalf("runSetup toggle failed: %d\n%s", code, out.String())
	}
	if writer2.state.Enabled {
		t.Fatalf("expected curator to be disabled after toggle, got %+v", writer2.state)
	}
	var toggleParams struct {
		Enabled    bool `json:"enabled"`
		Onboarding bool `json:"onboarding"`
	}
	if err := json.Unmarshal(writer2.paramsFor("curator.set"), &toggleParams); err != nil {
		t.Fatalf("decode curator.set toggle: %v", err)
	}
	if toggleParams.Enabled || toggleParams.Onboarding {
		t.Fatalf("explicit toggle for already-decided user must send enabled:false without onboarding:true, got %+v", toggleParams)
	}
}
