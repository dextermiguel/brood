package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// writeVersionedBinary writes a shell script that behaves like a terminal
// binary for `--version`, so the install path is exercised by really running
// the file it is about to commit.
func writeVersionedBinary(t *testing.T, path, reported string) {
	t.Helper()
	script := fmt.Sprintf("#!/bin/sh\necho %s\n", reported)
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
}

func writeMarker(t *testing.T, state string, pending updatePending) string {
	t.Helper()
	contents, err := json.Marshal(pending)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(state, "update-pending.json")
	if err := os.WriteFile(path, contents, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// `brood update` owns no session, so the staged binary has to end up at the
// path the user's `brood` resolves to, the reported version has to come from
// that installed file, and the pending marker has to be consumed so nothing
// later tells the user to press Ctrl+U.
func TestInstallStagedTerminalReplacesAStaleInstalledBinary(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	dir := t.TempDir()
	staged := filepath.Join(dir, "brood-new")
	installed := filepath.Join(dir, "brood")
	writeVersionedBinary(t, staged, "v9.9.9")
	writeVersionedBinary(t, installed, "v0.0.1")
	if err := os.Chmod(installed, 0o750); err != nil {
		t.Fatal(err)
	}
	marker := writeMarker(t, state, updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged})

	result, err := installStagedTerminal(updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged}, true, installed)
	if err != nil {
		t.Fatalf("install failed: %v", err)
	}
	if result.version != "v9.9.9" || result.path != installed || result.warning != "" {
		t.Fatalf("install result = %#v", result)
	}
	if got, err := terminalBinaryVersion(installed); err != nil || got != "v9.9.9" {
		t.Fatalf("installed binary reports (%q, %v), want v9.9.9", got, err)
	}
	info, err := os.Stat(installed)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o750 {
		t.Fatalf("install changed permissions to %v", info.Mode().Perm())
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatalf("pending marker survived a completed install (err=%v)", err)
	}
	entries, err := filepath.Glob(filepath.Join(dir, "*.update-*"))
	if err != nil || len(entries) != 0 {
		t.Fatalf("install left temp files %v (err=%v)", entries, err)
	}
}

// The daemon normally replaces the installed binary itself; the CLI then has
// nothing to copy and must not rewrite the file, but still reports the real
// installed version and clears the marker.
func TestInstallStagedTerminalIsANoopWhenTheDaemonAlreadyReplacedIt(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	dir := t.TempDir()
	installed := filepath.Join(dir, "brood")
	writeVersionedBinary(t, installed, "v9.9.9")
	before, err := os.Stat(installed)
	if err != nil {
		t.Fatal(err)
	}
	marker := writeMarker(t, state, updatePending{TerminalVersion: "v9.9.9", TerminalPath: installed})

	result, err := installStagedTerminal(updatePending{TerminalVersion: "v9.9.9", TerminalPath: installed}, true, installed)
	if err != nil {
		t.Fatalf("install failed: %v", err)
	}
	if result.version != "v9.9.9" || result.path != installed {
		t.Fatalf("install result = %#v", result)
	}
	after, err := os.Stat(installed)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(before, after) || !before.ModTime().Equal(after.ModTime()) {
		t.Fatal("already-installed binary was rewritten")
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatalf("pending marker survived (err=%v)", err)
	}
}

