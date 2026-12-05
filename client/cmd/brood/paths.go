package main

import (
	"os"
	"path/filepath"
	"strings"
)

// stateDir resolves the Brood Agent state directory.
// Prefer BROOD_STATE_DIR; otherwise the per-build default: ~/.brood for
// packaged releases, ~/.brood-dev for source builds so a dev daemon can never
// share state or a socket with the production install.
func stateDir() string {
	if dir := os.Getenv("BROOD_STATE_DIR"); dir != "" {
		return dir
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return defaultStateDirName
	}
	return filepath.Join(home, defaultStateDirName)
}

// pruneStagedBinaries removes every <prefix>* entry in dir except keep. The
// packaged terminal extracts one embedded server per content hash, so without
// this every update would leave its predecessor behind forever. Unlinking a
// binary a draining daemon still runs is safe on Unix: the inode outlives the
// name. Failures are ignored — this is housekeeping, never a launch gate.
func pruneStagedBinaries(dir, prefix, keep string) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasPrefix(entry.Name(), prefix) {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		if path == keep {
			continue
		}
		_ = os.Remove(path)
	}
}
