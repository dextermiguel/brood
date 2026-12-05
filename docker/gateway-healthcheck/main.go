// Command brood-gateway-healthcheck verifies the authenticated gateway handshake.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/coder/websocket"
)

const (
	defaultAddress = "127.0.0.1:7777"
	probeTimeout   = 4 * time.Second
	maxReadyFrame  = 4 * 1024 * 1024
)

type envelope struct {
	Type  string `json:"type"`
	Event string `json:"event"`
}

func main() {
	if err := probeFromEnvironment(); err != nil {
		fmt.Fprintln(os.Stderr, "gateway unhealthy:", err)
		os.Exit(1)
	}
}

func probeFromEnvironment() error {
	address := strings.TrimSpace(os.Getenv("BROOD_GATEWAY_ADDRESS"))
	if address == "" {
		address = defaultAddress
	}
	tokenFile := strings.TrimSpace(os.Getenv("BROOD_GATEWAY_TOKEN_FILE"))
	if tokenFile == "" {
		return errors.New("BROOD_GATEWAY_TOKEN_FILE is not set")
	}
	contents, err := os.ReadFile(tokenFile)
	if err != nil {
		return fmt.Errorf("read token file: %w", err)
	}
	token := strings.TrimSpace(string(contents))
	if len([]byte(token)) < 32 {
		return errors.New("token must contain at least 32 bytes")
	}
	return probe(gatewayEndpoint(address), token, probeTimeout)
}

func probe(endpoint, token string, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	connection, _, err := websocket.Dial(ctx, endpoint, nil)
	if err != nil {
		return fmt.Errorf("connect: %w", err)
	}
	defer connection.Close(websocket.StatusNormalClosure, "")
	connection.SetReadLimit(maxReadyFrame)

	authentication, _ := json.Marshal(map[string]string{"type": "authenticate", "token": token})
	if err := connection.Write(ctx, websocket.MessageText, authentication); err != nil {
		return fmt.Errorf("send authentication: %w", err)
	}
	_, payload, err := connection.Read(ctx)
	if err != nil {
		return fmt.Errorf("read ready event: %w", err)
	}
	var response envelope
	if err := json.Unmarshal(payload, &response); err != nil {
		return fmt.Errorf("decode ready event: %w", err)
	}
	if response.Type != "event" || response.Event != "ready" {
		return errors.New("gateway rejected authentication or returned an unexpected response")
	}
	return nil
}

func gatewayEndpoint(address string) string {
	if strings.HasPrefix(address, "ws://") || strings.HasPrefix(address, "wss://") {
		if strings.HasSuffix(strings.TrimSuffix(address, "/"), "/socket") {
			return strings.TrimSuffix(address, "/")
		}
		return strings.TrimSuffix(address, "/") + "/socket"
	}
	return "ws://" + address + "/socket"
}
