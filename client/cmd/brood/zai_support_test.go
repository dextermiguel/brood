package main

import "testing"

func TestZaiAvailableDuringOfflineOnboardingAndModelSelection(t *testing.T) {
	var report *authReport
	providers := report.providers()

	foundAuth := false
	for _, status := range providers {
		if status.Provider == "zai" {
			foundAuth = status.Env == "ZAI_API_KEY" && status.Console != ""
			break
		}
	}
	if !foundAuth {
		t.Fatalf("legacy auth fallback omitted a usable Z.ai API-key login: %#v", providers)
	}

	m := model{}
	provider, name, ok := m.resolveModelArgument("glm-5.2")
	if !ok || provider != "zai" || name != "glm-5.2" {
		t.Fatalf("offline model resolution = %q/%q, %v; want zai/glm-5.2", provider, name, ok)
	}
	if limit := m.catalogLimitFor(provider, name); limit != 1_000_000 {
		t.Fatalf("offline Z.ai context limit = %d, want 1000000", limit)
	}
}
