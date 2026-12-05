package main

import "testing"

// One daemon runs agents for several worktrees. The footer speaks for the
// directory this terminal was launched in, so a peer project's background job
// must not appear in "N jobs" - nor its agents in the working/idle counts.
func TestFooterCountsIgnoreOtherProjects(t *testing.T) {
	m := model{
		projectRoot: "/work/here",
		agents: []agentSummary{
			{ID: "mine", Status: "running", ProjectRoot: "/work/here", BackgroundJobCount: 2},
			{ID: "stranger", Status: "running", ProjectRoot: "/work/there", BackgroundJobCount: 5},
			{ID: "legacy", Status: "idle", ProjectRoot: "", BackgroundJobCount: 3},
		},
	}

	if got := m.backgroundJobCount(); got != 2 {
		t.Fatalf("job count must cover this project only: got %d, want 2", got)
	}
	if got := m.agentRuntimeSummary(); got != "1 working · 0 idle · 2 jobs" {
		t.Fatalf("runtime summary leaked another project: %q", got)
	}
}

// The roster's show-all reveal is a roster concern. A payload fetched while it
// was on lingers in the model, and the footer must still report this scope.
func TestFooterStaysScopedDuringShowAllReveal(t *testing.T) {
	m := model{
		projectRoot:   "/work/here",
		showAllAgents: true,
		agents: []agentSummary{
			{ID: "mine", Status: "idle", ProjectRoot: "/work/here", BackgroundJobCount: 1},
			{ID: "stranger", Status: "running", ProjectRoot: "/work/there", BackgroundJobCount: 4},
		},
	}

	if got := m.backgroundJobCount(); got != 1 {
		t.Fatalf("reveal must not inflate the footer: got %d, want 1", got)
	}
}

// A gateway session reports no scope of its own and therefore still sees the
// whole daemon: scoping must not blind an unscoped terminal.
func TestUnscopedTerminalStillCountsEveryJob(t *testing.T) {
	m := model{
		agents: []agentSummary{
			{ID: "a", Status: "running", ProjectRoot: "/work/here", BackgroundJobCount: 2},
			{ID: "b", Status: "running", ProjectRoot: "/work/there", BackgroundJobCount: 5},
		},
	}

	if got := m.backgroundJobCount(); got != 7 {
		t.Fatalf("an unscoped terminal sees the daemon: got %d, want 7", got)
	}
}
