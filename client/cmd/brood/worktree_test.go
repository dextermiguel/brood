package main

import (
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	xansi "github.com/charmbracelet/x/ansi"
)

func TestWorktreeCommandOpensPicker(t *testing.T) {
	m := testModel()
	m.composer.SetValue("/worktree")
	got, cmd, handled := m.runSlashCommand("/worktree")
	if !handled || !got.showWorktreeList {
		t.Fatalf("handled=%t show=%t", handled, got.showWorktreeList)
	}
	if cmd == nil {
		t.Fatal("expected worktree.list request")
	}
}

func TestWorktreeBranchArgOpensCreateConfirmation(t *testing.T) {
	m := testModel()
	got, _, handled := m.runSlashCommand("/worktree feat/isolated")
	if !handled {
		t.Fatal("expected /worktree feat/isolated to be handled")
	}
	if got.worktreeConfirm == nil || got.worktreeConfirm.Branch != "feat/isolated" {
		t.Fatalf("confirm = %#v", got.worktreeConfirm)
	}
	if got.worktreeConfirm.Existing {
		t.Fatal("unknown branch should confirm as a new worktree")
	}
	view := got.worktreeConfirmView()
	if !strings.Contains(view, "create a new worktree") {
		t.Fatalf("confirm view = %q", view)
	}
}

func TestWorktreeConfirmYesSendsCreate(t *testing.T) {
	m := testModel()
	m.backend = &backend{}
	m = m.confirmNewWorktree("feat/isolated")
	got, cmd := m.handleWorktreeKey(tea.KeyMsg{Type: tea.KeyEnter})
	if got.worktreeConfirm != nil || got.showWorktreeList {
		t.Fatalf("confirm should close, show=%t confirm=%v", got.showWorktreeList, got.worktreeConfirm)
	}
	if !got.creatingAgent {
		t.Fatal("expected creatingAgent")
	}
	if cmd == nil {
		t.Fatal("expected worktree.create request")
	}
}

func TestWorktreeExistingBranchConfirmationCopy(t *testing.T) {
	m := testModel()
	m.worktrees = []worktreeInfo{{Path: "/tmp/wt", Branch: "feat/existing", Primary: false}}
	got := m.confirmNewWorktree("feat/existing")
	if got.worktreeConfirm == nil || !got.worktreeConfirm.Existing {
		t.Fatalf("expected existing confirm, got %#v", got.worktreeConfirm)
	}
	view := got.worktreeConfirmView()
	if !strings.Contains(view, "existing feat/existing worktree") {
		t.Fatalf("confirm view = %q", view)
	}
}

func TestAgentListOrdersAcrossWorktreesByConversationRecency(t *testing.T) {
	m := testModel()
	m.projectRoot = "/repo"
	m.agents = []agentSummary{
		{ID: "feat-old", Status: "idle", ProjectRoot: "/repo", WorkRoot: "/repo-feat", GitBranch: "feat/foo", LastActiveAt: "2026-01-02T00:00:00Z"},
		{ID: "main-new", Status: "idle", ProjectRoot: "/repo", LastActiveAt: "2026-03-01T00:00:00Z"},
		{ID: "feat-new", Status: "idle", ProjectRoot: "/repo", WorkRoot: "/repo-feat", GitBranch: "feat/foo", LastActiveAt: "2026-04-01T00:00:00Z"},
		{ID: "main-old", Status: "idle", ProjectRoot: "/repo", LastActiveAt: "2026-01-01T00:00:00Z"},
	}

	entries := m.agentListEntries()
	got := make([]string, 0, len(entries))
	for _, entry := range entries {
		got = append(got, m.agents[entry.index].ID)
	}
	want := []string{"feat-new", "main-new", "feat-old", "main-old"}
	if !equalStrings(got, want) {
		t.Fatalf("list order = %v, want recency across worktrees %v", got, want)
	}
}

func TestAgentListShowsWorktreeNextToActivity(t *testing.T) {
	m := testModel()
	m.width, m.height = 100, 24
	m.resize()
	m.agents = []agentSummary{
		{ID: "isolated", Name: "feat-agent", Status: "idle", WorkRoot: "/repo-feat", GitBranch: "feat/foo", LastActiveAt: "2026-08-09T00:00:00Z"},
	}
	now := time.Date(2026, 8, 9, 1, 0, 0, 0, time.UTC)
	d := m.agentListData(now)
	rows := agentListRows(d)
	if len(rows) != 1 || rows[0].worktree != "feat/foo" || rows[0].activity != "1h ago" {
		t.Fatalf("row = %+v", rows)
	}
	plain := ""
	for _, line := range renderAgentList(d) {
		plain += xansi.Strip(line) + "\n"
	}
	for _, line := range strings.Split(plain, "\n") {
		if strings.Contains(line, "feat-agent") && strings.Contains(line, "feat/foo") && strings.Contains(line, "1h ago") {
			if strings.Index(line, "feat/foo") > strings.Index(line, "1h ago") {
				t.Fatalf("worktree should sit next to activity on the right: %q", line)
			}
			if strings.Index(line, "feat-agent") > strings.Index(line, "feat/foo") {
				t.Fatalf("worktree should sit to the right of the name: %q", line)
			}
			return
		}
	}
	t.Fatalf("expected feat/foo next to 1h ago: %q", plain)
}

func equalStrings(got, want []string) bool {
	if len(got) != len(want) {
		return false
	}
	for i := range want {
		if got[i] != want[i] {
			return false
		}
	}
	return true
}

func TestWorktreeChoiceLabelIncludesPullRequest(t *testing.T) {
	plain := worktreeChoiceLabel(worktreeInfo{
		Branch:  "feat/foo",
		Managed: true,
		PR:      &pullRequestInfo{Number: 3556, Title: "Native git worktree support"},
	})
	if plain != "feat/foo · #3556 · managed" {
		t.Fatalf("label = %q", plain)
	}

	noPR := worktreeChoiceLabel(worktreeInfo{Branch: "feat/bar"})
	if noPR != "feat/bar" {
		t.Fatalf("label without PR = %q", noPR)
	}
}

func TestWorktreePickerShowsPullRequestNumber(t *testing.T) {
	m := testModel()
	m.width, m.height = 80, 24
	m.resize()
	m.showWorktreeList = true
	m.worktrees = []worktreeInfo{
		{Path: "/tmp/main", Branch: "main", Primary: true},
		{Path: "/tmp/wt", Branch: "feat/foo", Primary: false, PR: &pullRequestInfo{Number: 3556, Title: "Native git worktree support"}},
	}
	plain := xansi.Strip(m.worktreeView())
	if !strings.Contains(plain, "feat/foo · #3556") {
		t.Fatalf("picker missing PR number: %q", plain)
	}
	if strings.Contains(plain, "Native git worktree support") {
		t.Fatalf("picker should stay compact, not dump the title: %q", plain)
	}
}
