package main

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestFormatStartupDiagnosticIncludesExitAndStdout(t *testing.T) {
	block := formatStartupDiagnostic(startupDiagnostic{
		When:     time.Date(2026, 8, 7, 17, 0, 0, 0, time.UTC),
		Reason:   "exited before becoming ready",
		Args:     []string{"/tmp/server-abc"},
		Dir:      "",
		ExitCode: 0,
		ScanErr:  nil,
		PreReady: "[i] Install path is being overridden\n",
		LogPath:  "/tmp/server.log",
	})
	for _, want := range []string{
		"reason: exited before becoming ready",
		"command: /tmp/server-abc",
		"exit_code: 0",
		"stdout_before_ready:",
		"[i] Install path is being overridden",
	} {
		if !strings.Contains(block, want) {
			t.Fatalf("diagnostic missing %q\n%s", want, block)
		}
	}
	if strings.Contains(block, "%!w") {
		t.Fatalf("diagnostic still has bad fmt verb: %s", block)
	}
}

func TestFormatStartupDiagnosticEmptyStdout(t *testing.T) {
	block := formatStartupDiagnostic(startupDiagnostic{
		When:     time.Now(),
		Reason:   "exited before becoming ready",
		ExitCode: -1,
		PreReady: "",
	})
	if !strings.Contains(block, "exit_code: unknown") {
		t.Fatalf("expected unknown exit, got:\n%s", block)
	}
	if !strings.Contains(block, "stdout_before_ready: (empty)") {
		t.Fatalf("expected empty stdout marker, got:\n%s", block)
	}
}

func TestAppendServerLogWrites(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "server.log")
	appendServerLog(path, "first\n")
	appendServerLog(path, "second\n")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "first\nsecond\n" {
		t.Fatalf("got %q", data)
	}
}

func TestAppendCappedTruncates(t *testing.T) {
	var buf strings.Builder
	appendCapped(&buf, []byte("hello"), 8)
	appendCapped(&buf, []byte("world"), 8)
	if buf.Len() > 8 {
		t.Fatalf("len %d exceeds cap: %q", buf.Len(), buf.String())
	}
	if !strings.HasPrefix(buf.String(), "hello\n") {
		t.Fatalf("unexpected %q", buf.String())
	}
}

func TestRuntimeExitDiagnosticRecordsExitAndScannerFailure(t *testing.T) {
	report := formatRuntimeExitDiagnostic(
		time.Date(2026, 8, 8, 14, 0, 0, 0, time.UTC),
		137,
		io.ErrUnexpectedEOF,
	)
	if !strings.Contains(report, "BEAM runtime exit 2026-08-08T14:00:00Z") ||
		!strings.Contains(report, "exit_code: 137") ||
		!strings.Contains(report, "stdout_scan_error: unexpected EOF") {
		t.Fatalf("runtime exit report = %q", report)
	}
}

func TestReadSurfacesAndRecordsBEAMExit(t *testing.T) {
	logPath := filepath.Join(t.TempDir(), "server.log")
	cmd := exec.Command("sh", "-c", `printf '%s\n' '{"type":"event","event":"ready"}'; exit 23`)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}

	in, out := protocolQueue()
	b := &backend{cmd: cmd, incoming: in, messages: out, logPath: logPath}
	ready := make(chan readyResult, 1)
	go b.read(stdout, ready)
	if result := <-ready; result.err != nil {
		t.Fatalf("ready = %+v", result)
	}

	exit := <-out
	if exit.Event != "backend.exited" || !strings.Contains(exit.Error, "exit 23") {
		t.Fatalf("exit event = %#v", exit)
	}
	report, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(report), "BEAM runtime exit") || !strings.Contains(string(report), "exit_code: 23") {
		t.Fatalf("runtime report = %q", report)
	}
}

func TestReadCapturesPreReadyAndReportsCleanExit(t *testing.T) {
	// Simulate Burrito noise then process end — no ready event, no scan error.
	input := strings.NewReader("[i] Install path override\nnot json either\n")
	b := &backend{messages: make(chan protocolMessage, 1)}
	ready := make(chan readyResult, 1)
	b.read(input, ready)
	result := <-ready
	if result.err == nil {
		t.Fatal("expected not-ready error")
	}
	if result.scanErr != nil {
		t.Fatalf("clean EOF should not set scanErr, got %v", result.scanErr)
	}
	if !strings.Contains(result.preReady, "[i] Install path override") {
		t.Fatalf("preReady missing burrito line: %q", result.preReady)
	}
	if !strings.Contains(result.preReady, "not json either") {
		t.Fatalf("preReady missing non-json line: %q", result.preReady)
	}
}

func TestReadReadyHandshake(t *testing.T) {
	input := strings.NewReader(`{"type":"event","event":"ready","protocol_version":2,"auth":{"configured":true}}` + "\n")
	b := &backend{messages: make(chan protocolMessage, 1)}
	ready := make(chan readyResult, 1)
	go b.read(input, ready)
	result := <-ready
	if result.err != nil {
		t.Fatalf("expected ready, got %v", result.err)
	}
	if b.auth == nil || !b.auth.Configured {
		t.Fatalf("auth not captured: %+v", b.auth)
	}
}

