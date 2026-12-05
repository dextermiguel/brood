package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

// withRunningVersion pins the compiled-in version this process reports, so a
// test can put the marker on either side of the comparison.
func withRunningVersion(t *testing.T, running string) {
	t.Helper()
	previous := version
	version = running
	t.Cleanup(func() { version = previous })
}

// writeVersionedMarker stages a pending marker naming a specific version.
func writeVersionedMarker(t *testing.T, state, terminalVersion, terminalPath string) string {
	t.Helper()
	return writeMarker(t, state, updatePending{
		TerminalVersion: terminalVersion,
		TerminalPath:    terminalPath,
		StagedAt:        "2026-08-12T00:00:00Z",
	})
}

// The notice exists to say "restarting changes your binary". It must follow
// the version comparison, not the mere existence of the marker.
func TestUpdateNoticeFollowsStagedVersion(t *testing.T) {
	t.Run("different version offers the restart", func(t *testing.T) {
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		withRunningVersion(t, "v0.3.0")
		writeVersionedMarker(t, state, "v0.4.0", filepath.Join(state, "brood-next"))

		m := newModel(&backend{messages: make(chan protocolMessage)})
		if !m.updateReady {
			t.Fatal("a newer staged terminal did not offer the restart")
		}
		if d := m.footerData(time.Now()); d.systemKind != noticeUpdate {
			t.Fatalf("footer kind = %d, want the update notice", d.systemKind)
		}
	})

	t.Run("same version stays silent", func(t *testing.T) {
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		withRunningVersion(t, "v0.4.0")
		writeVersionedMarker(t, state, "v0.4.0", filepath.Join(state, "brood-next"))

		m := newModel(&backend{messages: make(chan protocolMessage)})
		if m.updateReady {
			t.Fatal("marker naming the running version still offered a restart")
		}
		if d := m.footerData(time.Now()); d.systemKind == noticeUpdate {
			t.Fatalf("footer showed the update notice: %q", d.system)
		}
	})

	// Cosmetic spelling differences are the same build, not a new one.
	t.Run("v-prefix and whitespace do not count as a new version", func(t *testing.T) {
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		withRunningVersion(t, "v0.4.0")
		writeVersionedMarker(t, state, " 0.4.0 ", filepath.Join(state, "brood-next"))

		if updatePendingReady() {
			t.Fatal("0.4.0 vs v0.4.0 was treated as a different terminal")
		}
	})

	// Never silently swallow a real update: an unusable version string falls
	// back to the old marker-existence behavior.
	t.Run("empty or garbage version falls back to offering", func(t *testing.T) {
		for _, staged := range []string{"", "   ", "?!not-a-version"} {
			state := t.TempDir()
			t.Setenv("BROOD_STATE_DIR", state)
			withRunningVersion(t, "v0.4.0")
			writeVersionedMarker(t, state, staged, filepath.Join(state, "brood-next"))

			if !updatePendingReady() {
				t.Fatalf("marker with version %q dropped the update", staged)
			}
		}
	})

	t.Run("no marker offers nothing", func(t *testing.T) {
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		withRunningVersion(t, "v0.4.0")

		m := newModel(&backend{messages: make(chan protocolMessage)})
		if m.updateReady {
			t.Fatal("no marker still offered a restart")
		}
	})
}

// Ctrl+U must act exactly when the notice is offered: it restarts into a
// different staged version and does nothing when the marker names the version
// already running.
func TestCtrlUFollowsStagedVersion(t *testing.T) {
	press := func(t *testing.T, m model) (model, tea.Cmd, bool) {
		t.Helper()
		return m.handleKey(tea.KeyMsg{Type: tea.KeyCtrlU})
	}

	t.Run("acts for a different staged version", func(t *testing.T) {
		forceRestartRebuild(t, false)
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		withRunningVersion(t, "v0.3.0")
		target := writeExecutable(t, state, "brood-next")
		writeVersionedMarker(t, state, "v0.4.0", target)
		defer takeTerminalRestartTarget()

		m := testModel()
		m.loading = false
		m.updateReady = updatePendingReady()
		got, cmd, handled := press(t, m)
		if !handled || cmd == nil {
			t.Fatalf("ctrl+u ignored (handled=%t cmd=%v)", handled, cmd)
		}
		if _, ok := cmd().(tea.QuitMsg); !ok {
			t.Fatal("ctrl+u did not quit into the restart")
		}
		if got.updateReady {
			t.Fatal("updateReady survived the restart")
		}
		if takeTerminalRestartTarget() != target {
			t.Fatal("ctrl+u staged no exec target")
		}
	})

	t.Run("does nothing when the staged version is the running one", func(t *testing.T) {
		forceRestartRebuild(t, false)
		state := t.TempDir()
		t.Setenv("BROOD_STATE_DIR", state)
		withRunningVersion(t, "v0.4.0")
		target := writeExecutable(t, state, "brood-next")
		markerPath := writeVersionedMarker(t, state, "v0.4.0", target)
		defer takeTerminalRestartTarget()

		m := testModel()
		m.loading = false
		m.updateReady = updatePendingReady()
		_, cmd, handled := press(t, m)
		if handled {
			t.Fatalf("ctrl+u was intercepted with no real update (cmd=%v)", cmd)
		}
		if takeTerminalRestartTarget() != "" {
			t.Fatal("ctrl+u staged an exec target for the running version")
		}
		if _, err := os.Stat(markerPath); err != nil {
			t.Fatal("marker consumed by an ignored ctrl+u")
		}
	})
}

// A remote gateway session runs a binary this host's marker knows nothing
// about; it is never offered a local restart, whatever the marker says.
func TestRemoteBackendNeverOffersStagedRestart(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	withRunningVersion(t, "v0.3.0")
	writeVersionedMarker(t, state, "v0.4.0", filepath.Join(state, "brood-next"))

	m := newModel(&backend{messages: make(chan protocolMessage), remote: true})
	if m.updateReady {
		t.Fatal("remote session offered a local terminal restart")
	}

	reconnected, _ := m.handleDaemonLifecycle(daemonLifecycleMsg{
		action:  "reconnect",
		backend: &backend{messages: make(chan protocolMessage), remote: true},
	})
	if reconnected.updateReady {
		t.Fatal("remote reconnect offered a local terminal restart")
	}
}