// Every refusal must leave the user with a working binary and a marker that
// still describes the pending update, so the in-session Ctrl+U path and a
// retry both stay available.
func TestInstallStagedTerminalFailuresLeaveTheOldBinaryIntact(t *testing.T) {
	cases := []struct {
		name    string
		prepare func(t *testing.T, dir string) (updatePending, bool)
	}{
		{
			name: "no pending marker",
			prepare: func(t *testing.T, dir string) (updatePending, bool) {
				return updatePending{}, false
			},
		},
		{
			name: "staged binary missing",
			prepare: func(t *testing.T, dir string) (updatePending, bool) {
				return updatePending{TerminalVersion: "v9.9.9", TerminalPath: filepath.Join(dir, "gone")}, true
			},
		},
		{
			name: "staged path is relative",
			prepare: func(t *testing.T, dir string) (updatePending, bool) {
				return updatePending{TerminalVersion: "v9.9.9", TerminalPath: "brood-new"}, true
			},
		},
		{
			name: "staged binary is not executable",
			prepare: func(t *testing.T, dir string) (updatePending, bool) {
				staged := filepath.Join(dir, "brood-new")
				if err := os.WriteFile(staged, []byte("data"), 0o600); err != nil {
					t.Fatal(err)
				}
				return updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged}, true
			},
		},
		{
			name: "staged binary reports the wrong version",
			prepare: func(t *testing.T, dir string) (updatePending, bool) {
				staged := filepath.Join(dir, "brood-new")
				writeVersionedBinary(t, staged, "v1.2.3")
				return updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged}, true
			},
		},
		{
			name: "staged binary cannot report a version",
			prepare: func(t *testing.T, dir string) (updatePending, bool) {
				staged := filepath.Join(dir, "brood-new")
				if err := os.WriteFile(staged, []byte("#!/bin/sh\nexit 3\n"), 0o755); err != nil {
					t.Fatal(err)
				}
				return updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged}, true
			},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			state := t.TempDir()
			t.Setenv("BROOD_STATE_DIR", state)
			dir := t.TempDir()
			installed := filepath.Join(dir, "brood")
			writeVersionedBinary(t, installed, "v0.0.1")
			pending, has := tc.prepare(t, dir)
			marker := writeMarker(t, state, pending)

			result, err := installStagedTerminal(pending, has, installed)
			if err == nil {
				t.Fatalf("install succeeded: %#v", result)
			}
			if got, err := terminalBinaryVersion(installed); err != nil || got != "v0.0.1" {
				t.Fatalf("installed binary after failure = (%q, %v), want the old v0.0.1", got, err)
			}
			if _, err := os.Stat(marker); err != nil {
				t.Fatalf("pending marker removed on failure: %v", err)
			}
			entries, globErr := filepath.Glob(filepath.Join(dir, "*.update-*"))
			if globErr != nil || len(entries) != 0 {
				t.Fatalf("failed install left temp files %v (err=%v)", entries, globErr)
			}
		})
	}
}

// An unwritable install directory must abort before the rename: the user keeps
// the running binary and the update stays pending.
func TestInstallStagedTerminalKeepsBinaryWhenInstallDirIsUnwritable(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root ignores directory permissions")
	}
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	stagedDir := t.TempDir()
	staged := filepath.Join(stagedDir, "brood-new")
	writeVersionedBinary(t, staged, "v9.9.9")
	installDir := t.TempDir()
	installed := filepath.Join(installDir, "brood")
	writeVersionedBinary(t, installed, "v0.0.1")
	if err := os.Chmod(installDir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(installDir, 0o700) })
	pending := updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged}
	marker := writeMarker(t, state, pending)

	if result, err := installStagedTerminal(pending, true, installed); err == nil {
		t.Fatalf("install succeeded into an unwritable directory: %#v", result)
	}
	if got, err := terminalBinaryVersion(installed); err != nil || got != "v0.0.1" {
		t.Fatalf("installed binary = (%q, %v), want the untouched v0.0.1", got, err)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("pending marker removed on failure: %v", err)
	}
}

// With no resolvable installed path, the daemon's own staged target is the
// only binary anyone can name and is already in place.
func TestInstallStagedTerminalFallsBackToTheStagedPath(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	dir := t.TempDir()
	staged := filepath.Join(dir, "brood")
	writeVersionedBinary(t, staged, "v9.9.9")
	pending := updatePending{TerminalVersion: "v9.9.9", TerminalPath: staged}
	writeMarker(t, state, pending)

	result, err := installStagedTerminal(pending, true, "")
	if err != nil {
		t.Fatalf("install failed: %v", err)
	}
	if result.path != staged || result.version != "v9.9.9" {
		t.Fatalf("install result = %#v", result)
	}
}

// The version `brood update` prints must be read back off the installed
// binary, never echoed from what the daemon claimed it staged.
func TestInstallStagedTerminalReportsTheBinarysOwnVersion(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	dir := t.TempDir()
	staged := filepath.Join(dir, "brood")
	writeVersionedBinary(t, staged, "v4.5.6")
	pending := updatePending{TerminalPath: staged} // marker carries no version
	writeMarker(t, state, pending)

	result, err := installStagedTerminal(pending, true, staged)
	if err != nil {
		t.Fatalf("install failed: %v", err)
	}
	if result.version != "v4.5.6" {
		t.Fatalf("reported version = %q, want the binary's own v4.5.6", result.version)
	}
}

