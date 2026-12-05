package main

import "testing"

func TestTinfoilAvailableDuringOfflineOnboardingAndModelSelection(t *testing.T) {
	var report *authReport
	providers := report.providers()

	foundAuth := false
	for _, status := range providers {
		if status.Provider == "tinfoil" {
			foundAuth = status.Env == "TINFOIL_API_KEY" && status.Console != ""
			break
		}
	}
	if !foundAuth {
		t.Fatalf("legacy auth fallback omitted a usable Tinfoil API-key login: %#v", providers)
	}

	m := model{}
	provider, name, ok := m.resolveModelArgument("kimi-k3-1-pro")
	if !ok || provider != "tinfoil" || name != "kimi-k3-1-pro" {
		t.Fatalf("offline model resolution = %q/%q, %v; want tinfoil/kimi-k3-1-pro", provider, name, ok)
	}
	if limit := m.catalogLimitFor(provider, name); limit != 1_000_000 {
		t.Fatalf("offline Tinfoil context limit = %d, want 1000000", limit)
	}
	if label := providerLabel("tinfoil"); label != "Tinfoil" {
		t.Fatalf("providerLabel(tinfoil) = %q, want Tinfoil", label)
	}
}
