package main

import (
	"strings"
	"testing"
)

// Regression: the first-run settings overlay is opened straight from the
// onboarding gate, before any auth.* response has arrived. It must render the
// same credential truth the gate used (the ready handshake's report) instead of
// falling back to the "not configured" placeholder list.
func TestSettingsShowsEnvConfiguredProvidersOnFirstRun(t *testing.T) {
	report := &authReport{
		Configured: true,
		Store:      "missing",
		StorePath:  "/tmp/auth.json",
		Providers: []providerStatus{
			{Provider: "openrouter", Configured: true, Source: "environment", Type: "api_key", Env: "OPENROUTER_API_KEY"},
			{Provider: "anthropic", Configured: true, Source: "stored", Type: "api_key", Env: "ANTHROPIC_API_KEY"},
			{Provider: "openai", Configured: false, Env: "OPENAI_API_KEY"},
		},
	}
	m := newModel(&backend{messages: make(chan protocolMessage), firstRun: true, auth: report})
	if !m.showSettings {
		t.Fatal("first run should open settings")
	}
	text := strings.Join(renderSettings(m.settingsData()), "\n")
	if !strings.Contains(text, "env: OPENROUTER_API_KEY") {
		t.Fatalf("settings hid the env-configured provider:\n%s", text)
	}
	if !strings.Contains(text, "stored") {
		t.Fatalf("settings hid the stored provider:\n%s", text)
	}
	if strings.Contains(text, "Openrouter") && strings.Count(text, "not configured") > 1 {
		t.Fatalf("settings reported configured providers as unconfigured:\n%s", text)
	}
}

// A client that has not yet received any report must not claim every provider is
// unconfigured: the placeholder list exists to name the ways in, not to report
// status.
func TestSettingsWithoutReportSaysChecking(t *testing.T) {
	m := newModel(&backend{messages: make(chan protocolMessage), firstRun: true})
	text := strings.Join(renderSettings(m.settingsData()), "\n")
	if !strings.Contains(text, "Checking credentials…") {
		t.Fatalf("expected a checking hint:\n%s", text)
	}
	if strings.Contains(text, "not configured") {
		t.Fatalf("unknown credential state rendered as unconfigured:\n%s", text)
	}
}

// Onboarding (the gate) and the settings overlay must read the same handshake
// report, so a machine the gate calls configured never lands in a settings page
// that contradicts it.
func TestGateAndSettingsAgreeOnEnvCredentials(t *testing.T) {
	report := &authReport{
		Configured: true,
		Store:      "missing",
		StorePath:  "/tmp/auth.json",
		Providers: []providerStatus{
			{Provider: "openrouter", Configured: true, Source: "environment", Type: "api_key", Env: "OPENROUTER_API_KEY"},
		},
	}
	b := &backend{messages: make(chan protocolMessage), auth: report, firstRun: true}
	welcome := welcomeGuide(b.auth)
	if !strings.Contains(welcome, "env: OPENROUTER_API_KEY") {
		t.Fatalf("onboarding did not report the env credential:\n%s", welcome)
	}
	settings := strings.Join(renderSettings(newModel(b).settingsData()), "\n")
	if !strings.Contains(settings, "env: OPENROUTER_API_KEY") {
		t.Fatalf("settings disagreed with onboarding:\n%s", settings)
	}
}