// runUpdateCLI drives the whole one-shot command: a staged update installs the
// terminal binary and exits 0, an install failure exits non-zero, and the two
// refusals still refuse before anything is sent.
func TestRunUpdateCLICompletesTheUpdate(t *testing.T) {
	newBackend := func(t *testing.T) *backend {
		t.Helper()
		_, writer, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { writer.Close() })
		return &backend{messages: make(chan protocolMessage, 4), stdin: writer}
	}
	staged := func(b *backend) {
		b.messages <- protocolMessage{Type: "event", Event: "update_staged", ServerVersion: "v9.9.9", TerminalVersion: "v9.9.9"}
	}

	t.Run("staged update installs and exits zero", func(t *testing.T) {
		b := newBackend(t)
		staged(b)
		calls := 0
		code := runUpdateCLIWith(b, true, false, func() (updateInstall, error) {
			calls++
			return updateInstall{version: "v9.9.9", path: "/usr/local/bin/brood"}, nil
		})
		if code != 0 || calls != 1 {
			t.Fatalf("exit=%d install calls=%d, want 0/1", code, calls)
		}
	})

	t.Run("install failure exits non-zero", func(t *testing.T) {
		b := newBackend(t)
		staged(b)
		code := runUpdateCLIWith(b, true, false, func() (updateInstall, error) {
			return updateInstall{}, fmt.Errorf("staged binary missing")
		})
		if code == 0 {
			t.Fatal("failed install reported success")
		}
	})

	t.Run("source builds refuse without installing", func(t *testing.T) {
		b := newBackend(t)
		called := false
		code := runUpdateCLIWith(b, false, false, func() (updateInstall, error) {
			called = true
			return updateInstall{}, nil
		})
		if code == 0 || called {
			t.Fatalf("source build exit=%d installed=%t", code, called)
		}
	})

	t.Run("remote gateways refuse without installing", func(t *testing.T) {
		b := newBackend(t)
		called := false
		code := runUpdateCLIWith(b, true, true, func() (updateInstall, error) {
			called = true
			return updateInstall{}, nil
		})
		if code == 0 || called {
			t.Fatalf("remote exit=%d installed=%t", code, called)
		}
	})

	t.Run("already current exits zero without installing", func(t *testing.T) {
		b := newBackend(t)
		b.messages <- protocolMessage{Type: "event", Event: "update_current", Version: "v9.9.9"}
		called := false
		code := runUpdateCLIWith(b, true, false, func() (updateInstall, error) {
			called = true
			return updateInstall{}, nil
		})
		if code != 0 || called {
			t.Fatalf("current exit=%d installed=%t", code, called)
		}
	})

	t.Run("update failure exits non-zero without installing", func(t *testing.T) {
		b := newBackend(t)
		b.messages <- protocolMessage{Type: "event", Event: "update_failed", Reason: "checksum mismatch"}
		called := false
		code := runUpdateCLIWith(b, true, false, func() (updateInstall, error) {
			called = true
			return updateInstall{}, nil
		})
		if code == 0 || called {
			t.Fatalf("failed exit=%d installed=%t", code, called)
		}
	})

	// The daemon restarts while the CLI is still finishing; a dropped socket
	// after the staged event must not lose the install.
	t.Run("closed connection before any event fails", func(t *testing.T) {
		b := newBackend(t)
		close(b.messages)
		code := runUpdateCLIWith(b, true, false, func() (updateInstall, error) {
			return updateInstall{version: "v9.9.9"}, nil
		})
		if code == 0 {
			t.Fatal("closed connection reported success")
		}
	})
}

// The pending marker is the CLI's own commit record: once consumed, a fresh
// session must not claim an update is still waiting.
func TestCompletedCLIUpdateLeavesNoPendingNotice(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	dir := t.TempDir()
	installed := filepath.Join(dir, "brood")
	writeVersionedBinary(t, installed, "v9.9.9")
	pending := updatePending{TerminalVersion: "v9.9.9", TerminalPath: installed}
	writeMarker(t, state, pending)

	if _, err := installStagedTerminal(pending, true, installed); err != nil {
		t.Fatalf("install failed: %v", err)
	}
	if updatePendingReady() {
		t.Fatal("update still reported as pending after brood update finished")
	}
	m := newModel(&backend{messages: make(chan protocolMessage)})
	if m.updateReady {
		t.Fatal("a fresh session offered Ctrl+U for an update already installed")
	}
}
