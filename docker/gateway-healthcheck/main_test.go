package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestProbeFromEnvironmentRejectsShortToken(t *testing.T) {
	tokenFile := t.TempDir() + "/token"
	if err := os.WriteFile(tokenFile, []byte("too-short\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("BROOD_GATEWAY_TOKEN_FILE", tokenFile)
	t.Setenv("BROOD_GATEWAY_ADDRESS", "127.0.0.1:1")

	if err := probeFromEnvironment(); err == nil || !strings.Contains(err.Error(), "at least 32 bytes") {
		t.Fatalf("probe error = %v, want minimum token length error", err)
	}
}

func TestProbeAuthenticatesBeforeReady(t *testing.T) {
	endpoint, stop := gatewayFixture(t, "correct-token", false)
	defer stop()
	if err := probe(endpoint, "correct-token", time.Second); err != nil {
		t.Fatalf("probe failed: %v", err)
	}
}

func TestProbeRejectsWrongToken(t *testing.T) {
	endpoint, stop := gatewayFixture(t, "correct-token", false)
	defer stop()
	if err := probe(endpoint, "wrong-token", time.Second); err == nil {
		t.Fatal("probe unexpectedly accepted the wrong token")
	}
}

func TestProbeRejectsOversizedResponse(t *testing.T) {
	endpoint, stop := gatewayFixture(t, "correct-token", true)
	defer stop()
	if err := probe(endpoint, "correct-token", time.Second); err == nil {
		t.Fatal("probe accepted an oversized ready frame")
	}
}

func gatewayFixture(t *testing.T, expectedToken string, oversized bool) (string, func()) {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		connection, err := websocket.Accept(response, request, nil)
		if err != nil {
			return
		}
		defer connection.Close(websocket.StatusNormalClosure, "")
		_, payload, err := connection.Read(context.Background())
		if err != nil {
			return
		}
		var authentication map[string]string
		if json.Unmarshal(payload, &authentication) != nil ||
			authentication["type"] != "authenticate" ||
			authentication["token"] != expectedToken {
			_ = connection.Close(websocket.StatusPolicyViolation, "authentication failed")
			return
		}
		if oversized {
			_ = connection.Write(context.Background(), websocket.MessageText, []byte(strings.Repeat("x", maxReadyFrame+1)))
			return
		}
		ready, _ := json.Marshal(map[string]string{"type": "event", "event": "ready"})
		_ = connection.Write(context.Background(), websocket.MessageText, ready)
	}))
	endpoint := "ws" + server.URL[len("http"):] + "/socket"
	return endpoint, server.Close
}
