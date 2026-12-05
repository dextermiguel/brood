package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// workspaceScope is the directory this terminal was launched in, plus the
// worktree root that directory belongs to. The daemon is shared: scope travels
// per connection so two terminals opened in different projects each see their
// own agents from the same daemon.
type workspaceScope struct {
	Cwd  string `json:"cwd"`
	Root string `json:"root"`
}

// detectScope resolves the launch directory and its enclosing git worktree.
// A non-git directory is its own root, so scoping still works outside git.
//
// BROOD_CWD overrides the process working directory for project scope only
// (not daemon/server discovery). That lets a dev checkout run
// `BROOD_CWD=/other/project make terminal` and attach agents to /other/project
// while still finding this repo's server/ from the real cwd.
func detectScope() (workspaceScope, error) {
	cwd, err := scopeWorkingDir()
	if err != nil {
		return workspaceScope{}, err
	}
	cwd = normalizePath(cwd)
	return workspaceScope{Cwd: cwd, Root: resolveWorkspaceRoot(cwd)}, nil
}

// scopeWorkingDir is the directory the terminal should treat as "here".
// Prefer BROOD_CWD when set so make terminal can target another codebase
// without relocating the Brood checkout or the Mix server.
func scopeWorkingDir() (string, error) {
	if override := strings.TrimSpace(os.Getenv("BROOD_CWD")); override != "" {
		info, err := os.Stat(override)
		if err != nil {
			return "", fmt.Errorf("BROOD_CWD=%q: %w", override, err)
		}
		if !info.IsDir() {
			return "", fmt.Errorf("BROOD_CWD=%q is not a directory", override)
		}
		return override, nil
	}
	return os.Getwd()
}

// resolveWorkspaceRoot prefers the git worktree top level so every directory
// inside one checkout scopes to the same root; it falls back to the directory
// itself when git is absent or the directory is untracked.
func resolveWorkspaceRoot(cwd string) string {
	if cwd == "" {
		return ""
	}
	command := exec.Command("git", "rev-parse", "--show-toplevel")
	command.Dir = cwd
	command.Stdin = nil
	output, err := command.Output()
	if err == nil {
		if top := strings.TrimSpace(string(output)); top != "" {
			return normalizePath(top)
		}
	}
	return cwd
}

// gitCommandTimeout bounds branch polling so a slow repository or helper can
// never hold a Bubble Tea command indefinitely.
var gitCommandTimeout = 2 * time.Second

// detectGitBranch returns the current branch name for dir, or a short SHA when
// HEAD is detached. Empty when git is missing, times out, or is not a work tree.
func detectGitBranch(dir string) string {
	if dir == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), gitCommandTimeout)
	defer cancel()
	command := exec.CommandContext(ctx, "git", "rev-parse", "--abbrev-ref", "HEAD")
	command.Dir = dir
	command.Stdin = nil
	output, err := command.Output()
	if err != nil {
		return ""
	}
	branch := strings.TrimSpace(string(output))
	if branch == "" {
		return ""
	}
	if branch == "HEAD" {
		command = exec.CommandContext(ctx, "git", "rev-parse", "--short", "HEAD")
		command.Dir = dir
		command.Stdin = nil
		if sha, err := command.Output(); err == nil {
			if short := strings.TrimSpace(string(sha)); short != "" {
				return short
			}
		}
	}
	return branch
}

// displayedGitBranch is the branch the chrome should show right now.
// An attached worktree never falls back to the launch-directory cache:
// that cache is init-only and goes stale the moment HEAD moves, and it is
// the wrong tree once work_root is set.
func (m model) displayedGitBranch() string {
	dir := m.gitBranchSourceDir()
	if m.gitBranchDir == dir {
		return m.gitBranch
	}
	if agent, ok := m.lookupAgent(m.activeAgentID); ok {
		if strings.TrimSpace(agent.WorkRoot) != "" {
			return strings.TrimSpace(agent.GitBranch)
		}
		if branch := strings.TrimSpace(agent.GitBranch); branch != "" {
			return branch
		}
	}
	return m.gitBranch
}

func (m model) gitBranchSourceDir() string {
	if agent, ok := m.lookupAgent(m.activeAgentID); ok {
		if work := strings.TrimSpace(agent.WorkRoot); work != "" {
			return work
		}
	}
	return m.workingDir
}

