package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os/exec"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestDaemonSupervisorRelaunchesOnlyForRestartExitCode(t *testing.T) {
	calls := 0
	factory := func() (*exec.Cmd, error) {
		calls++
		code := 75
		if calls == 2 {
			code = 0
		}
		return exec.Command("sh", "-c", fmt.Sprintf("exit %d", code)), nil
	}

	if got := runDaemonSupervisorWith(factory); got != 0 {
		t.Fatalf("supervisor exit = %d, want 0", got)
	}
	if calls != 2 {
		t.Fatalf("factory calls = %d, want relaunch once", calls)
	}
}

func TestDaemonSupervisorDoesNotRelaunchOtherFailures(t *testing.T) {
	calls := 0
	factory := func() (*exec.Cmd, error) {
		calls++
		return exec.Command("sh", "-c", "exit 7"), nil
	}

	if got := runDaemonSupervisorWith(factory); got != 7 {
		t.Fatalf("supervisor exit = %d, want 7", got)
	}
	if calls != 1 {
		t.Fatalf("factory calls = %d, want 1", calls)
	}
}

func newDaemonTestWSServer(t *testing.T, handler func(conn *websocket.Conn, method, id string, closeServer func())) (*httptest.Server, *atomic.Bool) {
	t.Helper()
	var scopeReplied atomic.Bool
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		connection, err := websocket.Accept(response, request, nil)
		if err != nil {
			return
		}
		defer connection.Close(websocket.StatusNormalClosure, "")
		ctx := request.Context()
		ready, _ := json.Marshal(map[string]any{
			"type": "event", "event": "ready", "protocol_version": protocolVersion,
			"server_version": "test", "auth": map[string]any{"configured": true},
		})
		if connection.Write(ctx, websocket.MessageText, ready) != nil {
			return
		}
		for {
			_, payload, err := connection.Read(ctx)
			if err != nil {
				return
			}
			var req map[string]any
			if err := json.Unmarshal(payload, &req); err != nil {
				return
			}
			method, _ := req["method"].(string)
			id, _ := req["id"].(string)
			if method == "session.scope" {
				reply, _ := json.Marshal(map[string]any{
					"type": "response", "id": id, "result": map[string]any{"project_root": "/tmp"},
				})
				if connection.Write(ctx, websocket.MessageText, reply) != nil {
					return
				}
				scopeReplied.Store(true)
				continue
			}
			handler(connection, method, id, func() { go server.Close() })
		}
	}))
	t.Cleanup(server.Close)
	return server, &scopeReplied
}

func TestPrepareDaemonRestartWaitsPastSessionScopeResponse(t *testing.T) {
	var prepareCompleted atomic.Bool
	server, scopeReplied := newDaemonTestWSServer(t, func(conn *websocket.Conn, method, id string, _ func()) {
		if method == "daemon.prepare_restart" {
			time.Sleep(80 * time.Millisecond)
			prepareCompleted.Store(true)
			reply, _ := json.Marshal(map[string]any{
				"type": "response", "id": id, "result": map[string]any{"ids": []string{"agent-1"}},
			})
			_ = conn.Write(t.Context(), websocket.MessageText, reply)
		}
	})

	prepareDaemonRestartAt(daemonRuntime{Endpoint: websocketURL(server.URL)})

	if !scopeReplied.Load() {
		t.Fatal("expected connectBackend to send session.scope")
	}
	if !prepareCompleted.Load() {
		t.Fatal("prepareDaemonRestartAt returned before daemon.prepare_restart completed")
	}
}

func TestStopDaemonWaitsPastSessionScopeResponse(t *testing.T) {
	var stopCompleted atomic.Bool
	server, scopeReplied := newDaemonTestWSServer(t, func(conn *websocket.Conn, method, id string, closeServer func()) {
		if method == "daemon.stop" {
			time.Sleep(80 * time.Millisecond)
			stopCompleted.Store(true)
			reply, _ := json.Marshal(map[string]any{
				"type": "response", "id": id, "result": map[string]any{"stopping": true},
			})
			_ = conn.Write(t.Context(), websocket.MessageText, reply)
			closeServer()
		}
	})

	if err := stopDaemonAt(daemonRuntime{Endpoint: websocketURL(server.URL)}); err != nil {
		t.Fatalf("stopDaemonAt failed: %v", err)
	}
	if !scopeReplied.Load() {
		t.Fatal("expected connectBackend to send session.scope")
	}
	if !stopCompleted.Load() {
		t.Fatal("stopDaemonAt returned before daemon.stop completed")
	}
}

func TestStopDaemonFailsFastOnErrorFrame(t *testing.T) {
	server, _ := newDaemonTestWSServer(t, func(conn *websocket.Conn, method, id string, _ func()) {
		if method == "daemon.stop" {
			reply, _ := json.Marshal(map[string]any{
				"type": "error", "id": id, "error": "refused",
			})
			_ = conn.Write(t.Context(), websocket.MessageText, reply)
		}
	})

	started := time.Now()
	err := stopDaemonAt(daemonRuntime{Endpoint: websocketURL(server.URL)})
	elapsed := time.Since(started)
	if err == nil {
		t.Fatal("expected error from stopDaemonAt on error frame")
	}
	if elapsed > time.Second {
		t.Fatalf("stopDaemonAt waited %v instead of failing fast on error frame", elapsed)
	}
}
