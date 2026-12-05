package main

import (
	"strings"
	"testing"
	"time"
)

func TestParseExecArgs(t *testing.T) {
	parsed, err := parseArgs([]string{"exec", "--cwd", t.TempDir(), "--provider", "xai", "--model", "grok-4.6", "--timeout", "15m", "--json", "--", "write hello.txt"})
	if err != nil {
		t.Fatal(err)
	}
	if parsed.kind != commandExec {
		t.Fatalf("kind = %v", parsed.kind)
	}
	req := parsed.exec
	if req.provider != "xai" || req.model != "grok-4.6" || req.timeout != 15*time.Minute || !req.asJSON {
		t.Fatalf("flags = %+v", req)
	}
	if req.prompt != "write hello.txt" {
		t.Fatalf("prompt = %q", req.prompt)
	}
	if req.permissionMode != "allow_all" {
		t.Fatalf("permission mode = %q", req.permissionMode)
	}
	if req.cwd == "" {
		t.Fatal("cwd was not resolved")
	}
}

func TestParseExecArgsHelpAndStdin(t *testing.T) {
	help, err := parseArgs([]string{"exec", "--help"})
	if err != nil {
		t.Fatal(err)
	}
	if !help.exec.help {
		t.Fatal("exec --help should not start a run")
	}

	stdin, err := parseArgs([]string{"exec", "-"})
	if err != nil {
		t.Fatal(err)
	}
	if !stdin.exec.promptFromStdin {
		t.Fatal("exec - should read stdin")
	}
}

func TestParseExecArgsNormalizesPermissionMode(t *testing.T) {
	parsed, err := parseArgs([]string{"exec", "--permission-mode", "allow-all", "do the thing"})
	if err != nil {
		t.Fatal(err)
	}
	if parsed.exec.permissionMode != "allow_all" {
		t.Fatalf("mode = %q", parsed.exec.permissionMode)
	}

	manual, err := parseArgs([]string{"exec", "--permission-mode", "manual", "do the thing"})
	if err != nil {
		t.Fatal(err)
	}
	if manual.exec.permissionMode != "manual" {
		t.Fatalf("manual mode = %q", manual.exec.permissionMode)
	}
}

func TestParseExecArgsRejectsBadFlags(t *testing.T) {
	for _, args := range [][]string{
		{"exec", "--timeout"},
		{"exec", "--timeout", "forever"},
		{"exec", "--permission-mode", "yolo"},
		{"exec", "--cwd", "/definitely-not-a-brood-exec-dir"},
		{"exec", "--unknown"},
		{"exec", "-", "extra"},
	} {
		if _, err := parseArgs(args); err == nil {
			t.Fatalf("parseArgs(%q) should have failed", args)
		}
	}
}

func TestResolveExecPrompt(t *testing.T) {
	prompt, err := resolveExecPrompt(execRequest{prompt: "  fix it  "}, strings.NewReader(""), true)
	if err != nil || prompt != "fix it" {
		t.Fatalf("prompt=%q err=%v", prompt, err)
	}

	fromDash, err := resolveExecPrompt(execRequest{promptFromStdin: true}, strings.NewReader(" from stdin \n"), true)
	if err != nil || fromDash != "from stdin" {
		t.Fatalf("stdin dash=%q err=%v", fromDash, err)
	}

	piped, err := resolveExecPrompt(execRequest{}, strings.NewReader("piped"), false)
	if err != nil || piped != "piped" {
		t.Fatalf("piped=%q err=%v", piped, err)
	}

	if _, err := resolveExecPrompt(execRequest{}, strings.NewReader(""), true); err == nil {
		t.Fatal("tty with no prompt should fail")
	}
}

func TestParseExecTimeout(t *testing.T) {
	zero, err := parseExecTimeout("0")
	if err != nil || zero != 0 {
		t.Fatalf("0 -> %v %v", zero, err)
	}
	got, err := parseExecTimeout("90s")
	if err != nil || got != 90*time.Second {
		t.Fatalf("90s -> %v %v", got, err)
	}
}

