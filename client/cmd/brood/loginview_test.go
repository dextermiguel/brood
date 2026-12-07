package main

import (
	"encoding/json"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func TestLoginOpensAPIKeyEntryForXai(t *testing.T) {
	m := model{auth: emptyReport(), showLogin: true}
	for i, status := range m.loginChoices() {
		if status.Provider == "xai" {
			m.loginSelected = i
			break
		}
	}

	next, cmd := m.handleLoginKey(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd != nil {
		t.Fatalf("xAI selection must open key entry without running an external command, got cmd=%v", cmd)
	}
	if next.loginSaving {
		t.Fatal("xAI key entry must not mark loginSaving before a key is submitted")
	}
	if !next.loginEntering || next.loginProvider != "xai" {
		t.Fatalf("xAI selection must open the API-key input for xai, got entering=%v provider=%q", next.loginEntering, next.loginProvider)
	}
	if next.loginError != "" {
		t.Fatalf("unexpected loginError: %q", next.loginError)
	}
}

func TestLoginTargetXaiOpensAPIKeyEntryOnAuthStatus(t *testing.T) {
	m := model{
		backend:     &backend{},
		auth:        emptyReport(),
		showLogin:   true,
		loginTarget: "xai",
	}
	result, err := json.Marshal(map[string]any{
		"auth": map[string]any{
			"configured": false,
			"providers": []map[string]any{{
				"provider": "xai", "env": "XAI_API_KEY", "console": "console.x.ai",
			}},
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	m.applyResponse(protocolMessage{Result: result}, requestContext{method: "auth.status"})
	if !m.showLogin {
		t.Fatal("overlay must remain open for API-key entry")
	}
	if !m.loginEntering || m.loginProvider != "xai" {
		t.Fatalf("/login xai must enter API-key mode for xai, got entering=%v provider=%q", m.loginEntering, m.loginProvider)
	}
	if m.loginError != "" {
		t.Fatalf("unexpected loginError: %q", m.loginError)
	}
}