// applyGitBranch applies a completed asynchronous lookup. Roster snapshots
// stay as a fallback when git is unavailable.
func (m *model) applyGitBranch(dir, live string) {
	m.gitBranchDir = dir
	if live != "" {
		m.gitBranch = live
		if agent, ok := m.lookupAgent(m.activeAgentID); ok && strings.TrimSpace(agent.WorkRoot) != "" {
			for index := range m.agents {
				if m.agents[index].ID == agent.ID {
					m.agents[index].GitBranch = live
					break
				}
			}
		}
		return
	}
	if agent, ok := m.lookupAgent(m.activeAgentID); ok && strings.TrimSpace(agent.WorkRoot) != "" {
		m.gitBranch = strings.TrimSpace(agent.GitBranch)
	}
}

func (m model) lookupAgent(id string) (agentSummary, bool) {
	if id == "" {
		return agentSummary{}, false
	}
	for _, agent := range m.agents {
		if agent.ID == id {
			return agent, true
		}
	}
	return agentSummary{}, false
}

// compactHomePath rewrites a home-directory prefix as ~ so the top bar can
// show a working directory without the user's full home path.
func compactHomePath(path string) string {
	if path == "" {
		return ""
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return path
	}
	if path == home {
		return "~"
	}
	prefix := home + string(os.PathSeparator)
	if strings.HasPrefix(path, prefix) {
		return "~" + path[len(home):]
	}
	return path
}

// normalizePath makes one directory have exactly one spelling: absolute, with
// symlinks resolved (macOS /tmp), so a scope key cannot split in two.
func normalizePath(path string) string {
	if path == "" {
		return ""
	}
	if absolute, err := filepath.Abs(path); err == nil {
		path = absolute
	}
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		path = resolved
	}
	return filepath.Clean(path)
}

// lastAgentPathFor records the last opened agent per project root rather than
// once per machine: returning to a project should reopen that project's agent,
// not whatever another terminal touched last.
func lastAgentPathFor(root string) string {
	dir := stateDir()
	if dir == "" {
		return ""
	}
	if root == "" {
		return filepath.Join(dir, "last-agent")
	}
	sum := sha256.Sum256([]byte(root))
	return filepath.Join(dir, "last-agent-by-root", hex.EncodeToString(sum[:])[:16])
}

// loadLastAgentForRoot reads this project's record and nothing else. The
// pre-scoping global file records no root, so treating it as a fallback
// resurrects one stale agent in every project that has never recorded one -
// the reported "always opens the same old agent" bug. Its one legitimate use
// is resolved against the live roster instead: see legacyLastAgentCandidate.
func loadLastAgentForRoot(root string) string {
	return loadLastAgent(lastAgentPathFor(root))
}

// legacyLastAgentPath is the pre-scoping record shared by every project.
func legacyLastAgentPath() string {
	dir := stateDir()
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, "last-agent")
}

// legacyLastAgentCandidate offers the pre-scoping id to a scoped project that
// has no record of its own. It is only a candidate: ownership is unknowable
// from the file alone, so the caller must confirm the agent actually belongs
// to this root before opening it (agents.go adoptLegacyLastAgent).
func legacyLastAgentCandidate(root string) string {
	if root == "" {
		return ""
	}
	if loadLastAgent(lastAgentPathFor(root)) != "" {
		return ""
	}
	return loadLastAgent(legacyLastAgentPath())
}

// consumeLegacyLastAgent supersedes the global record once a project has
// claimed it, so the same id can never be adopted by a second project.
func consumeLegacyLastAgent() {
	if path := legacyLastAgentPath(); path != "" {
		_ = os.Remove(path)
	}
}

// forgetLastAgent drops a project's record once its agent is gone, so the
// next boot opens a blank conversation rather than retrying a dead id.
func forgetLastAgent(path string) {
	if path == "" {
		return
	}
	_ = os.Remove(path)
}

// projectLabel names a root for the roster: its directory name, or "unscoped"
// for legacy and channel-owned agents that belong to no project.
func projectLabel(root string) string {
	if strings.TrimSpace(root) == "" {
		return "unscoped"
	}
	return filepath.Base(root)
}