func TestReadAcceptsProtocolLinesLargerThanLegacyFourMiBLimit(t *testing.T) {
	payload := strings.Repeat("x", 5*1024*1024)
	input := strings.NewReader(
		`{"type":"event","event":"ready","protocol_version":2}` + "\n" +
			`{"type":"event","event":"assistant.delta","text":"` + payload + `"}` + "\n",
	)
	messages := make(chan protocolMessage, 1)
	b := &backend{messages: messages}
	ready := make(chan readyResult, 1)
	go b.read(input, ready)

	if result := <-ready; result.err != nil {
		t.Fatalf("ready = %+v", result)
	}
	message := <-messages
	if message.Event != "assistant.delta" || len(message.Text) != len(payload) {
		t.Fatalf("large event = event %q, text bytes %d", message.Event, len(message.Text))
	}
}

func TestProtocolQueueDrainsBurstsWithoutDroppingOrReordering(t *testing.T) {
	in, out := protocolQueue()
	const count = 10_000

	done := make(chan struct{})
	go func() {
		for index := 0; index < count; index++ {
			in <- protocolMessage{Index: index}
		}
		close(in)
		close(done)
	}()

	// Let the producer get ahead of the consumer. A fixed-size relay would
	// block here once its buffer filled.
	time.Sleep(10 * time.Millisecond)
	for index := 0; index < count; index++ {
		message, ok := <-out
		if !ok || message.Index != index {
			t.Fatalf("message %d = %#v, open=%v", index, message, ok)
		}
	}
	if _, ok := <-out; ok {
		t.Fatal("queue remained open after input closed")
	}
	<-done
}

type blockingWriteCloser struct {
	started chan struct{}
	release chan struct{}
}

func (w *blockingWriteCloser) Write(p []byte) (int, error) {
	close(w.started)
	<-w.release
	return len(p), nil
}

func (w *blockingWriteCloser) Close() error { return nil }

func TestResponseBookkeepingDoesNotBlockBehindSlowWrite(t *testing.T) {
	writer := &blockingWriteCloser{started: make(chan struct{}), release: make(chan struct{})}
	backend := &backend{stdin: writer, pending: make(map[string]requestContext)}
	requestDone := make(chan error, 1)
	go func() { requestDone <- backend.request("agents.list", nil) }()

	select {
	case <-writer.started:
	case <-time.After(time.Second):
		t.Fatal("request did not reach the blocking writer")
	}

	taken := make(chan bool, 1)
	go func() {
		_, ok := backend.takeRequest("1")
		taken <- ok
	}()
	select {
	case ok := <-taken:
		if !ok {
			t.Fatal("pending request was not registered before write")
		}
	case <-time.After(time.Second):
		t.Fatal("response bookkeeping blocked behind socket write")
	}

	close(writer.release)
	if err := <-requestDone; err != nil {
		t.Fatal(err)
	}
}

func TestProtocolQueueCancellationStopsRelayWithQueuedMessages(t *testing.T) {
	cancel := make(chan struct{})
	in, out := protocolQueue(cancel)
	sent := make(chan struct{})
	go func() {
		in <- protocolMessage{Index: 1}
		close(sent)
	}()

	select {
	case <-sent:
	case <-time.After(time.Second):
		t.Fatal("relay did not accept queued message")
	}
	close(cancel)

	deadline := time.After(time.Second)
	for {
		select {
		case _, ok := <-out:
			if !ok {
				return
			}
		case <-deadline:
			t.Fatal("cancelled relay did not close its output")
		}
	}
}

func TestRequestAfterCloseReturnsError(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()

	backend := &backend{stdin: writer, pending: make(map[string]requestContext), done: make(chan struct{})}
	backend.Close()
	backend.Close()

	if err := backend.request("agents.list", nil); err == nil {
		t.Fatal("request after Close returned nil error")
	}
}

func TestFailStartupWritesLogAndCleanError(t *testing.T) {
	dir := t.TempDir()
	logPath := filepath.Join(dir, "server.log")
	cmd := exec.Command("sh", "-c", "echo 'noise on stdout'; exit 7")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	// Let it exit on its own before reaping.
	time.Sleep(50 * time.Millisecond)

	b := &backend{cmd: cmd, stdin: stdin}
	err = b.failStartup("exited before becoming ready", "noise on stdout\n", nil, logPath)
	if err == nil {
		t.Fatal("expected error")
	}
	msg := err.Error()
	if strings.Contains(msg, "%!w") {
		t.Fatalf("bad fmt in error: %s", msg)
	}
	if !strings.Contains(msg, "exit 7") {
		t.Fatalf("error should include exit code: %s", msg)
	}
	if !strings.Contains(msg, logPath) {
		t.Fatalf("error should include log path: %s", msg)
	}
	data, readErr := os.ReadFile(logPath)
	if readErr != nil {
		t.Fatal(readErr)
	}
	body := string(data)
	if !strings.Contains(body, "exit_code: 7") {
		t.Fatalf("log missing exit code:\n%s", body)
	}
	if !strings.Contains(body, "noise on stdout") {
		t.Fatalf("log missing pre-ready stdout:\n%s", body)
	}
}
