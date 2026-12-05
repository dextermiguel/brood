package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const testGatewayToken = "abcdefghijklmnopqrstuvwxyz0123456789"

func TestGatewayWebSocketAuthenticatesAndCarriesProtocol(t *testing.T) {
	received := make(chan map[string]any, 2)
	server := websocketProtocolServer(t, true, received)
	defer server.Close()

	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte(testGatewayToken+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	profile := gatewayProfile{Address: websocketURL(server.URL), TokenFile: tokenFile}
	backend, err := connectGateway(profile)
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()

	auth := <-received
	if auth["type"] != "authenticate" || auth["token"] != testGatewayToken {
		t.Fatalf("authentication = %#v", auth)
	}
	if err := backend.request("server.version", nil); err != nil {
		t.Fatal(err)
	}
	request := <-received
	if request["method"] != "server.version" {
		t.Fatalf("request = %#v", request)
	}
	select {
	case message := <-backend.messages:
		if message.Type != "response" {
			t.Fatalf("message = %#v", message)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for response")
	}
}

func TestLocalWebSocketReportsWorkspaceScope(t *testing.T) {
	received := make(chan map[string]any, 1)
	server := websocketProtocolServer(t, false, received)
	defer server.Close()

	backend, err := connectBackend(websocketURL(server.URL))
	if err != nil {
		t.Fatal(err)
	}
	defer backend.Close()

	select {
	case request := <-received:
		if request["method"] != "session.scope" {
			t.Fatalf("request = %#v", request)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("scope request was not sent")
	}
}

func TestGatewayEndpointNormalizationAndValidation(t *testing.T) {
	if got := withDefaultGatewayPort("example.com"); got != "wss://example.com:27663/socket" {
		t.Fatalf("endpoint = %q", got)
	}
	if got := withDefaultGatewayPort("127.0.0.1:7777"); got != "ws://127.0.0.1:7777/socket" {
		t.Fatalf("loopback endpoint = %q", got)
	}
	if err := validateGatewayProfile(gatewayProfile{
		Address:   "wss://example.com:27663/socket",
		TokenFile: "/tmp/token",
	}); err != nil {
		t.Fatal(err)
	}
	if err := validateGatewayProfile(gatewayProfile{
		Address:   "example.com:27663",
		TokenFile: "/tmp/token",
	}); err == nil {
		t.Fatal("obsolete raw TCP endpoint was accepted")
	}
}

func websocketProtocolServer(t *testing.T, authenticate bool, received chan<- map[string]any) *httptest.Server {
	t.Helper()
	return httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		connection, err := websocket.Accept(response, request, nil)
		if err != nil {
			return
		}
		defer connection.Close(websocket.StatusNormalClosure, "")
		ctx := context.Background()
		if authenticate {
			_, payload, err := connection.Read(ctx)
			if err != nil {
				return
			}
			var auth map[string]any
			_ = json.Unmarshal(payload, &auth)
			received <- auth
		}
		ready, _ := json.Marshal(map[string]any{
			"type": "event", "event": "ready", "protocol_version": 2,
			"server_version": "test", "auth": map[string]any{"configured": true},
		})
		if connection.Write(ctx, websocket.MessageText, ready) != nil {
			return
		}
		_, payload, err := connection.Read(ctx)
		if err != nil {
			return
		}
		var protocolRequest map[string]any
		_ = json.Unmarshal(payload, &protocolRequest)
		received <- protocolRequest
		responsePayload, _ := json.Marshal(map[string]any{
			"type": "response", "id": protocolRequest["id"], "result": map[string]any{"version": "test"},
		})
		_ = connection.Write(ctx, websocket.MessageText, responsePayload)
		<-request.Context().Done()
	}))
}

func websocketURL(httpURL string) string {
	return "ws" + httpURL[len("http"):] + "/socket"
}
