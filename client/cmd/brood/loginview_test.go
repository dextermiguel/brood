package main

import (
	"encoding/json"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestLoginStartsXaiDeviceFlowInsteadOfKeyEntry(t *testing.T) {
	m := model{auth: emptyReport(), showLogin: true}
	for i, status := range m.loginChoices() {
		if status.Provider == "xai" {
			m.loginSelected = i
			break
		}
	}

	next, cmd := m.handleLoginKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil {
		t.Fatal("xAI selection must start the device-login command")
	}
	if !next.loginSaving {
		t.Fatal("xAI device login should prevent duplicate selections while Grok Build runs")
	}
	if next.loginEntering || next.loginProvider != "" {
		t.Fatalf("xAI device login must not open an API-key field: %#v", next)
	}
}

func TestXaiDeviceLoginStatusClosesTheOverlayAfterOAuthIsFound(t *testing.T) {
	m := model{
		backend:    &backend{},
		auth:       emptyReport(),
		showLogin:  true,
		loginError: "Checking xAI sign-in…",
	}
	result, err := json.Marshal(map[string]any{
		"auth": map[string]any{
			"configured": true,
			"providers": []map[string]any{{
				"provider": "xai", "configured": true, "source": "grok_build", "type": "oauth",
			}},
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "auth.status"})
	if m.showLogin {
		t.Fatal("the overlay should close once the device login is usable")
	}
	if m.status != "Signed in to xAI with Grok Build OAuth" {
		t.Fatalf("status = %q", m.status)
	}
}