func TestExecOutcome(t *testing.T) {
	idle := conversationPayload{Status: "idle"}
	if done, blocked := execOutcome(idle, 0); !done || blocked != "" {
		t.Fatalf("idle settled: done=%v blocked=%q", done, blocked)
	}

	running := conversationPayload{Status: "running"}
	if done, _ := execOutcome(running, 0); done {
		t.Fatal("running should not settle")
	}

	queued := conversationPayload{Status: "idle", QueuedMessages: []apiMessage{{Role: "user", Text: "next"}}}
	if done, _ := execOutcome(queued, 0); done {
		t.Fatal("queued follow-up should not settle")
	}

	jobs := conversationPayload{Status: "idle"}
	if done, _ := execOutcome(jobs, 2); done {
		t.Fatal("background jobs should not settle")
	}

	ask := conversationPayload{Status: "idle", PendingQuestion: &questionPayload{}}
	if done, blocked := execOutcome(ask, 0); !done || blocked == "" {
		t.Fatalf("question should block: done=%v blocked=%q", done, blocked)
	}

	secret := conversationPayload{Status: "running", PendingSecret: &secretPayload{}}
	if done, blocked := execOutcome(secret, 0); !done || blocked == "" {
		t.Fatalf("secret should block: done=%v blocked=%q", done, blocked)
	}

	manual := conversationPayload{
		Status: "running",
		PendingManualApprovals: []manualApprovalPayload{
			{CallID: "call-1", Source: "File.rm!(\"x\")"},
		},
	}
	if done, blocked := execOutcome(manual, 0); !done || !strings.Contains(blocked, "manual approval") {
		t.Fatalf("manual approval should block: done=%v blocked=%q", done, blocked)
	}
}

func TestLastAssistantText(t *testing.T) {
	messages := []apiMessage{
		{Role: "user", Text: "hi"},
		{Role: "assistant", Text: "working"},
		{Role: "tool", Text: "ok"},
		{Role: "assistant", Text: "  "},
		{Role: "assistant", Text: "done"},
	}
	if got := lastAssistantText(messages); got != "done" {
		t.Fatalf("got %q", got)
	}
	if got := lastAssistantText(nil); got != "" {
		t.Fatalf("empty = %q", got)
	}
}

func TestExecUsageFromSnapshotPrefersAccumulatedTotals(t *testing.T) {
	snap := conversationPayload{
		InputTokens:       40,
		CachedInputTokens: 10,
		OutputTokens:      3,
		UsageInputTokens:  250,
		UsageCacheTokens:  200,
		UsageOutputTokens: 21,
		UsageTurns:        2,
	}
	usage := execUsageFromSnapshot(snap)
	if usage == nil || usage.InputTokens != 250 || usage.CacheTokens != 200 || usage.OutputTokens != 21 || usage.Turns != 2 {
		t.Fatalf("usage = %+v", usage)
	}
}

func TestExecUsageFromSnapshotFallsBackToContextBar(t *testing.T) {
	snap := conversationPayload{InputTokens: 40, CachedInputTokens: 10, OutputTokens: 3}
	usage := execUsageFromSnapshot(snap)
	if usage == nil || usage.InputTokens != 40 || usage.CacheTokens != 10 || usage.OutputTokens != 3 || usage.Turns != 1 {
		t.Fatalf("fallback = %+v", usage)
	}
	if execUsageFromSnapshot(conversationPayload{}) != nil {
		t.Fatal("empty snapshot should omit usage")
	}
}

func TestExecToolsFromSnapshotCountsToolRows(t *testing.T) {
	snap := conversationPayload{Messages: []apiMessage{
		{Role: "user", Text: "hi"},
		{Role: "assistant", Text: "working"},
		{Role: "tool", Tool: "elixir_repl", Status: "ok"},
		{Role: "tool", Tool: "elixir_repl", Status: "ok"},
		{Role: "tool", Tool: "", Status: "ok"},
		{Role: "assistant", Text: "done"},
	}}
	tools := execToolsFromSnapshot(snap)
	if tools == nil || tools.Calls != 3 || tools.ByName["elixir_repl"] != 2 || tools.ByName["unknown"] != 1 {
		t.Fatalf("tools = %+v", tools)
	}
	if execToolsFromSnapshot(conversationPayload{}) != nil {
		t.Fatal("no tools should omit the field")
	}
}

func TestExecAgentNameIsStableAndShort(t *testing.T) {
	name := execAgentName("Eno-BvpKHLibF5pXQXzKLA")
	if !strings.HasPrefix(name, "exec-") || len(name) > 13 {
		t.Fatalf("name = %q", name)
	}
}
